const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;
const candle = @import("candle.zig");
const Candle = candle.Candle;
const CandleSeries = candle.CandleSeries;

pub const BINANCE_VISION_BASE = "https://data.binance.vision/data/spot/monthly/klines";
pub const USER_AGENT = "Mozilla/5.0 (compatible; Google-Agent; +https://developers.google.com/crawling/docs/crawlers-fetchers/google-agent)";

const EOCD_SIG = [_]u8{ 0x50, 0x4b, 0x05, 0x06 };
const CD_SIG = [_]u8{ 0x50, 0x4b, 0x01, 0x02 };
const LFH_SIG = [_]u8{ 0x50, 0x4b, 0x03, 0x04 };

pub const ZipEntryLocation = struct {
    data_offset: u64,
    compressed_size: u64,
    compression_method: u16,
};

/// Parse a single Binance kline CSV line (no header):
/// `open_time,open,high,low,close,volume,close_time,...`
/// Normalizes microsecond timestamps (2025+ Binance spot klines) down to milliseconds.
pub fn parseBinanceCsvLine(line_raw: []const u8) !?Candle {
    const line = std.mem.trim(u8, line_raw, " \t\r\n");
    if (line.len == 0) return null;

    // Skip optional header row if present
    if (!std.ascii.isDigit(line[0])) return null;

    var it = std.mem.splitScalar(u8, line, ',');
    const ts_str = it.next() orelse return error.MalformedCsvLine;
    const o_str = it.next() orelse return error.MalformedCsvLine;
    const h_str = it.next() orelse return error.MalformedCsvLine;
    const l_str = it.next() orelse return error.MalformedCsvLine;
    const c_str = it.next() orelse return error.MalformedCsvLine;
    const v_str = it.next() orelse return error.MalformedCsvLine;

    var open_time = try std.fmt.parseInt(i64, ts_str, 10);
    // Binance switched some 2025+ spot klines to microseconds (16 digits).
    if (open_time > 10_000_000_000_000) {
        open_time = @divTrunc(open_time, 1000);
    }

    return .{
        .open_time = open_time,
        .open = try std.fmt.parseFloat(f64, o_str),
        .high = try std.fmt.parseFloat(f64, h_str),
        .low = try std.fmt.parseFloat(f64, l_str),
        .close = try std.fmt.parseFloat(f64, c_str),
        .volume = try std.fmt.parseFloat(f64, v_str),
        .flags = candle.FLAG_REAL,
    };
}

/// Stream-parse Binance CSV lines from any `Io.Reader` directly into `CandleSeries`
/// using a fixed stack line buffer (zero intermediate full-CSV allocation).
pub fn streamParseBinanceCsv(r: *Io.Reader, gpa: Allocator, out: *CandleSeries) !void {
    while (true) {
        const maybe_line = r.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => return error.CsvLineTooLong,
            else => return err,
        };
        const line = maybe_line orelse break;
        if (try parseBinanceCsvLine(line)) |c| {
            try out.append(gpa, c);
        }
    }
}

fn fetchRangeBytes(
    client: *http.Client,
    gpa: Allocator,
    url: []const u8,
    start: u64,
    end_inclusive: u64,
) ![]u8 {
    var range_buf: [64]u8 = undefined;
    const range_hdr = try std.fmt.bufPrint(&range_buf, "bytes={d}-{d}", .{ start, end_inclusive });

    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    const res = try client.fetch(.{
        .location = .{ .url = url },
        .method = .GET,
        .response_writer = &aw.writer,
        .extra_headers = &.{
            .{ .name = "Range", .value = range_hdr },
            .{ .name = "User-Agent", .value = USER_AGENT },
        },
    });
    if (res.status != .partial_content and res.status != .ok) {
        return error.HttpRangeRequestFailed;
    }
    return aw.toOwnedSlice();
}

fn fetchContentLength(client: *http.Client, url: []const u8) !u64 {
    const uri = try std.Uri.parse(url);
    var req = try client.request(.HEAD, uri, .{
        .extra_headers = &.{
            .{ .name = "User-Agent", .value = USER_AGENT },
        },
    });
    defer req.deinit();

    try req.sendBodiless();
    var redirect_buf: [4096]u8 = undefined;
    const resp = try req.receiveHead(&redirect_buf);
    if (resp.head.status != .ok) return error.HttpNotFound;
    return resp.head.content_length orelse error.MissingContentLength;
}

/// Tap 1 (Reconnaissance): Locate `target_filename` inside a remote ZIP using
/// HTTP Range requests (HEAD -> 65 KiB tail EOCD -> Central Directory -> Local Header).
pub fn snipeZipEntryLocation(
    client: *http.Client,
    gpa: Allocator,
    url: []const u8,
    target_filename: []const u8,
) !ZipEntryLocation {
    const file_size = try fetchContentLength(client, url);
    if (file_size < 22) return error.InvalidZipArchive;

    const tail_size: u64 = 65536;
    const start_byte: u64 = if (file_size > tail_size) file_size - tail_size else 0;
    const tail = try fetchRangeBytes(client, gpa, url, start_byte, file_size - 1);
    defer gpa.free(tail);

    // Search backwards for EOCD signature (0x06054b50)
    const eocd_idx = std.mem.lastIndexOf(u8, tail, &EOCD_SIG) orelse return error.EocdNotFound;
    if (eocd_idx + 22 > tail.len) return error.TruncatedEocd;

    const cd_size: u64 = std.mem.readInt(u32, tail[eocd_idx + 12 .. eocd_idx + 16][0..4], .little);
    const cd_offset: u64 = std.mem.readInt(u32, tail[eocd_idx + 16 .. eocd_idx + 20][0..4], .little);

    var cd_owned: ?[]u8 = null;
    defer if (cd_owned) |buf| gpa.free(buf);

    const cd_data: []const u8 = if (cd_offset >= start_byte and (cd_offset - start_byte) + cd_size <= tail.len)
        tail[@intCast(cd_offset - start_byte) .. @intCast((cd_offset - start_byte) + cd_size)]
    else blk: {
        const fetched = try fetchRangeBytes(client, gpa, url, cd_offset, cd_offset + cd_size - 1);
        cd_owned = fetched;
        break :blk fetched;
    };

    // Walk Central Directory headers
    var off: usize = 0;
    while (off + 46 <= cd_data.len) {
        if (!std.mem.eql(u8, cd_data[off .. off + 4], &CD_SIG)) break;

        const comp_method = std.mem.readInt(u16, cd_data[off + 10 .. off + 12][0..2], .little);
        const comp_size: u64 = std.mem.readInt(u32, cd_data[off + 20 .. off + 24][0..4], .little);
        const name_len = std.mem.readInt(u16, cd_data[off + 28 .. off + 30][0..2], .little);
        const extra_len = std.mem.readInt(u16, cd_data[off + 30 .. off + 32][0..2], .little);
        const comment_len = std.mem.readInt(u16, cd_data[off + 32 .. off + 34][0..2], .little);
        const lfh_offset: u64 = std.mem.readInt(u32, cd_data[off + 42 .. off + 46][0..4], .little);

        if (off + 46 + name_len > cd_data.len) break;
        const entry_name = cd_data[off + 46 .. off + 46 + name_len];

        if (std.mem.eql(u8, entry_name, target_filename)) {
            // Micro-fetch Local File Header (30 bytes minimum) to compute exact data offset
            const lfh_end = @min(file_size - 1, lfh_offset + 63);
            const lfh = try fetchRangeBytes(client, gpa, url, lfh_offset, lfh_end);
            defer gpa.free(lfh);
            if (lfh.len < 30 or !std.mem.eql(u8, lfh[0..4], &LFH_SIG)) return error.InvalidLocalHeader;

            const lfh_name_len = std.mem.readInt(u16, lfh[26..28], .little);
            const lfh_extra_len = std.mem.readInt(u16, lfh[28..30], .little);
            const data_offset = lfh_offset + 30 + lfh_name_len + lfh_extra_len;

            return .{
                .data_offset = data_offset,
                .compressed_size = comp_size,
                .compression_method = comp_method,
            };
        }

        off += 46 + name_len + extra_len + comment_len;
    }

    return error.TargetFileNotFoundInZip;
}

/// Tap 2 (Streaming Extraction): Stream ONLY the target compressed bytes via HTTP Range,
/// inflate directly through a 64 KiB `std.compress.flate.Decompress` window, and parse
/// CSV rows straight into `CandleSeries` without buffering the CSV in memory.
pub fn fetchMonthlyKlines(
    io: Io,
    gpa: Allocator,
    symbol: []const u8,
    year: i32,
    month: u8,
    interval: []const u8,
) !CandleSeries {
    var upper_buf: [32]u8 = undefined;
    if (symbol.len > upper_buf.len) return error.SymbolTooLong;
    for (symbol, 0..) |ch, i| upper_buf[i] = std.ascii.toUpper(ch);
    const sym = upper_buf[0..symbol.len];

    const url = try std.fmt.allocPrint(
        gpa,
        "{s}/{s}/{s}/{s}-{s}-{d}-{d:0>2}.zip",
        .{ BINANCE_VISION_BASE, sym, interval, sym, interval, year, month },
    );
    defer gpa.free(url);

    const target_csv = try std.fmt.allocPrint(
        gpa,
        "{s}-{s}-{d}-{d:0>2}.csv",
        .{ sym, interval, year, month },
    );
    defer gpa.free(target_csv);

    var client: http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    const loc = try snipeZipEntryLocation(&client, gpa, url, target_csv);

    var range_buf: [64]u8 = undefined;
    const range_hdr = try std.fmt.bufPrint(
        &range_buf,
        "bytes={d}-{d}",
        .{ loc.data_offset, loc.data_offset + loc.compressed_size - 1 },
    );

    const uri = try std.Uri.parse(url);
    var req = try client.request(.GET, uri, .{
        .extra_headers = &.{
            .{ .name = "Range", .value = range_hdr },
            .{ .name = "User-Agent", .value = USER_AGENT },
        },
    });
    defer req.deinit();

    try req.sendBodiless();
    var redirect_buf: [4096]u8 = undefined;
    var resp = try req.receiveHead(&redirect_buf);
    if (resp.head.status != .partial_content and resp.head.status != .ok) {
        return error.HttpStreamFailed;
    }

    var transfer_buf: [16 * 1024]u8 = undefined;
    const body_reader = resp.reader(&transfer_buf);

    var series: CandleSeries = .empty;
    errdefer series.deinit(gpa);
    try series.ensureTotalCapacity(gpa, 45_000);

    switch (loc.compression_method) {
        0 => {
            try streamParseBinanceCsv(body_reader, gpa, &series);
        },
        8 => {
            const win = try gpa.alloc(u8, std.compress.flate.max_window_len);
            defer gpa.free(win);
            var decomp = std.compress.flate.Decompress.init(body_reader, .raw, win);
            try streamParseBinanceCsv(&decomp.reader, gpa, &series);
        },
        else => return error.UnsupportedZipCompressionMethod,
    }

    return series;
}

test "harvester_binance: streaming deflate + CSV parser (ms and us timestamps)" {
    const gpa = std.testing.allocator;
    const sample_csv =
        "1704067200000,42283.58,42298.62,42261.02,42298.61,35.92724,1704067259999,1519100.0,1000,15.0,634000.0,0\n" ++
        "1704067260000000,42298.62,42320.00,42290.00,42315.50,28.10000,1704067319999999,1188000.0,800,12.0,507000.0,0\n";

    // Compress into raw deflate stream and verify zero-full-buffer streaming inflate -> CandleSeries
    var compressed = try Io.Writer.Allocating.initCapacity(gpa, 1024);
    defer compressed.deinit();
    const c_win = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(c_win);
    var comp = try std.compress.flate.Compress.init(&compressed.writer, c_win, .raw, .level_3);
    try comp.writer.writeAll(sample_csv);
    try comp.finish();

    var in_reader = Io.Reader.fixed(compressed.written());
    const d_win = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(d_win);
    var decomp = std.compress.flate.Decompress.init(&in_reader, .raw, d_win);

    var series: CandleSeries = .empty;
    defer series.deinit(gpa);
    try streamParseBinanceCsv(&decomp.reader, gpa, &series);

    try std.testing.expectEqual(@as(usize, 2), series.len());
    try std.testing.expectEqual(@as(i64, 1704067200000), series.open_time.items[0]);
    try std.testing.expectEqual(@as(i64, 1704067260000), series.open_time.items[1]);
    try std.testing.expectApproxEqAbs(@as(f64, 42298.61), series.close.items[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 42315.50), series.close.items[1], 1e-9);
    try std.testing.expect(series.get(0).isValidOhlcv());
    try std.testing.expect(series.get(1).isValidOhlcv());
}
