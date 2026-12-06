const std = @import("std");
const Allocator = std.mem.Allocator;

/// Bitmask provenance & discontinuity flags stored per candle in `CandleSeries.flags`.
pub const FLAG_REAL: u8 = 0x00;
/// Opt-in simulated bar (e.g. Geometric Brownian Bridge). Never emitted by default repair.
pub const FLAG_SYNTHETIC: u8 = 0x01;
/// Strictly causal flat carry-forward bar (O=H=L=C=prev_close, V=0) for short zero-trade lulls.
pub const FLAG_CARRY_FORWARD: u8 = 0x02;
/// First real bar immediately following an unfilled discontinuity (session close, weekend, outage).
pub const FLAG_GAP_BOUNDARY: u8 = 0x04;
/// Authentic market bar spliced from a secondary fallback source to patch a feed outage.
pub const FLAG_SPLICED: u8 = 0x08;
/// Explicit NaN sentinel row emitted on a dense fixed-stride grid (`--mode mask --nan-grid`).
pub const FLAG_MISSING: u8 = 0x10;

/// Single OHLCV candle (AoS view for streaming parsers and aggregators).
pub const Candle = struct {
    open_time: i64,
    open: f64,
    high: f64,
    low: f64,
    close: f64,
    volume: f64,
    flags: u8 = FLAG_REAL,

    pub fn isValidOhlcv(self: Candle) bool {
        if ((self.flags & FLAG_MISSING) != 0) return true;
        if (!std.math.isFinite(self.open) or
            !std.math.isFinite(self.high) or
            !std.math.isFinite(self.low) or
            !std.math.isFinite(self.close) or
            !std.math.isFinite(self.volume))
        {
            return false;
        }
        if (self.volume < 0.0) return false;
        const hi_body = @max(self.open, self.close);
        const lo_body = @min(self.open, self.close);
        return self.high >= hi_body and self.low <= lo_body and self.low <= self.high;
    }
};

/// Structure-of-Arrays (SoA) columnar container for OHLCV time series.
/// Layout matches `.alx` columnar storage for cache-friendly indicator loops.
pub const CandleSeries = struct {
    open_time: std.ArrayList(i64) = .empty,
    open: std.ArrayList(f64) = .empty,
    high: std.ArrayList(f64) = .empty,
    low: std.ArrayList(f64) = .empty,
    close: std.ArrayList(f64) = .empty,
    volume: std.ArrayList(f64) = .empty,
    flags: std.ArrayList(u8) = .empty,

    pub const empty: CandleSeries = .{};

    pub fn deinit(self: *CandleSeries, gpa: Allocator) void {
        self.open_time.deinit(gpa);
        self.open.deinit(gpa);
        self.high.deinit(gpa);
        self.low.deinit(gpa);
        self.close.deinit(gpa);
        self.volume.deinit(gpa);
        self.flags.deinit(gpa);
        self.* = .empty;
    }

    pub fn len(self: *const CandleSeries) usize {
        return self.open_time.items.len;
    }

    pub fn ensureTotalCapacity(self: *CandleSeries, gpa: Allocator, cap: usize) !void {
        try self.open_time.ensureTotalCapacity(gpa, cap);
        try self.open.ensureTotalCapacity(gpa, cap);
        try self.high.ensureTotalCapacity(gpa, cap);
        try self.low.ensureTotalCapacity(gpa, cap);
        try self.close.ensureTotalCapacity(gpa, cap);
        try self.volume.ensureTotalCapacity(gpa, cap);
        try self.flags.ensureTotalCapacity(gpa, cap);
    }

    pub fn append(self: *CandleSeries, gpa: Allocator, c: Candle) !void {
        try self.open_time.append(gpa, c.open_time);
        errdefer _ = self.open_time.pop();
        try self.open.append(gpa, c.open);
        errdefer _ = self.open.pop();
        try self.high.append(gpa, c.high);
        errdefer _ = self.high.pop();
        try self.low.append(gpa, c.low);
        errdefer _ = self.low.pop();
        try self.close.append(gpa, c.close);
        errdefer _ = self.close.pop();
        try self.volume.append(gpa, c.volume);
        errdefer _ = self.volume.pop();
        try self.flags.append(gpa, c.flags);
    }

    pub fn get(self: *const CandleSeries, idx: usize) Candle {
        return .{
            .open_time = self.open_time.items[idx],
            .open = self.open.items[idx],
            .high = self.high.items[idx],
            .low = self.low.items[idx],
            .close = self.close.items[idx],
            .volume = self.volume.items[idx],
            .flags = self.flags.items[idx],
        };
    }

    pub fn isSynthetic(self: *const CandleSeries, idx: usize) bool {
        return (self.flags.items[idx] & FLAG_SYNTHETIC) != 0;
    }

    pub fn isCarryForward(self: *const CandleSeries, idx: usize) bool {
        return (self.flags.items[idx] & FLAG_CARRY_FORWARD) != 0;
    }

    pub fn isGapBoundary(self: *const CandleSeries, idx: usize) bool {
        return (self.flags.items[idx] & FLAG_GAP_BOUNDARY) != 0;
    }

    pub fn isSpliced(self: *const CandleSeries, idx: usize) bool {
        return (self.flags.items[idx] & FLAG_SPLICED) != 0;
    }

    pub fn isMissing(self: *const CandleSeries, idx: usize) bool {
        return (self.flags.items[idx] & FLAG_MISSING) != 0;
    }

    pub fn syntheticCount(self: *const CandleSeries) usize {
        var count: usize = 0;
        for (self.flags.items) |f| {
            if ((f & FLAG_SYNTHETIC) != 0) count += 1;
        }
        return count;
    }

    pub fn isSorted(self: *const CandleSeries) bool {
        const ts = self.open_time.items;
        if (ts.len < 2) return true;
        for (1..ts.len) |i| {
            if (ts[i] < ts[i - 1]) return false;
        }
        return true;
    }

    /// Sort all columns in-place by `open_time` ascending using an index permutation.
    pub fn sortByTime(self: *CandleSeries, gpa: Allocator) !void {
        const n = self.len();
        if (n < 2 or self.isSorted()) return;

        const indices = try gpa.alloc(usize, n);
        defer gpa.free(indices);
        for (0..n) |i| indices[i] = i;

        const Ctx = struct {
            times: []const i64,
            pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
                return ctx.times[a] < ctx.times[b];
            }
        };
        std.mem.sortUnstable(usize, indices, Ctx{ .times = self.open_time.items }, Ctx.lessThan);

        var sorted: CandleSeries = .empty;
        errdefer sorted.deinit(gpa);
        try sorted.ensureTotalCapacity(gpa, n);
        for (indices) |idx| {
            try sorted.append(gpa, self.get(idx));
        }
        self.deinit(gpa);
        self.* = sorted;
    }

    pub const ValidationReport = struct {
        invalid_ohlc_count: usize = 0,
        non_monotonic_count: usize = 0,
        gap_count: usize = 0,
        missing_bars: usize = 0,
        synthetic_count: usize = 0,
        carry_forward_count: usize = 0,
        gap_boundary_count: usize = 0,
        spliced_count: usize = 0,
        missing_sentinel_count: usize = 0,
    };

    pub fn inspect(self: *const CandleSeries, interval_ms: i64) ValidationReport {
        var report: ValidationReport = .{};
        const n = self.len();
        const gap_threshold = @divTrunc(interval_ms * 3, 2);

        for (0..n) |i| {
            const c = self.get(i);
            if (!c.isValidOhlcv()) report.invalid_ohlc_count += 1;
            if ((c.flags & FLAG_SYNTHETIC) != 0) report.synthetic_count += 1;
            if ((c.flags & FLAG_CARRY_FORWARD) != 0) report.carry_forward_count += 1;
            if ((c.flags & FLAG_GAP_BOUNDARY) != 0) report.gap_boundary_count += 1;
            if ((c.flags & FLAG_SPLICED) != 0) report.spliced_count += 1;
            if ((c.flags & FLAG_MISSING) != 0) report.missing_sentinel_count += 1;
            if (i > 0) {
                const delta = c.open_time - self.open_time.items[i - 1];
                if (delta <= 0) {
                    report.non_monotonic_count += 1;
                } else if (interval_ms > 0 and delta > gap_threshold) {
                    report.gap_count += 1;
                    const missing = @divTrunc(delta, interval_ms) - 1;
                    if (missing > 0) report.missing_bars += @intCast(missing);
                }
            }
        }
        return report;
    }
};

/// Civil UTC date-time representation.
pub const CivilDateTime = struct {
    year: i32,
    month: u8, // 1..12
    day: u8, // 1..31
    hour: u8, // 0..23
    minute: u8, // 0..59
    second: u8, // 0..59
    ms: u16, // 0..999
};

/// Howard Hinnant's algorithm: days since 1970-01-01 from civil date (UTC).
pub fn daysFromCivil(year: i32, month: u8, day: u8) i64 {
    const y: i64 = @as(i64, year) - @intFromBool(month <= 2);
    const era: i64 = @divFloor(y, 400);
    const yoe: i64 = y - era * 400; // [0, 399]
    const m: i64 = month;
    const d: i64 = day;
    const doy: i64 = @divTrunc(153 * (m + (if (m > 2) @as(i64, -3) else @as(i64, 9))) + 2, 5) + d - 1;
    const doe: i64 = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

/// Convert civil UTC date-time to Unix epoch milliseconds.
pub fn dateToEpochMs(year: i32, month: u8, day: u8, hour: u8, minute: u8, second: u8, ms: u16) i64 {
    const days = daysFromCivil(year, month, day);
    const secs = days * 86400 +
        @as(i64, hour) * 3600 +
        @as(i64, minute) * 60 +
        @as(i64, second);
    return secs * 1000 + @as(i64, ms);
}

/// Howard Hinnant's inverse algorithm: Unix epoch milliseconds to civil UTC date-time.
pub fn epochMsToCivil(epoch_ms: i64) CivilDateTime {
    const total_secs = @divFloor(epoch_ms, 1000);
    const rem_ms: u16 = @intCast(@mod(epoch_ms, 1000));
    const days = @divFloor(total_secs, 86400);
    const secs_of_day: u32 = @intCast(@mod(total_secs, 86400));

    const z: i64 = days + 719468;
    const era: i64 = @divFloor(z, 146097);
    const doe: i64 = z - era * 146097;
    const yoe: i64 = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36524) - @divTrunc(doe, 146096), 365);
    const y: i64 = yoe + era * 400;
    const doy: i64 = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100));
    const mp: i64 = @divTrunc(5 * doy + 2, 153);
    const d: i64 = doy - @divTrunc(153 * mp + 2, 5) + 1;
    const m: i64 = mp + (if (mp < 10) @as(i64, 3) else @as(i64, -9));
    const final_year: i32 = @intCast(y + @intFromBool(m <= 2));

    return .{
        .year = final_year,
        .month = @intCast(m),
        .day = @intCast(d),
        .hour = @intCast(secs_of_day / 3600),
        .minute = @intCast((secs_of_day % 3600) / 60),
        .second = @intCast(secs_of_day % 60),
        .ms = rem_ms,
    };
}

pub const YearMonth = struct { year: i32, month: u8 };
pub const YearMonthDay = struct { year: i32, month: u8, day: u8 };

pub fn parseYyyyMm(s: []const u8) !YearMonth {
    if (s.len != 7 or s[4] != '-') return error.InvalidDateFormat;
    const year = try std.fmt.parseInt(i32, s[0..4], 10);
    const month = try std.fmt.parseInt(u8, s[5..7], 10);
    if (month < 1 or month > 12) return error.InvalidDateFormat;
    return .{ .year = year, .month = month };
}

pub fn parseYyyyMmDd(s: []const u8) !YearMonthDay {
    if (s.len != 10 or s[4] != '-' or s[7] != '-') return error.InvalidDateFormat;
    const year = try std.fmt.parseInt(i32, s[0..4], 10);
    const month = try std.fmt.parseInt(u8, s[5..7], 10);
    const day = try std.fmt.parseInt(u8, s[8..10], 10);
    if (month < 1 or month > 12 or day < 1 or day > 31) return error.InvalidDateFormat;
    return .{ .year = year, .month = month, .day = day };
}

/// Parse interval string ("1m", "5m", "15m", "1h", "4h", "1d", or raw milliseconds).
pub fn parseIntervalMs(s: []const u8) !i64 {
    if (std.mem.eql(u8, s, "1m")) return 60_000;
    if (std.mem.eql(u8, s, "5m")) return 300_000;
    if (std.mem.eql(u8, s, "15m")) return 900_000;
    if (std.mem.eql(u8, s, "30m")) return 1_800_000;
    if (std.mem.eql(u8, s, "1h")) return 3_600_000;
    if (std.mem.eql(u8, s, "4h")) return 14_400_000;
    if (std.mem.eql(u8, s, "1d")) return 86_400_000;
    const ms = try std.fmt.parseInt(i64, s, 10);
    if (ms <= 0) return error.InvalidInterval;
    return ms;
}

test "civil date roundtrip across leap years" {
    const cases = [_]CivilDateTime{
        .{ .year = 1970, .month = 1, .day = 1, .hour = 0, .minute = 0, .second = 0, .ms = 0 },
        .{ .year = 2024, .month = 2, .day = 29, .hour = 23, .minute = 59, .second = 59, .ms = 500 },
        .{ .year = 2024, .month = 12, .day = 10, .hour = 14, .minute = 30, .second = 0, .ms = 0 },
        .{ .year = 2025, .month = 1, .day = 1, .hour = 0, .minute = 1, .second = 0, .ms = 0 },
    };
    for (cases) |c| {
        const ms = dateToEpochMs(c.year, c.month, c.day, c.hour, c.minute, c.second, c.ms);
        const back = epochMsToCivil(ms);
        try std.testing.expectEqual(c, back);
    }
    try std.testing.expectEqual(@as(i64, 0), dateToEpochMs(1970, 1, 1, 0, 0, 0, 0));
    try std.testing.expectEqual(@as(i64, 1704067200000), dateToEpochMs(2024, 1, 1, 0, 0, 0, 0));
}

test "CandleSeries sort and inspect" {
    const gpa = std.testing.allocator;
    var s: CandleSeries = .empty;
    defer s.deinit(gpa);

    try s.append(gpa, .{ .open_time = 180_000, .open = 102, .high = 105, .low = 101, .close = 104, .volume = 10 });
    try s.append(gpa, .{ .open_time = 0, .open = 100, .high = 102, .low = 99, .close = 101, .volume = 5 });

    try std.testing.expect(!s.isSorted());
    try s.sortByTime(gpa);
    try std.testing.expect(s.isSorted());
    try std.testing.expectEqual(@as(i64, 0), s.open_time.items[0]);
    try std.testing.expectEqual(@as(i64, 180_000), s.open_time.items[1]);

    const rep = s.inspect(60_000);
    try std.testing.expectEqual(@as(usize, 0), rep.invalid_ohlc_count);
    try std.testing.expectEqual(@as(usize, 1), rep.gap_count);
    try std.testing.expectEqual(@as(usize, 2), rep.missing_bars);
}
