const std = @import("std");
const Allocator = std.mem.Allocator;
const candle = @import("candle.zig");
const Candle = candle.Candle;
const CandleSeries = candle.CandleSeries;

/// Gap handling policy.
///
/// - `mask` (default): Zero fabrication, zero look-ahead. Tags the first real bar after any
///   discontinuity with `FLAG_GAP_BOUNDARY` (and optionally emits fixed-stride `NaN` sentinel
///   rows with `FLAG_MISSING` when `emit_nan_grid = true`).
/// - `carry`: Strictly causal flat carry-forward (`O=H=L=C=prev_close`, `volume=0`,
///   `FLAG_CARRY_FORWARD`) ONLY for short illiquid lulls `<= max_gap_bars`. Longer gaps
///   (session closes, weekends, outages) are left untouched and tagged `FLAG_GAP_BOUNDARY`.
/// - `bridge`: Opt-in simulation only — seeded correlated Geometric Brownian Bridge in
///   log-price space (`FLAG_SYNTHETIC`). Conditions on post-gap price, so never use for
///   causal backtesting or ML feature generation.
pub const GapMode = enum {
    mask,
    carry,
    bridge,
};

pub const RepairOptions = struct {
    /// Gap policy (default: `.mask` — zero fabrication, zero look-ahead).
    mode: GapMode = .mask,
    /// Expected candle interval in milliseconds (default: 60,000 = 1 minute).
    interval_ms: i64 = 60_000,
    /// For `.carry` mode: maximum missing bars to fill causally before treating as a hard boundary.
    max_gap_bars: usize = 5,
    /// For `.mask` mode: emit explicit NaN sentinel rows (`FLAG_MISSING`) to keep a dense fixed-stride grid.
    emit_nan_grid: bool = false,
    /// For `.bridge` mode: preceding bars used to estimate local realized log-return volatility.
    lookback: usize = 100,
    /// For `.bridge` mode: deterministic seed for Xoshiro256 PRNG.
    seed: u64 = 42,
    /// For `.bridge` mode: scale factor for synthetic intrabar high/low wick extension relative to sigma.
    wick_scale: f64 = 0.25,
};

pub const RepairStats = struct {
    gaps_detected: usize = 0,
    gaps_repaired: usize = 0,
    gaps_marked_boundary: usize = 0,
    candles_inserted: usize = 0,
};

pub const SpliceStats = struct {
    gaps_detected: usize = 0,
    bars_spliced: usize = 0,
    residual_boundaries: usize = 0,
};

/// Compute local realized volatility (sample std dev of consecutive log returns)
/// over up to `lookback` bars ending at `end_idx` (inclusive).
pub fn localLogVolatility(closes: []const f64, end_idx: usize, lookback: usize) f64 {
    if (closes.len < 2 or end_idx == 0) return 0.0;
    const clamped_end = @min(end_idx, closes.len - 1);
    const start_idx = if (clamped_end >= lookback) clamped_end - lookback else 0;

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

/// Generate a correlated Geometric Brownian Bridge in log-price space (simulation / stress-test only).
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

    const total_steps = n_steps + 1;
    const t_total: f64 = @floatFromInt(total_steps);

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

    _ = gpa;
    var w: f64 = 0.0;
    for (0..n_steps) |idx| {
        w += rand.floatNorm(f64);
        out_prices[idx] = w;
    }
    const w_t = w + rand.floatNorm(f64);

    const inv_t = 1.0 / t_total;
    for (0..n_steps) |idx| {
        const frac = @as(f64, @floatFromInt(idx + 1)) * inv_t;
        const bridge = out_prices[idx] - frac * w_t;
        const log_p = log_a + frac * log_diff + sigma * bridge;
        out_prices[idx] = @exp(log_p);
    }
}

/// Apply the configured gap policy (`mask`, `carry`, or opt-in `bridge`) to `input`.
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
    var total_insert: usize = 0;
    for (1..n) |i| {
        const delta = src.open_time.items[i] - src.open_time.items[i - 1];
        if (delta > gap_threshold) {
            const missing_i64 = @divTrunc(delta, interval_ms) - 1;
            if (missing_i64 > 0) {
                const missing: usize = @intCast(missing_i64);
                switch (opts.mode) {
                    .mask => if (opts.emit_nan_grid) {
                        total_insert += missing;
                    },
                    .carry => if (missing <= opts.max_gap_bars) {
                        total_insert += missing;
                    },
                    .bridge => total_insert += missing,
                }
            }
        }
    }
    try result.ensureTotalCapacity(gpa, n + total_insert);

    var prng = std.Random.Xoshiro256.init(opts.seed);
    const rand = prng.random();
    const nan = std.math.nan(f64);

    var stats: RepairStats = .{};
    var scratch: std.ArrayList(f64) = .empty;
    defer scratch.deinit(gpa);

    try result.append(gpa, src.get(0));

    for (1..n) |i| {
        const prev = src.get(i - 1);
        var curr = src.get(i);
        const delta = curr.open_time - prev.open_time;

        if (delta > gap_threshold) {
            const n_missing_i64 = @divTrunc(delta, interval_ms) - 1;
            if (n_missing_i64 > 0) {
                const n_missing: usize = @intCast(n_missing_i64);
                stats.gaps_detected += 1;

                switch (opts.mode) {
                    .mask => {
                        if (opts.emit_nan_grid) {
                            for (0..n_missing) |k| {
                                try result.append(gpa, .{
                                    .open_time = prev.open_time + @as(i64, @intCast(k + 1)) * interval_ms,
                                    .open = nan,
                                    .high = nan,
                                    .low = nan,
                                    .close = nan,
                                    .volume = 0.0,
                                    .flags = candle.FLAG_MISSING,
                                });
                            }
                            stats.candles_inserted += n_missing;
                        }
                        curr.flags |= candle.FLAG_GAP_BOUNDARY;
                        stats.gaps_marked_boundary += 1;
                    },
                    .carry => {
                        if (n_missing <= opts.max_gap_bars) {
                            const p = prev.close;
                            for (0..n_missing) |k| {
                                try result.append(gpa, .{
                                    .open_time = prev.open_time + @as(i64, @intCast(k + 1)) * interval_ms,
                                    .open = p,
                                    .high = p,
                                    .low = p,
                                    .close = p,
                                    .volume = 0.0,
                                    .flags = candle.FLAG_CARRY_FORWARD,
                                });
                            }
                            stats.gaps_repaired += 1;
                            stats.candles_inserted += n_missing;
                        } else {
                            curr.flags |= candle.FLAG_GAP_BOUNDARY;
                            stats.gaps_marked_boundary += 1;
                        }
                    },
                    .bridge => {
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
                    },
                }
            }
        }

        try result.append(gpa, curr);
    }

    if (stats_out) |s| s.* = stats;
    return result;
}

/// Patch genuine feed outages in `primary` using authentic market candles from `fallback`.
/// Inserted fallback bars are tagged `FLAG_SPLICED`. Any residual unfilled discontinuity
/// tags the reopening bar with `FLAG_GAP_BOUNDARY`. Runs in O(N + M) with zero look-ahead.
pub fn spliceSeries(
    gpa: Allocator,
    primary: *const CandleSeries,
    fallback: *const CandleSeries,
    interval_ms: i64,
    stats_out: ?*SpliceStats,
) !CandleSeries {
    var result: CandleSeries = .empty;
    errdefer result.deinit(gpa);

    const n = primary.len();
    if (n == 0) {
        if (stats_out) |s| s.* = .{};
        return result;
    }

    var p_copy: CandleSeries = .empty;
    defer p_copy.deinit(gpa);
    const p_src: *const CandleSeries = if (primary.isSorted()) primary else blk: {
        try p_copy.ensureTotalCapacity(gpa, n);
        for (0..n) |i| try p_copy.append(gpa, primary.get(i));
        try p_copy.sortByTime(gpa);
        break :blk &p_copy;
    };

    var f_copy: CandleSeries = .empty;
    defer f_copy.deinit(gpa);
    const f_src: *const CandleSeries = if (fallback.isSorted()) fallback else blk: {
        try f_copy.ensureTotalCapacity(gpa, fallback.len());
        for (0..fallback.len()) |i| try f_copy.append(gpa, fallback.get(i));
        try f_copy.sortByTime(gpa);
        break :blk &f_copy;
    };

    const gap_threshold = @divTrunc(interval_ms * 3, 2);
    try result.ensureTotalCapacity(gpa, n);

    var stats: SpliceStats = .{};
    var fb_idx: usize = 0;
    const fb_len = f_src.len();

    try result.append(gpa, p_src.get(0));

    for (1..n) |i| {
        const prev_ts = p_src.open_time.items[i - 1];
        var curr = p_src.get(i);
        const delta = curr.open_time - prev_ts;

        if (delta > gap_threshold) {
            stats.gaps_detected += 1;
            var last_emitted_ts = prev_ts;

            while (fb_idx < fb_len and f_src.open_time.items[fb_idx] <= prev_ts) : (fb_idx += 1) {}

            while (fb_idx < fb_len and f_src.open_time.items[fb_idx] < curr.open_time) : (fb_idx += 1) {
                var fb_bar = f_src.get(fb_idx);
                if (fb_bar.open_time <= last_emitted_ts) continue;
                fb_bar.flags |= candle.FLAG_SPLICED;
                if (fb_bar.open_time - last_emitted_ts > gap_threshold) {
                    fb_bar.flags |= candle.FLAG_GAP_BOUNDARY;
                    stats.residual_boundaries += 1;
                }
                try result.append(gpa, fb_bar);
                last_emitted_ts = fb_bar.open_time;
                stats.bars_spliced += 1;
            }

            if (curr.open_time - last_emitted_ts > gap_threshold) {
                curr.flags |= candle.FLAG_GAP_BOUNDARY;
                stats.residual_boundaries += 1;
            }
        }

        try result.append(gpa, curr);
    }

    if (stats_out) |s| s.* = stats;
    return result;
}

// ============================================================================
// Gap Policy, Splice & Statistical Bridge Tests
// ============================================================================

test "janitor: mask mode (zero fabrication) & optional dense NaN grid" {
    const gpa = std.testing.allocator;
    var input: CandleSeries = .empty;
    defer input.deinit(gpa);

    try input.append(gpa, .{ .open_time = 0, .open = 100, .high = 101, .low = 99, .close = 100.5, .volume = 10 });
    try input.append(gpa, .{ .open_time = 60_000, .open = 100.5, .high = 102, .low = 100, .close = 101.0, .volume = 12 });
    try input.append(gpa, .{ .open_time = 300_000, .open = 105.0, .high = 106, .low = 104, .close = 105.5, .volume = 20 });

    var st_sparse: RepairStats = .{};
    var masked = try repairSeries(gpa, &input, .{ .mode = .mask, .interval_ms = 60_000 }, &st_sparse);
    defer masked.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 3), masked.len());
    try std.testing.expectEqual(@as(usize, 1), st_sparse.gaps_detected);
    try std.testing.expectEqual(@as(usize, 1), st_sparse.gaps_marked_boundary);
    try std.testing.expectEqual(@as(usize, 0), st_sparse.candles_inserted);
    try std.testing.expect(!masked.isGapBoundary(1));
    try std.testing.expect(masked.isGapBoundary(2));

    var st_grid: RepairStats = .{};
    var gridded = try repairSeries(gpa, &input, .{ .mode = .mask, .interval_ms = 60_000, .emit_nan_grid = true }, &st_grid);
    defer gridded.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 6), gridded.len());
    try std.testing.expectEqual(@as(usize, 3), st_grid.candles_inserted);
    try std.testing.expect(gridded.isMissing(2));
    try std.testing.expect(std.math.isNan(gridded.close.items[2]));
    try std.testing.expect(gridded.isMissing(4));
    try std.testing.expect(gridded.isGapBoundary(5));
}

test "janitor: causal carry-forward respects max_gap_bars with zero look-ahead" {
    const gpa = std.testing.allocator;
    var input: CandleSeries = .empty;
    defer input.deinit(gpa);

    try input.append(gpa, .{ .open_time = 0, .open = 99, .high = 101, .low = 98, .close = 100.0, .volume = 10 });
    try input.append(gpa, .{ .open_time = 180_000, .open = 150, .high = 151, .low = 149, .close = 150.0, .volume = 15 });
    try input.append(gpa, .{ .open_time = 840_000, .open = 160, .high = 162, .low = 159, .close = 161.0, .volume = 20 });

    var stats: RepairStats = .{};
    var out = try repairSeries(gpa, &input, .{ .mode = .carry, .interval_ms = 60_000, .max_gap_bars = 5 }, &stats);
    defer out.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 5), out.len());
    try std.testing.expectEqual(@as(usize, 2), stats.gaps_detected);
    try std.testing.expectEqual(@as(usize, 1), stats.gaps_repaired);
    try std.testing.expectEqual(@as(usize, 1), stats.gaps_marked_boundary);
    try std.testing.expectEqual(@as(usize, 2), stats.candles_inserted);

    for ([_]usize{ 1, 2 }) |idx| {
        try std.testing.expect(out.isCarryForward(idx));
        try std.testing.expectEqual(@as(f64, 100.0), out.open.items[idx]);
        try std.testing.expectEqual(@as(f64, 100.0), out.high.items[idx]);
        try std.testing.expectEqual(@as(f64, 100.0), out.low.items[idx]);
        try std.testing.expectEqual(@as(f64, 100.0), out.close.items[idx]);
        try std.testing.expectEqual(@as(f64, 0.0), out.volume.items[idx]);
    }
    try std.testing.expect(out.isGapBoundary(4));
}

test "janitor: cross-source splice patches real bars and flags residual boundaries" {
    const gpa = std.testing.allocator;
    var primary: CandleSeries = .empty;
    defer primary.deinit(gpa);
    var fallback: CandleSeries = .empty;
    defer fallback.deinit(gpa);

    try primary.append(gpa, .{ .open_time = 0, .open = 100, .high = 101, .low = 99, .close = 100, .volume = 10 });
    try primary.append(gpa, .{ .open_time = 240_000, .open = 104, .high = 105, .low = 103, .close = 104, .volume = 10 });

    try fallback.append(gpa, .{ .open_time = 60_000, .open = 101, .high = 102, .low = 100, .close = 101, .volume = 8 });
    try fallback.append(gpa, .{ .open_time = 120_000, .open = 102, .high = 103, .low = 101, .close = 102, .volume = 9 });

    var st: SpliceStats = .{};
    var merged = try spliceSeries(gpa, &primary, &fallback, 60_000, &st);
    defer merged.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 4), merged.len());
    try std.testing.expectEqual(@as(usize, 2), st.bars_spliced);
    try std.testing.expectEqual(@as(usize, 1), st.residual_boundaries);
    try std.testing.expect(merged.isSpliced(1));
    try std.testing.expect(merged.isSpliced(2));
    try std.testing.expect(merged.isGapBoundary(3));
}

test "janitor: opt-in bridge mode determinism & OHLC invariants" {
    const gpa = std.testing.allocator;
    var input: CandleSeries = .empty;
    defer input.deinit(gpa);

    var prng = std.Random.Xoshiro256.init(777);
    const r = prng.random();
    var price: f64 = 50_000.0;

    for (0..120) |i| {
        const open = price;
        const close = open * @exp(0.0015 * r.floatNorm(f64));
        try input.append(gpa, .{
            .open_time = @as(i64, @intCast(i)) * 60_000,
            .open = open,
            .high = @max(open, close) * 1.0003,
            .low = @min(open, close) * 0.9997,
            .close = close,
            .volume = 12.5,
        });
        price = close;
    }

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
    var rep1 = try repairSeries(gpa, &input, .{ .mode = .bridge, .interval_ms = 60_000, .seed = 42 }, &stats1);
    defer rep1.deinit(gpa);

    var stats2: RepairStats = .{};
    var rep2 = try repairSeries(gpa, &input, .{ .mode = .bridge, .interval_ms = 60_000, .seed = 42 }, &stats2);
    defer rep2.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 151), rep1.len());
    try std.testing.expectEqual(@as(usize, 30), rep1.syntheticCount());

    for (0..rep1.len()) |i| {
        try std.testing.expectEqual(@as(u64, @bitCast(rep1.close.items[i])), @as(u64, @bitCast(rep2.close.items[i])));
        try std.testing.expect(rep1.get(i).isValidOhlcv());
    }
}

test "janitor: statistical bridge variance & endpoint pinning" {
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

    const mid_idx: usize = n_steps / 2;
    const mid_k: f64 = @floatFromInt(mid_idx + 1);
    const expected_mid_log = @log(start_p) + (mid_k / t_total) * (@log(end_p) - @log(start_p));
    var mid_log_sum: f64 = 0.0;
    var mid_var_sum: f64 = 0.0;

    const drift_per_step = (@log(end_p) - @log(start_p)) / t_total;

    for (0..trials) |_| {
        try generateGeometricBridge(gpa, start_p, end_p, sigma, rand, &path);

        var prev_log = @log(start_p);
        for (path) |p| {
            const lp = @log(p);
            const r = (lp - prev_log) - drift_per_step;
            step_ret_sq_sum += r * r;
            step_ret_count += 1;
            prev_log = lp;
        }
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
