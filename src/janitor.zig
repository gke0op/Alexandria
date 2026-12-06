const std = @import("std");
const Allocator = std.mem.Allocator;
const candle = @import("candle.zig");
const Candle = candle.Candle;
const CandleSeries = candle.CandleSeries;

pub const RepairOptions = struct {
    /// Expected candle interval in milliseconds (default: 60,000 = 1 minute).
    interval_ms: i64 = 60_000,
    /// Number of preceding bars used to estimate local realized log-return volatility.
    lookback: usize = 100,
    /// Deterministic seed for Xoshiro256 PRNG.
    seed: u64 = 42,
    /// Scale factor for synthetic intrabar high/low wick extension relative to sigma.
    wick_scale: f64 = 0.25,
};

pub const RepairStats = struct {
    gaps_repaired: usize = 0,
    candles_inserted: usize = 0,
};

/// Compute local realized volatility (sample std dev of consecutive log returns)
/// over up to `lookback` bars ending at `end_idx` (inclusive).
pub fn localLogVolatility(closes: []const f64, end_idx: usize, lookback: usize) f64 {
    if (closes.len < 2 or end_idx == 0) return 0.0;
    const clamped_end = @min(end_idx, closes.len - 1);
    const start_idx = if (clamped_end >= lookback) clamped_end - lookback else 0;

    // Welford's online variance over log returns ln(p_t / p_{t-1}).
    var count: usize = 0;
    var mean: f64 = 0.0;
    var m2: f64 = 0.0;

    var i: usize = start_idx + 1;
    while (i <= clamped_end) : (i += 1) {
        const p0 = closes[i - 1];
        const p1 = closes[i];
        if (p0 <= 0.0 or p1 <= 0.0 or !std.math.isFinite(p0) or !std.math.isFinite(p1)) continue;
        const r = @log(p1 / p0);
        if (!std.math.isFinite(r)) continue;
        count += 1;
        const delta = r - mean;
        mean += delta / @as(f64, @floatFromInt(count));
        const delta2 = r - mean;
        m2 += delta * delta2;
    }

    if (count < 2) return 0.0;
    const variance = m2 / @as(f64, @floatFromInt(count - 1));
    return @sqrt(@max(0.0, variance));
}

/// Generate a true correlated Geometric Brownian Bridge in log-price space.
///
/// Given endpoints `start_price > 0` at t=0 and `end_price > 0` at t=T=n_steps+1,
/// writes `n_steps` interior close prices into `out_prices` (which must have len == n_steps):
///
///   W(0) = 0,  W(k) = W(k-1) + Z_k,   Z_k ~ N(0, 1) i.i.d. for k = 1..T
///   B(k) = W(k) - (k / T) * W(T)      (exact correlated Brownian Bridge; B(0)=B(T)=0)
///   log_p(k) = log(a) + (k / T) * (log(b) - log(a)) + sigma * B(k)
///   p(k) = exp(log_p(k))
pub fn generateGeometricBridge(
    gpa: Allocator,
    start_price: f64,
    end_price: f64,
    sigma: f64,
    rand: std.Random,
    out_prices: []f64,
) !void {
    const n_steps = out_prices.len;
    if (n_steps == 0) return;

    const total_steps = n_steps + 1; // T = n_steps + 1
    const t_total: f64 = @floatFromInt(total_steps);

    // Fallback to linear interpolation only if endpoints are non-positive.
    if (start_price <= 0.0 or end_price <= 0.0) {
        for (0..n_steps) |idx| {
            const frac = @as(f64, @floatFromInt(idx + 1)) / t_total;
            out_prices[idx] = start_price + frac * (end_price - start_price);
        }
        return;
    }

    const log_a = @log(start_price);
    const log_b = @log(end_price);
    const log_diff = log_b - log_a;

    // Generate cumulative Wiener path W(1..T).
    // We store W(1..n_steps) in out_prices temporarily, avoiding a second allocation
    // unless we want to keep it completely zero-extra-alloc!
    _ = gpa;
    var w: f64 = 0.0;
    for (0..n_steps) |idx| {
        w += rand.floatNorm(f64);
        out_prices[idx] = w;
    }
    const w_t = w + rand.floatNorm(f64); // W(T)

    // SIMD-friendly loop transforming W(k) -> exp(log_a + (k/T)*(log_b - log_a) + sigma * (W(k) - (k/T)*W(T)))
    const inv_t = 1.0 / t_total;
    for (0..n_steps) |idx| {
        const frac = @as(f64, @floatFromInt(idx + 1)) * inv_t;
        const bridge = out_prices[idx] - frac * w_t;
        const log_p = log_a + frac * log_diff + sigma * bridge;
        out_prices[idx] = @exp(log_p);
    }
}

/// Repair missing time gaps in `input` using a correlated Geometric Brownian Bridge.
/// Returns a newly allocated `CandleSeries` with synthetic bars flagged (`FLAG_SYNTHETIC`).
pub fn repairSeries(
    gpa: Allocator,
    input: *const CandleSeries,
    opts: RepairOptions,
    stats_out: ?*RepairStats,
) !CandleSeries {
    var result: CandleSeries = .empty;
    errdefer result.deinit(gpa);

    const n = input.len();
    if (n == 0) {
        if (stats_out) |s| s.* = .{};
        return result;
    }

    // Ensure chronological order on a working copy only if unsorted.
    var sorted_copy: CandleSeries = .empty;
    defer sorted_copy.deinit(gpa);
    const src: *const CandleSeries = if (input.isSorted()) input else blk: {
        try sorted_copy.ensureTotalCapacity(gpa, n);
        for (0..n) |i| try sorted_copy.append(gpa, input.get(i));
        try sorted_copy.sortByTime(gpa);
        break :blk &sorted_copy;
    };

    const interval_ms = opts.interval_ms;
    const gap_threshold = @divTrunc(interval_ms * 3, 2);

    // Pre-scan to size result accurately in one allocation.
    var total_missing: usize = 0;
    for (1..n) |i| {
        const delta = src.open_time.items[i] - src.open_time.items[i - 1];
        if (delta > gap_threshold) {
            const missing = @divTrunc(delta, interval_ms) - 1;
            if (missing > 0) total_missing += @intCast(missing);
        }
    }
    try result.ensureTotalCapacity(gpa, n + total_missing);

    var prng = std.Random.Xoshiro256.init(opts.seed);
    const rand = prng.random();

    var stats: RepairStats = .{};
    var scratch: std.ArrayList(f64) = .empty;
    defer scratch.deinit(gpa);

    try result.append(gpa, src.get(0));

    for (1..n) |i| {
        const prev = src.get(i - 1);
        const curr = src.get(i);
        const delta = curr.open_time - prev.open_time;

        if (delta > gap_threshold) {
            const n_missing_i64 = @divTrunc(delta, interval_ms) - 1;
            if (n_missing_i64 > 0) {
                const n_missing: usize = @intCast(n_missing_i64);
                try scratch.resize(gpa, n_missing);

                const sigma = localLogVolatility(src.close.items, i - 1, opts.lookback);
                try generateGeometricBridge(gpa, prev.close, curr.open, sigma, rand, scratch.items);

                var prev_close = prev.close;
                for (0..n_missing) |k| {
                    const syn_open = prev_close;
                    const syn_close = scratch.items[k];
                    const hi_base = @max(syn_open, syn_close);
                    const lo_base = @min(syn_open, syn_close);

                    var syn_high = hi_base;
                    var syn_low = lo_base;
                    if (sigma > 0.0 and opts.wick_scale > 0.0) {
                        const hi_wick = @abs(rand.floatNorm(f64)) * opts.wick_scale * sigma;
                        const lo_wick = @abs(rand.floatNorm(f64)) * opts.wick_scale * sigma;
                        syn_high = hi_base * @exp(hi_wick);
                        syn_low = lo_base * @exp(-lo_wick);
                    }

                    try result.append(gpa, .{
                        .open_time = prev.open_time + @as(i64, @intCast(k + 1)) * interval_ms,
                        .open = syn_open,
                        .high = syn_high,
                        .low = syn_low,
                        .close = syn_close,
                        .volume = 0.0,
                        .flags = candle.FLAG_SYNTHETIC,
                    });
                    prev_close = syn_close;
                }

                stats.gaps_repaired += 1;
                stats.candles_inserted += n_missing;
            }
        }

        try result.append(gpa, curr);
    }

    if (stats_out) |s| s.* = stats;
    return result;
}

// ============================================================================
// Statistical & Invariant Verification Tests
// ============================================================================

test "janitor: bit-identical determinism under fixed seed & valid OHLC invariants" {
    const gpa = std.testing.allocator;
    var input: CandleSeries = .empty;
    defer input.deinit(gpa);

    // Build 120 real candles with realistic volatility, then a 30-minute gap, then 10 more candles.
    var prng = std.Random.Xoshiro256.init(777);
    const r = prng.random();
    var price: f64 = 50_000.0;
    const sigma_true: f64 = 0.0015;

    for (0..120) |i| {
        const open = price;
        const close = open * @exp(sigma_true * r.floatNorm(f64));
        const hi = @max(open, close) * 1.0003;
        const lo = @min(open, close) * 0.9997;
        try input.append(gpa, .{
            .open_time = @as(i64, @intCast(i)) * 60_000,
            .open = open,
            .high = hi,
            .low = lo,
            .close = close,
            .volume = 12.5,
        });
        price = close;
    }

    // 30 missing candles: jump from t=119 to t=150
    const end_price = price * 1.01;
    try input.append(gpa, .{
        .open_time = 150 * 60_000,
        .open = end_price,
        .high = end_price * 1.001,
        .low = end_price * 0.999,
        .close = end_price * 1.0005,
        .volume = 25.0,
    });

    var stats1: RepairStats = .{};
    var rep1 = try repairSeries(gpa, &input, .{ .interval_ms = 60_000, .seed = 42 }, &stats1);
    defer rep1.deinit(gpa);

    var stats2: RepairStats = .{};
    var rep2 = try repairSeries(gpa, &input, .{ .interval_ms = 60_000, .seed = 42 }, &stats2);
    defer rep2.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 1), stats1.gaps_repaired);
    try std.testing.expectEqual(@as(usize, 30), stats1.candles_inserted);
    try std.testing.expectEqual(@as(usize, 151), rep1.len());
    try std.testing.expectEqual(@as(usize, 30), rep1.syntheticCount());

    // Exact bit-identical equality across runs with same seed
    for (0..rep1.len()) |i| {
        try std.testing.expectEqual(rep1.open_time.items[i], rep2.open_time.items[i]);
        try std.testing.expectEqual(@as(u64, @bitCast(rep1.open.items[i])), @as(u64, @bitCast(rep2.open.items[i])));
        try std.testing.expectEqual(@as(u64, @bitCast(rep1.high.items[i])), @as(u64, @bitCast(rep2.high.items[i])));
        try std.testing.expectEqual(@as(u64, @bitCast(rep1.low.items[i])), @as(u64, @bitCast(rep2.low.items[i])));
        try std.testing.expectEqual(@as(u64, @bitCast(rep1.close.items[i])), @as(u64, @bitCast(rep2.close.items[i])));
        try std.testing.expectEqual(rep1.flags.items[i], rep2.flags.items[i]);

        const c = rep1.get(i);
        try std.testing.expect(c.isValidOhlcv());
        if (rep1.isSynthetic(i)) {
            try std.testing.expectEqual(@as(f64, 0.0), c.volume);
            // Continuous open[t] == close[t-1]
            try std.testing.expectEqual(rep1.close.items[i - 1], c.open);
        }
    }

    // Zero gaps remain after repair
    const inspection = rep1.inspect(60_000);
    try std.testing.expectEqual(@as(usize, 0), inspection.gap_count);
    try std.testing.expectEqual(@as(usize, 0), inspection.invalid_ohlc_count);
    try std.testing.expectEqual(@as(usize, 0), inspection.non_monotonic_count);
}

test "janitor: statistical bridge variance & endpoint pinning" {
    // Monte Carlo check over 2,000 independent correlated Geometric Brownian Bridges
    // of length n=50 (T=51) with sigma=0.01, start=100.0, end=105.0:
    // 1. Mean of log_p(k) matches linear log-drift log(a) + (k/T)*(log(b)-log(a)).
    // 2. Empirical variance of step log-returns matches sigma^2 * (1 - 1/T) within tolerance.
    // 3. Midpoint variance Var(log_p(T/2)) matches sigma^2 * (k*(T-k)/T) within tolerance.
    const gpa = std.testing.allocator;
    const n_steps: usize = 50;
    const t_total: f64 = @floatFromInt(n_steps + 1);
    const start_p: f64 = 100.0;
    const end_p: f64 = 105.0;
    const sigma: f64 = 0.01;
    const trials: usize = 2000;

    var prng = std.Random.Xoshiro256.init(2026);
    const rand = prng.random();

    var path: [n_steps]f64 = undefined;
    var step_ret_sq_sum: f64 = 0.0;
    var step_ret_count: usize = 0;

    const mid_idx: usize = n_steps / 2; // k = 26
    const mid_k: f64 = @floatFromInt(mid_idx + 1);
    const expected_mid_log = @log(start_p) + (mid_k / t_total) * (@log(end_p) - @log(start_p));
    var mid_log_sum: f64 = 0.0;
    var mid_var_sum: f64 = 0.0;

    const drift_per_step = (@log(end_p) - @log(start_p)) / t_total;

    for (0..trials) |_| {
        try generateGeometricBridge(gpa, start_p, end_p, sigma, rand, &path);

        // Endpoint continuity check: step from start_p -> path[0], ..., path[n-1] -> end_p
        var prev_log = @log(start_p);
        for (path) |p| {
            const lp = @log(p);
            const r = (lp - prev_log) - drift_per_step;
            step_ret_sq_sum += r * r;
            step_ret_count += 1;
            prev_log = lp;
        }
        // Final step to exact endpoint end_p
        const final_r = (@log(end_p) - prev_log) - drift_per_step;
        step_ret_sq_sum += final_r * final_r;
        step_ret_count += 1;

        const mid_lp = @log(path[mid_idx]);
        mid_log_sum += mid_lp;
        const diff = mid_lp - expected_mid_log;
        mid_var_sum += diff * diff;
    }

    const emp_step_var = step_ret_sq_sum / @as(f64, @floatFromInt(step_ret_count));
    const theo_step_var = sigma * sigma * (1.0 - 1.0 / t_total);
    try std.testing.expectApproxEqRel(theo_step_var, emp_step_var, 0.05);

    const emp_mid_mean = mid_log_sum / @as(f64, @floatFromInt(trials));
    try std.testing.expectApproxEqAbs(expected_mid_log, emp_mid_mean, 0.005);

    const emp_mid_var = mid_var_sum / @as(f64, @floatFromInt(trials));
    const theo_mid_var = sigma * sigma * (mid_k * (t_total - mid_k) / t_total);
    try std.testing.expectApproxEqRel(theo_mid_var, emp_mid_var, 0.08);
}
