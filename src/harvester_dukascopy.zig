const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;
const candle = @import("candle.zig");
const Candle = candle.Candle;
const CandleSeries = candle.CandleSeries;

pub const DUKASCOPY_BASE_URL = "https://datafeed.dukascopy.com/datafeed";
pub const USER_AGENT = "Mozilla/5.0 (compatible; Google-Agent; +https://developers.google.com/crawling/docs/crawlers-fetchers/google-agent)";

/// Resolve common aliases to canonical Dukascopy instrument codes.
pub fn resolveSymbol(raw: []const u8, buf: *[32]u8) []const u8 {
    var len: usize = 0;
    for (raw) |ch| {
        if (ch == '/' or ch == '-' or ch == '.') continue;
        if (len < buf.len) {
            buf[len] = std.ascii.toUpper(ch);
            len += 1;
        }
    }
    const key = buf[0..len];

    if (std.mem.eql(u8, key, "US30") or std.mem.eql(u8, key, "DOW") or std.mem.eql(u8, key, "DJ30")) {
        return "USA30IDXUSD";
    }
    if (std.mem.eql(u8, key, "US100") or std.mem.eql(u8, key, "NASDAQ")) {
        return "USATECHIDXUSD";
    }
    if (std.mem.eql(u8, key, "US500") or std.mem.eql(u8, key, "SPX500")) {
        return "USA500IDXUSD";
    }
    return key;
}

/// Dukascopy integer-to-price scale factor.
pub fn pointValue(symbol: []const u8) f64 {
    if (std.mem.eql(u8, symbol, "USA30IDXUSD") or
        std.mem.eql(u8, symbol, "USA500IDXUSD") or
        std.mem.eql(u8, symbol, "USATECHIDXUSD") or
        std.mem.eql(u8, symbol, "USDJPY") or
        std.mem.eql(u8, symbol, "BTCUSD") or
        std.mem.eql(u8, symbol, "XAUUSD"))
    {
        return 0.001;
    }
    return 0.00001;
}

/// Raw 20-byte big-endian Dukascopy `.bi5` tick record (`>IIIff`).
pub const Tick = struct {
    time_ms: u32,
    ask: u32,
    bid: u32,
    ask_vol: f32,
    bid_vol: f32,

    pub fn decode(bytes: *const [20]u8) Tick {
        return .{
            .time_ms = std.mem.readInt(u32, bytes[0..4], .big),
            .ask = std.mem.readInt(u32, bytes[4..8], .big),
            .bid = std.mem.readInt(u32, bytes[8..12], .big),
            .ask_vol = @bitCast(std.mem.readInt(u32, bytes[12..16], .big)),
            .bid_vol = @bitCast(std.mem.readInt(u32, bytes[16..20], .big)),
        };
    }
};

/// O(1)-memory streaming tick-to-OHLCV candle aggregator.
/// Emits completed candles directly into `CandleSeries` as ticks cross interval boundaries.
pub const CandleAggregator = struct {
    interval_ms: i64,
    has_active: bool = false,
    current: Candle = undefined,
    ticks_processed: u64 = 0,

    pub fn init(interval_ms: i64) CandleAggregator {
        return .{ .interval_ms = interval_ms };
    }

    pub fn pushTick(
        self: *CandleAggregator,
        gpa: Allocator,
        out: *CandleSeries,
        tick_epoch_ms: i64,
        price: f64,
        volume: f64,
    ) !void {
        self.ticks_processed += 1;
        const bucket = @divFloor(tick_epoch_ms, self.interval_ms) * self.interval_ms;

        if (!self.has_active) {
            self.current = .{
                .open_time = bucket,
                .open = price,
                .high = price,
                .low = price,
                .close = price,
                .volume = volume,
                .flags = candle.FLAG_REAL,
            };
            self.has_active = true;
            return;
        }

        if (bucket == self.current.open_time) {
            if (price > self.current.high) self.current.high = price;
            if (price < self.current.low) self.current.low = price;
            self.current.close = price;
            self.current.volume += volume;
        } else {
            try out.append(gpa, self.current);
            self.current = .{
                .open_time = bucket,
                .open = price,
                .high = price,
                .low = price,
                .close = price,
                .volume = volume,
                .flags = candle.FLAG_REAL,
            };
        }
    }

    pub fn flush(self: *CandleAggregator, gpa: Allocator, out: *CandleSeries) !void {
        if (self.has_active) {
            try out.append(gpa, self.current);
            self.has_active = false;
        }
    }
};

/// Stream-decode an LZMA `.bi5` byte stream directly into `CandleAggregator` (zero tick buffer).
pub fn decodeBi5Stream(
    r: *Io.Reader,
    gpa: Allocator,
    hour_epoch_ms: i64,
    scale: f64,
    agg: *CandleAggregator,
    out: *CandleSeries,
) !void {
    const dec_buf = try gpa.alloc(u8, 16 * 1024);
    var lzma_dec = std.compress.lzma.Decompress.initOptions(
        r,
        gpa,
        dec_buf,
        .{},
        16 * 1024 * 1024,
    ) catch |err| {
        gpa.free(dec_buf);
        return err;
    };
    defer lzma_dec.deinit();

    var record: [20]u8 = undefined;
    while (true) {
        var filled: usize = 0;
        while (filled < 20) {
            const n = lzma_dec.reader.readSliceShort(record[filled..]) catch |err| switch (err) {
                error.ReadFailed => return lzma_dec.err orelse error.LzmaDecodeFailed,
            };
            if (n == 0) break;
            filled += n;
        }
        if (filled < 20) break;

        const tick = Tick.decode(&record);
        const ask_p = @as(f64, @floatFromInt(tick.ask)) * scale;
        const bid_p = @as(f64, @floatFromInt(tick.bid)) * scale;
        const mid_price = (ask_p + bid_p) * 0.5;
        const vol = @as(f64, tick.ask_vol) + @as(f64, tick.bid_vol);
        const ts = hour_epoch_ms + @as(i64, tick.time_ms);

        try agg.pushTick(gpa, out, ts, mid_price, @max(0.0, vol));
    }
}

pub const FetchStats = struct {
    hours_fetched: usize = 0,
    hours_empty: usize = 0,
    ticks_processed: u64 = 0,
};

/// Fetch Dukascopy `.bi5` hourly ticks for `[from_date, to_date]` inclusive and resample
/// directly into OHLCV candles at `interval_ms` in O(1) streaming tick memory.
pub fn fetchRange(
    io: Io,
    gpa: Allocator,
    raw_symbol: []const u8,
    from_date: candle.YearMonthDay,
    to_date: candle.YearMonthDay,
    interval_ms: i64,
    stats_out: ?*FetchStats,
) !CandleSeries {
    var sym_buf: [32]u8 = undefined;
    const sym = resolveSymbol(raw_symbol, &sym_buf);
    const scale = pointValue(sym);

    const start_day = candle.daysFromCivil(from_date.year, from_date.month, from_date.day);
    const end_day = candle.daysFromCivil(to_date.year, to_date.month, to_date.day);
    if (end_day < start_day) return error.InvalidDateRange;

    var client: http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    var series: CandleSeries = .empty;
    errdefer series.deinit(gpa);

    var agg = CandleAggregator.init(interval_ms);
    var stats: FetchStats = .{};

    // Reusable ~64 KiB buffer for compressed hourly .bi5 payload (avoids keep-alive desync & per-hour allocs).
    var bi5_aw = try Io.Writer.Allocating.initCapacity(gpa, 64 * 1024);
    defer bi5_aw.deinit();

    var day = start_day;
    while (day <= end_day) : (day += 1) {
        const day_epoch_ms = day * 86_400_000;
        const civil = candle.epochMsToCivil(day_epoch_ms);

        for (0..24) |hour_usize| {
            const hour: u8 = @intCast(hour_usize);
            const hour_epoch_ms = day_epoch_ms + @as(i64, hour) * 3_600_000;

            var url_buf: [256]u8 = undefined;
            const url = try std.fmt.bufPrint(
                &url_buf,
                "{s}/{s}/{d}/{d:0>2}/{d:0>2}/{d:0>2}h_ticks.bi5",
                .{ DUKASCOPY_BASE_URL, sym, civil.year, civil.month - 1, civil.day, hour },
            );

            bi5_aw.clearRetainingCapacity();
            const res = client.fetch(.{
                .location = .{ .url = url },
                .method = .GET,
                .response_writer = &bi5_aw.writer,
                .extra_headers = &.{
                    .{ .name = "User-Agent", .value = USER_AGENT },
                },
            }) catch {
                stats.hours_empty += 1;
                continue;
            };

            const compressed = bi5_aw.written();
            if (res.status != .ok or compressed.len == 0) {
                stats.hours_empty += 1;
                continue;
            }

            var fixed_r = Io.Reader.fixed(compressed);
            decodeBi5Stream(&fixed_r, gpa, hour_epoch_ms, scale, &agg, &series) catch {
                stats.hours_empty += 1;
                continue;
            };
            stats.hours_fetched += 1;
        }
    }

    try agg.flush(gpa, &series);
    stats.ticks_processed = agg.ticks_processed;
    if (stats_out) |s| s.* = stats;
    return series;
}

test "harvester_dukascopy: 20-byte big-endian tick decode & O(1) OHLCV aggregator" {
    const gpa = std.testing.allocator;

    // Encode 3 synthetic big-endian ticks across 2 minutes
    var raw: [20]u8 = undefined;
    std.mem.writeInt(u32, raw[0..4], 10_000, .big); // +10s
    std.mem.writeInt(u32, raw[4..8], 44_001_000, .big); // ask = 44001.000
    std.mem.writeInt(u32, raw[8..12], 43_999_000, .big); // bid = 43999.000 -> mid = 44000.0
    std.mem.writeInt(u32, raw[12..16], @bitCast(@as(f32, 1.5)), .big);
    std.mem.writeInt(u32, raw[16..20], @bitCast(@as(f32, 2.5)), .big);

    const t = Tick.decode(&raw);
    try std.testing.expectEqual(@as(u32, 10_000), t.time_ms);
    try std.testing.expectEqual(@as(u32, 44_001_000), t.ask);
    try std.testing.expectEqual(@as(u32, 43_999_000), t.bid);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), t.ask_vol, 1e-6);

    var series: CandleSeries = .empty;
    defer series.deinit(gpa);
    var agg = CandleAggregator.init(60_000);

    const base_ms: i64 = 1733788800000;
    try agg.pushTick(gpa, &series, base_ms + 5_000, 44000.0, 4.0);
    try agg.pushTick(gpa, &series, base_ms + 30_000, 44050.0, 2.0);
    try agg.pushTick(gpa, &series, base_ms + 55_000, 43980.0, 3.0);
    try agg.pushTick(gpa, &series, base_ms + 65_000, 44010.0, 5.0);
    try agg.flush(gpa, &series);

    try std.testing.expectEqual(@as(usize, 2), series.len());
    try std.testing.expectEqual(base_ms, series.open_time.items[0]);
    try std.testing.expectApproxEqAbs(@as(f64, 44000.0), series.open.items[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 44050.0), series.high.items[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 43980.0), series.low.items[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 43980.0), series.close.items[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 9.0), series.volume.items[0], 1e-9);
    try std.testing.expectEqual(base_ms + 60_000, series.open_time.items[1]);
}
