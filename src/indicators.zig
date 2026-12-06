const std = @import("std");
const Allocator = std.mem.Allocator;

const nan = std.math.nan(f64);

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

    pub fn update(self: *Sma, value: f64) f64 {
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
        std.debug.assert(input.len == out.len);
        var sma = try Sma.init(gpa, period);
        defer sma.deinit(gpa);
        for (input, 0..) |x, i| {
            out[i] = sma.update(x);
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

    pub fn update(self: *Ema, x: f64) f64 {
        if (std.math.isNan(x)) return nan;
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
        std.debug.assert(input.len == out.len);
        var ema = try Ema.init(period);
        for (input, 0..) |x, i| {
            out[i] = ema.update(x);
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

    pub fn update(self: *Rsi, x: f64) f64 {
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
        std.debug.assert(input.len == out.len);
        var rsi = try Rsi.init(period);
        for (input, 0..) |x, i| {
            out[i] = rsi.update(x);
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

    pub fn update(self: *Macd, x: f64) MacdValue {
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
        std.debug.assert(input.len == out_macd.len and input.len == out_signal.len and input.len == out_hist.len);
        var m = try Macd.init(fast_period, slow_period, signal_period);
        for (input, 0..) |x, i| {
            const v = m.update(x);
            out_macd[i] = v.macd;
            out_signal[i] = v.signal;
            out_hist[i] = v.histogram;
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
        std.debug.assert(input.len == out_upper.len and input.len == out_middle.len and input.len == out_lower.len);
        var bb = try Bbands.init(gpa, period, std_mult);
        defer bb.deinit(gpa);
        for (input, 0..) |x, i| {
            const v = bb.update(x);
            out_upper[i] = v.upper;
            out_middle[i] = v.middle;
            out_lower[i] = v.lower;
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
// Reference Vector Accuracy Tests (< 1e-9 absolute error)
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
    // Period = 3 => alpha = 2 / 4 = 0.5
    // Prices: 22.27, 22.19, 22.08, 22.17, 22.18, 22.13
    // idx 2: SMA(3) = (22.27 + 22.19 + 22.08) / 3 = 22.18
    // idx 3: 0.5*22.17 + 0.5*22.18 = 22.175
    // idx 4: 0.5*22.18 + 0.5*22.175 = 22.1775
    // idx 5: 0.5*22.13 + 0.5*22.1775 = 22.15375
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
    // Classic J. Welles Wilder (1978) 14-period RSI textbook dataset
    const prices = [_]f64{
        44.34, 44.09, 44.15, 43.61, 44.33, 44.83, 45.10, 45.42, 45.84, 46.08,
        45.89, 46.03, 45.61, 46.28, 46.28, 46.00, 46.03, 46.41, 46.22, 45.64,
    };
    var out: [prices.len]f64 = undefined;
    try Rsi.computeSlice(&prices, 14, &out);

    for (0..14) |i| try std.testing.expect(std.math.isNan(out[i]));

    // Exact double-precision Wilder values verified analytically:
    // idx 14: sum_gain = 3.34, sum_loss = 1.40 => avg_g = 3.34/14, avg_l = 1.40/14 => RS = 3.34/1.40
    const exp14 = 100.0 - 100.0 / (1.0 + (3.34 / 1.40));
    try std.testing.expectApproxEqAbs(exp14, out[14], 1e-11);

    // idx 15: diff = -0.28 => avg_g = (3.34/14)*13/14, avg_l = ((1.40/14)*13 + 0.28)/14
    const ag15 = (3.34 / 14.0) * 13.0 / 14.0;
    const al15 = ((1.40 / 14.0) * 13.0 + 0.28) / 14.0;
    const exp15 = 100.0 - 100.0 / (1.0 + ag15 / al15);
    try std.testing.expectApproxEqAbs(exp15, out[15], 1e-11);

    // idx 16: diff = +0.03
    const ag16 = (ag15 * 13.0 + 0.03) / 14.0;
    const al16 = (al15 * 13.0) / 14.0;
    const exp16 = 100.0 - 100.0 / (1.0 + ag16 / al16);
    try std.testing.expectApproxEqAbs(exp16, out[16], 1e-11);
}

test "indicators: MACD reference vector < 1e-9" {
    // Fast=2 (alpha=2/3), Slow=4 (alpha=2/5=0.4), Signal=2 (alpha=2/3)
    const prices = [_]f64{ 10.0, 12.0, 14.0, 16.0, 18.0, 20.0 };
    var m: [prices.len]f64 = undefined;
    var s: [prices.len]f64 = undefined;
    var h: [prices.len]f64 = undefined;
    try Macd.computeSlice(&prices, 2, 4, 2, &m, &s, &h);

    // Fast EMA(2): idx1=11, idx2=13, idx3=15, idx4=17, idx5=19
    // Slow EMA(4): idx3=13, idx4=0.4*18+0.6*13=15.0, idx5=0.4*20+0.6*15=17.0
    // MACD: idx3=15-13=2.0, idx4=17-15=2.0, idx5=19-17=2.0
    // Signal(2) of MACD: idx4=(2+2)/2=2.0, idx5=2.0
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
    // High-price series around $100,000 where naive E[X^2] - E[X]^2 loses precision
    const prices = [_]f64{ 100_000.0, 100_002.0, 100_004.0, 100_006.0, 100_008.0 };
    var up: [prices.len]f64 = undefined;
    var mid: [prices.len]f64 = undefined;
    var lo: [prices.len]f64 = undefined;
    try Bbands.computeSlice(gpa, &prices, 4, 2.0, &up, &mid, &lo);

    // Window [100000, 100002, 100004, 100006]: mean = 100003, diffs = [-3, -1, 1, 3]
    // pop var = (9 + 1 + 1 + 9) / 4 = 5.0 => std = sqrt(5)
    const exp_sd = @sqrt(@as(f64, 5.0));
    try std.testing.expect(std.math.isNan(mid[2]));
    try std.testing.expectApproxEqAbs(@as(f64, 100_003.0), mid[3], 1e-12);
    try std.testing.expectApproxEqAbs(100_003.0 + 2.0 * exp_sd, up[3], 1e-11);
    try std.testing.expectApproxEqAbs(100_003.0 - 2.0 * exp_sd, lo[3], 1e-11);

    try std.testing.expectApproxEqAbs(@as(f64, 100_005.0), mid[4], 1e-12);
    try std.testing.expectApproxEqAbs(100_005.0 + 2.0 * exp_sd, up[4], 1e-11);
    try std.testing.expectApproxEqAbs(100_005.0 - 2.0 * exp_sd, lo[4], 1e-11);
}
