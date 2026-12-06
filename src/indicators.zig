const std = @import("std");
const Allocator = std.mem.Allocator;
const candle = @import("candle.zig");

const nan = std.math.nan(f64);

/// How stateful indicators respond to `FLAG_GAP_BOUNDARY` / `FLAG_MISSING` bars.
pub const OnGap = enum {
    /// Reset indicator warm-up state cleanly at any discontinuity boundary or missing sentinel.
    /// Prevents overnight/outage jumps from corrupting returns, RSI, EMA, MACD, or volatility bands.
    reset,
    /// Treat bars as contiguous regardless of gap boundary flags (only skipping explicit NaN values).
    ignore,
};

inline fn isBoundaryOrMissing(flags: ?[]const u8, idx: usize, on_gap: OnGap) struct { reset_before: bool, missing: bool } {
    if (flags) |fl| {
        const f = fl[idx];
        const missing = (f & candle.FLAG_MISSING) != 0;
        const boundary = (f & candle.FLAG_GAP_BOUNDARY) != 0;
        return .{
            .reset_before = (on_gap == .reset) and (boundary or missing),
            .missing = missing,
        };
    }
    return .{ .reset_before = false, .missing = false };
}

/// O(1) stateful streaming Simple Moving Average.
/// Uses periodic exact resynchronization to prevent floating-point drift over millions of bars.
pub const Sma = struct {
    buf: []f64,
    period: usize,
    pos: usize = 0,
    count: usize = 0,
    sum: f64 = 0.0,
    updates_since_resync: usize = 0,

    pub fn init(gpa: Allocator, period: usize) !Sma {
        if (period == 0) return error.InvalidPeriod;
        const buf = try gpa.alloc(f64, period);
        @memset(buf, 0.0);
        return .{ .buf = buf, .period = period };
    }

    pub fn deinit(self: *Sma, gpa: Allocator) void {
        gpa.free(self.buf);
        self.* = undefined;
    }

    pub fn reset(self: *Sma) void {
        self.pos = 0;
        self.count = 0;
        self.sum = 0.0;
        self.updates_since_resync = 0;
    }

    pub fn update(self: *Sma, value: f64) f64 {
        if (std.math.isNan(value)) {
            self.reset();
            return nan;
        }
        if (self.count < self.period) {
            self.buf[self.pos] = value;
            self.sum += value;
            self.pos = (self.pos + 1) % self.period;
            self.count += 1;
            if (self.count < self.period) return nan;
            return self.sum / @as(f64, @floatFromInt(self.period));
        }

        const old = self.buf[self.pos];
        self.buf[self.pos] = value;
        self.pos = (self.pos + 1) % self.period;
        self.sum += value - old;
        self.updates_since_resync += 1;

        if (self.updates_since_resync >= 4096) {
            var exact: f64 = 0.0;
            for (self.buf) |v| exact += v;
            self.sum = exact;
            self.updates_since_resync = 0;
        }
        return self.sum / @as(f64, @floatFromInt(self.period));
    }

    pub fn computeSlice(gpa: Allocator, input: []const f64, period: usize, out: []f64) !void {
        return computeSliceWithFlags(gpa, input, null, .ignore, period, out);
    }

    pub fn computeSliceWithFlags(
        gpa: Allocator,
        input: []const f64,
        flags: ?[]const u8,
        on_gap: OnGap,
        period: usize,
        out: []f64,
    ) !void {
        std.debug.assert(input.len == out.len);
        var sma = try Sma.init(gpa, period);
        defer sma.deinit(gpa);
        for (input, 0..) |x, i| {
            const g = isBoundaryOrMissing(flags, i, on_gap);
            if (g.reset_before) sma.reset();
            out[i] = if (g.missing) nan else sma.update(x);
        }
    }
};

/// O(1) stateful streaming Exponential Moving Average (SMA-seeded, standard TA-Lib / pandas-ta).
pub const Ema = struct {
    period: usize,
    alpha: f64,
    one_minus_alpha: f64,
    count: usize = 0,
    seed_sum: f64 = 0.0,
    value: f64 = nan,

    pub fn init(period: usize) !Ema {
        if (period == 0) return error.InvalidPeriod;
        const alpha = 2.0 / @as(f64, @floatFromInt(period + 1));
        return .{
            .period = period,
            .alpha = alpha,
            .one_minus_alpha = 1.0 - alpha,
        };
    }

    pub fn reset(self: *Ema) void {
        self.count = 0;
        self.seed_sum = 0.0;
        self.value = nan;
    }

    pub fn update(self: *Ema, x: f64) f64 {
        if (std.math.isNan(x)) {
            self.reset();
            return nan;
        }
        self.count += 1;
        if (self.count < self.period) {
            self.seed_sum += x;
            return nan;
        }
        if (self.count == self.period) {
            self.seed_sum += x;
            self.value = self.seed_sum / @as(f64, @floatFromInt(self.period));
            return self.value;
        }
        self.value = self.alpha * x + self.one_minus_alpha * self.value;
        return self.value;
    }

    pub fn computeSlice(input: []const f64, period: usize, out: []f64) !void {
        return computeSliceWithFlags(input, null, .ignore, period, out);
    }

    pub fn computeSliceWithFlags(
        input: []const f64,
        flags: ?[]const u8,
        on_gap: OnGap,
        period: usize,
        out: []f64,
    ) !void {
        std.debug.assert(input.len == out.len);
        var ema = try Ema.init(period);
        for (input, 0..) |x, i| {
            const g = isBoundaryOrMissing(flags, i, on_gap);
            if (g.reset_before) ema.reset();
            out[i] = if (g.missing) nan else ema.update(x);
        }
    }
};

/// O(1) stateful streaming Relative Strength Index (Wilder's RMA smoothing).
pub const Rsi = struct {
    period: usize,
    has_prev: bool = false,
    prev: f64 = 0.0,
    delta_count: usize = 0,
    sum_gain: f64 = 0.0,
    sum_loss: f64 = 0.0,
    avg_gain: f64 = 0.0,
    avg_loss: f64 = 0.0,

    pub fn init(period: usize) !Rsi {
        if (period == 0) return error.InvalidPeriod;
        return .{ .period = period };
    }

    pub fn reset(self: *Rsi) void {
        self.has_prev = false;
        self.prev = 0.0;
        self.delta_count = 0;
        self.sum_gain = 0.0;
        self.sum_loss = 0.0;
        self.avg_gain = 0.0;
        self.avg_loss = 0.0;
    }

    pub fn update(self: *Rsi, x: f64) f64 {
        if (std.math.isNan(x)) {
            self.reset();
            return nan;
        }
        if (!self.has_prev) {
            self.prev = x;
            self.has_prev = true;
            return nan;
        }

        const diff = x - self.prev;
        self.prev = x;
        const gain: f64 = if (diff > 0.0) diff else 0.0;
        const loss: f64 = if (diff < 0.0) -diff else 0.0;

        self.delta_count += 1;
        const p_f: f64 = @floatFromInt(self.period);

        if (self.delta_count < self.period) {
            self.sum_gain += gain;
            self.sum_loss += loss;
            return nan;
        }

        if (self.delta_count == self.period) {
            self.sum_gain += gain;
            self.sum_loss += loss;
            self.avg_gain = self.sum_gain / p_f;
            self.avg_loss = self.sum_loss / p_f;
        } else {
            self.avg_gain = (self.avg_gain * (p_f - 1.0) + gain) / p_f;
            self.avg_loss = (self.avg_loss * (p_f - 1.0) + loss) / p_f;
        }

        if (self.avg_loss == 0.0) {
            return if (self.avg_gain == 0.0) 50.0 else 100.0;
        }
        const rs = self.avg_gain / self.avg_loss;
        return 100.0 - (100.0 / (1.0 + rs));
    }

    pub fn computeSlice(input: []const f64, period: usize, out: []f64) !void {
        return computeSliceWithFlags(input, null, .ignore, period, out);
    }

    pub fn computeSliceWithFlags(
        input: []const f64,
        flags: ?[]const u8,
        on_gap: OnGap,
        period: usize,
        out: []f64,
    ) !void {
        std.debug.assert(input.len == out.len);
        var rsi = try Rsi.init(period);
        for (input, 0..) |x, i| {
            const g = isBoundaryOrMissing(flags, i, on_gap);
            if (g.reset_before) rsi.reset();
            out[i] = if (g.missing) nan else rsi.update(x);
        }
    }
};

pub const MacdValue = struct {
    macd: f64,
    signal: f64,
    histogram: f64,
};

/// O(1) stateful streaming MACD (Moving Average Convergence Divergence).
pub const Macd = struct {
    fast: Ema,
    slow: Ema,
    signal: Ema,

    pub fn init(fast_period: usize, slow_period: usize, signal_period: usize) !Macd {
        if (fast_period == 0 or slow_period == 0 or signal_period == 0) return error.InvalidPeriod;
        return .{
            .fast = try Ema.init(fast_period),
            .slow = try Ema.init(slow_period),
            .signal = try Ema.init(signal_period),
        };
    }

    pub fn reset(self: *Macd) void {
        self.fast.reset();
        self.slow.reset();
        self.signal.reset();
    }

    pub fn update(self: *Macd, x: f64) MacdValue {
        if (std.math.isNan(x)) {
            self.reset();
            return .{ .macd = nan, .signal = nan, .histogram = nan };
        }
        const f = self.fast.update(x);
        const s = self.slow.update(x);
        if (std.math.isNan(f) or std.math.isNan(s)) {
            return .{ .macd = nan, .signal = nan, .histogram = nan };
        }
        const macd_line = f - s;
        const sig_line = self.signal.update(macd_line);
        const hist = if (std.math.isNan(sig_line)) nan else macd_line - sig_line;
        return .{
            .macd = macd_line,
            .signal = sig_line,
            .histogram = hist,
        };
    }

    pub fn computeSlice(
        input: []const f64,
        fast_period: usize,
        slow_period: usize,
        signal_period: usize,
        out_macd: []f64,
        out_signal: []f64,
        out_hist: []f64,
    ) !void {
        return computeSliceWithFlags(input, null, .ignore, fast_period, slow_period, signal_period, out_macd, out_signal, out_hist);
    }

    pub fn computeSliceWithFlags(
        input: []const f64,
        flags: ?[]const u8,
        on_gap: OnGap,
        fast_period: usize,
        slow_period: usize,
        signal_period: usize,
        out_macd: []f64,
        out_signal: []f64,
        out_hist: []f64,
    ) !void {
        std.debug.assert(input.len == out_macd.len and input.len == out_signal.len and input.len == out_hist.len);
        var m = try Macd.init(fast_period, slow_period, signal_period);
        for (input, 0..) |x, i| {
            const g = isBoundaryOrMissing(flags, i, on_gap);
            if (g.reset_before) m.reset();
            if (g.missing) {
                out_macd[i] = nan;
                out_signal[i] = nan;
                out_hist[i] = nan;
            } else {
                const v = m.update(x);
                out_macd[i] = v.macd;
                out_signal[i] = v.signal;
                out_hist[i] = v.histogram;
            }
        }
    }
};

pub const BbandsValue = struct {
    upper: f64,
    middle: f64,
    lower: f64,
};

/// O(1) stateful streaming Bollinger Bands (population std dev, ddof=0, matching TA-Lib / pandas-ta).
/// Uses a shifted reference anchor `anchor` so sum((x - anchor)^2) avoids catastrophic cancellation
/// on high-priced assets like BTC ($100,000+), maintaining < 1e-9 accuracy in O(1) per bar.
pub const Bbands = struct {
    buf: []f64,
    period: usize,
    std_mult: f64,
    pos: usize = 0,
    count: usize = 0,
    anchor: f64 = 0.0,
    has_anchor: bool = false,
    sum_d: f64 = 0.0,
    sum_d2: f64 = 0.0,
    updates_since_resync: usize = 0,

    pub fn init(gpa: Allocator, period: usize, std_mult: f64) !Bbands {
        if (period == 0) return error.InvalidPeriod;
        const buf = try gpa.alloc(f64, period);
        @memset(buf, 0.0);
        return .{
            .buf = buf,
            .period = period,
            .std_mult = std_mult,
        };
    }

    pub fn deinit(self: *Bbands, gpa: Allocator) void {
        gpa.free(self.buf);
        self.* = undefined;
    }

    pub fn reset(self: *Bbands) void {
        self.pos = 0;
        self.count = 0;
        self.anchor = 0.0;
        self.has_anchor = false;
        self.sum_d = 0.0;
        self.sum_d2 = 0.0;
        self.updates_since_resync = 0;
    }

    fn resync(self: *Bbands) void {
        const p_f: f64 = @floatFromInt(self.period);
        var mean: f64 = 0.0;
        for (self.buf) |v| mean += v;
        mean /= p_f;
        self.anchor = mean;
        var sd: f64 = 0.0;
        var sd2: f64 = 0.0;
        for (self.buf) |v| {
            const d = v - self.anchor;
            sd += d;
            sd2 += d * d;
        }
        self.sum_d = sd;
        self.sum_d2 = sd2;
        self.updates_since_resync = 0;
    }

    pub fn update(self: *Bbands, x: f64) BbandsValue {
        if (std.math.isNan(x)) {
            self.reset();
            return .{ .upper = nan, .middle = nan, .lower = nan };
        }
        if (!self.has_anchor) {
            self.anchor = x;
            self.has_anchor = true;
        }
        const d_new = x - self.anchor;

        if (self.count < self.period) {
            self.buf[self.pos] = x;
            self.pos = (self.pos + 1) % self.period;
            self.count += 1;
            self.sum_d += d_new;
            self.sum_d2 += d_new * d_new;
            if (self.count < self.period) {
                return .{ .upper = nan, .middle = nan, .lower = nan };
            }
        } else {
            const old = self.buf[self.pos];
            const d_old = old - self.anchor;
            self.buf[self.pos] = x;
            self.pos = (self.pos + 1) % self.period;
            self.sum_d += d_new - d_old;
            self.sum_d2 += (d_new * d_new) - (d_old * d_old);
            self.updates_since_resync += 1;
            if (self.updates_since_resync >= 2048) {
                self.resync();
            }
        }

        const p_f: f64 = @floatFromInt(self.period);
        const mean_d = self.sum_d / p_f;
        const middle = self.anchor + mean_d;
        const variance = @max(0.0, (self.sum_d2 / p_f) - (mean_d * mean_d));
        const sd = @sqrt(variance);
        return .{
            .upper = middle + self.std_mult * sd,
            .middle = middle,
            .lower = middle - self.std_mult * sd,
        };
    }

    pub fn computeSlice(
        gpa: Allocator,
        input: []const f64,
        period: usize,
        std_mult: f64,
        out_upper: []f64,
        out_middle: []f64,
        out_lower: []f64,
    ) !void {
        return computeSliceWithFlags(gpa, input, null, .ignore, period, std_mult, out_upper, out_middle, out_lower);
    }

    pub fn computeSliceWithFlags(
        gpa: Allocator,
        input: []const f64,
        flags: ?[]const u8,
        on_gap: OnGap,
        period: usize,
        std_mult: f64,
        out_upper: []f64,
        out_middle: []f64,
        out_lower: []f64,
    ) !void {
        std.debug.assert(input.len == out_upper.len and input.len == out_middle.len and input.len == out_lower.len);
        var bb = try Bbands.init(gpa, period, std_mult);
        defer bb.deinit(gpa);
        for (input, 0..) |x, i| {
            const g = isBoundaryOrMissing(flags, i, on_gap);
            if (g.reset_before) bb.reset();
            if (g.missing) {
                out_upper[i] = nan;
                out_middle[i] = nan;
                out_lower[i] = nan;
            } else {
                const v = bb.update(x);
                out_upper[i] = v.upper;
                out_middle[i] = v.middle;
                out_lower[i] = v.lower;
            }
        }
    }
};

/// Parsed indicator specification for CLI `--add` (e.g. `rsi:14,ema:20,macd:12:26:9,bbands:20:2`).
pub const IndicatorSpec = union(enum) {
    sma: usize,
    ema: usize,
    rsi: usize,
    macd: struct { fast: usize, slow: usize, signal: usize },
    bbands: struct { period: usize, std_mult: f64 },
};

pub fn parseSpecList(gpa: Allocator, spec_str: []const u8) ![]IndicatorSpec {
    var list: std.ArrayList(IndicatorSpec) = .empty;
    errdefer list.deinit(gpa);

    var it = std.mem.tokenizeScalar(u8, spec_str, ',');
    while (it.next()) |token| {
        const trimmed = std.mem.trim(u8, token, " \t");
        if (trimmed.len == 0) continue;

        var parts = std.mem.splitScalar(u8, trimmed, ':');
        const name = parts.next() orelse return error.InvalidIndicatorSpec;

        if (std.ascii.eqlIgnoreCase(name, "sma")) {
            const p_str = parts.next() orelse "20";
            try list.append(gpa, .{ .sma = try std.fmt.parseInt(usize, p_str, 10) });
        } else if (std.ascii.eqlIgnoreCase(name, "ema")) {
            const p_str = parts.next() orelse "20";
            try list.append(gpa, .{ .ema = try std.fmt.parseInt(usize, p_str, 10) });
        } else if (std.ascii.eqlIgnoreCase(name, "rsi")) {
            const p_str = parts.next() orelse "14";
            try list.append(gpa, .{ .rsi = try std.fmt.parseInt(usize, p_str, 10) });
        } else if (std.ascii.eqlIgnoreCase(name, "macd")) {
            const fast_str = parts.next() orelse "12";
            const slow_str = parts.next() orelse "26";
            const sig_str = parts.next() orelse "9";
            try list.append(gpa, .{ .macd = .{
                .fast = try std.fmt.parseInt(usize, fast_str, 10),
                .slow = try std.fmt.parseInt(usize, slow_str, 10),
                .signal = try std.fmt.parseInt(usize, sig_str, 10),
            } });
        } else if (std.ascii.eqlIgnoreCase(name, "bbands")) {
            const p_str = parts.next() orelse "20";
            const mult_str = parts.next() orelse "2";
            try list.append(gpa, .{ .bbands = .{
                .period = try std.fmt.parseInt(usize, p_str, 10),
                .std_mult = try std.fmt.parseFloat(f64, mult_str),
            } });
        } else {
            return error.UnknownIndicator;
        }
    }

    return list.toOwnedSlice(gpa);
}

// ============================================================================
// Reference Vector Accuracy & Gap-Boundary Reset Tests
// ============================================================================

test "indicators: SMA reference accuracy < 1e-9" {
    const gpa = std.testing.allocator;
    const prices = [_]f64{ 10.0, 11.0, 12.0, 13.0, 14.0, 15.0, 16.0 };
    var out: [prices.len]f64 = undefined;
    try Sma.computeSlice(gpa, &prices, 3, &out);

    try std.testing.expect(std.math.isNan(out[0]));
    try std.testing.expect(std.math.isNan(out[1]));
    try std.testing.expectApproxEqAbs(@as(f64, 11.0), out[2], 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 12.0), out[3], 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 13.0), out[4], 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 14.0), out[5], 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 15.0), out[6], 1e-12);
}

test "indicators: EMA reference accuracy < 1e-9" {
    const prices = [_]f64{ 22.27, 22.19, 22.08, 22.17, 22.18, 22.13 };
    var out: [prices.len]f64 = undefined;
    try Ema.computeSlice(&prices, 3, &out);

    try std.testing.expect(std.math.isNan(out[0]));
    try std.testing.expect(std.math.isNan(out[1]));
    try std.testing.expectApproxEqAbs(@as(f64, 22.18), out[2], 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 22.175), out[3], 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 22.1775), out[4], 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 22.15375), out[5], 1e-12);
}

test "indicators: Wilder RSI reference vector < 1e-9" {
    const prices = [_]f64{
        44.34, 44.09, 44.15, 43.61, 44.33, 44.83, 45.10, 45.42, 45.84, 46.08,
        45.89, 46.03, 45.61, 46.28, 46.28, 46.00, 46.03, 46.41, 46.22, 45.64,
    };
    var out: [prices.len]f64 = undefined;
    try Rsi.computeSlice(&prices, 14, &out);

    for (0..14) |i| try std.testing.expect(std.math.isNan(out[i]));

    const exp14 = 100.0 - 100.0 / (1.0 + (3.34 / 1.40));
    try std.testing.expectApproxEqAbs(exp14, out[14], 1e-11);

    const ag15 = (3.34 / 14.0) * 13.0 / 14.0;
    const al15 = ((1.40 / 14.0) * 13.0 + 0.28) / 14.0;
    const exp15 = 100.0 - 100.0 / (1.0 + ag15 / al15);
    try std.testing.expectApproxEqAbs(exp15, out[15], 1e-11);

    const ag16 = (ag15 * 13.0 + 0.03) / 14.0;
    const al16 = (al15 * 13.0) / 14.0;
    const exp16 = 100.0 - 100.0 / (1.0 + ag16 / al16);
    try std.testing.expectApproxEqAbs(exp16, out[16], 1e-11);
}

test "indicators: MACD reference vector < 1e-9" {
    const prices = [_]f64{ 10.0, 12.0, 14.0, 16.0, 18.0, 20.0 };
    var m: [prices.len]f64 = undefined;
    var s: [prices.len]f64 = undefined;
    var h: [prices.len]f64 = undefined;
    try Macd.computeSlice(&prices, 2, 4, 2, &m, &s, &h);

    try std.testing.expect(std.math.isNan(m[2]));
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), m[3], 1e-12);
    try std.testing.expect(std.math.isNan(s[3]));
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), m[4], 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), s[4], 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), h[4], 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), m[5], 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), s[5], 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), h[5], 1e-12);
}

test "indicators: Bollinger Bands reference & high-price numerical stability < 1e-9" {
    const gpa = std.testing.allocator;
    const prices = [_]f64{ 100_000.0, 100_002.0, 100_004.0, 100_006.0, 100_008.0 };
    var up: [prices.len]f64 = undefined;
    var mid: [prices.len]f64 = undefined;
    var lo: [prices.len]f64 = undefined;
    try Bbands.computeSlice(gpa, &prices, 4, 2.0, &up, &mid, &lo);

    const exp_sd = @sqrt(@as(f64, 5.0));
    try std.testing.expect(std.math.isNan(mid[2]));
    try std.testing.expectApproxEqAbs(@as(f64, 100_003.0), mid[3], 1e-12);
    try std.testing.expectApproxEqAbs(100_003.0 + 2.0 * exp_sd, up[3], 1e-11);
    try std.testing.expectApproxEqAbs(100_003.0 - 2.0 * exp_sd, lo[3], 1e-11);

    try std.testing.expectApproxEqAbs(@as(f64, 100_005.0), mid[4], 1e-12);
    try std.testing.expectApproxEqAbs(100_005.0 + 2.0 * exp_sd, up[4], 1e-11);
    try std.testing.expectApproxEqAbs(100_005.0 - 2.0 * exp_sd, lo[4], 1e-11);
}

test "indicators: gap-boundary reset prevents cross-gap return contamination" {
    const gpa = std.testing.allocator;
    const prices = [_]f64{ 100.0, 101.0, 102.0, 500.0, 501.0, 502.0 };
    const flags = [_]u8{ 0, 0, 0, candle.FLAG_GAP_BOUNDARY, 0, 0 };

    var ema_out: [6]f64 = undefined;
    try Ema.computeSliceWithFlags(&prices, &flags, .reset, 3, &ema_out);
    try std.testing.expectApproxEqAbs(@as(f64, 101.0), ema_out[2], 1e-12);
    try std.testing.expect(std.math.isNan(ema_out[3]));
    try std.testing.expect(std.math.isNan(ema_out[4]));
    try std.testing.expectApproxEqAbs(@as(f64, 501.0), ema_out[5], 1e-12);

    var sma_out: [6]f64 = undefined;
    try Sma.computeSliceWithFlags(gpa, &prices, &flags, .reset, 3, &sma_out);
    try std.testing.expect(std.math.isNan(sma_out[3]));
    try std.testing.expect(std.math.isNan(sma_out[4]));
    try std.testing.expectApproxEqAbs(@as(f64, 501.0), sma_out[5], 1e-12);

    var rsi_out: [6]f64 = undefined;
    try Rsi.computeSliceWithFlags(&prices, &flags, .reset, 2, &rsi_out);
    try std.testing.expectApproxEqAbs(@as(f64, 100.0), rsi_out[2], 1e-12);
    try std.testing.expect(std.math.isNan(rsi_out[3]));
    try std.testing.expect(std.math.isNan(rsi_out[4]));
    try std.testing.expectApproxEqAbs(@as(f64, 100.0), rsi_out[5], 1e-12);
}
