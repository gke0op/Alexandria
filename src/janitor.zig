const std = @import("std");
const Allocator = std.mem.Allocator;
const candle = @import("candle.zig");
const CandleSeries = candle.CandleSeries;

/// Zero-leakage gap handling policy.
///
/// - `mask` (default): Zero fabrication, zero look-ahead. Tags the first real bar after any
///   discontinuity with `FLAG_GAP_BOUNDARY` (and optionally emits fixed-stride `NaN` sentinel
///   rows with `FLAG_MISSING` when `emit_nan_grid = true`).
/// - `carry`: Strictly causal flat carry-forward (`O=H=L=C=prev_close`, `volume=0`,
///   `FLAG_CARRY_FORWARD`) ONLY for short illiquid lulls `<= max_gap_bars`. Longer gaps
///   (session closes, weekends, outages) are left untouched and tagged `FLAG_GAP_BOUNDARY`.
pub const GapMode = enum {
    mask,
    carry,
};

pub const RepairOptions = struct {
    mode: GapMode = .mask,
    interval_ms: i64 = 60_000,
    max_gap_bars: usize = 5,
    emit_nan_grid: bool = false,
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

const SortedView = struct {
    owned_copy: CandleSeries = .empty,
    ptr: *const CandleSeries,

    fn init(gpa: Allocator, input: *const CandleSeries) !SortedView {
        if (input.isSorted()) return .{ .ptr = input };
        var copy: CandleSeries = .empty;
        errdefer copy.deinit(gpa);
        try copy.ensureTotalCapacity(gpa, input.len());
        for (0..input.len()) |i| try copy.append(gpa, input.get(i));
        try copy.sortByTime(gpa);
        return .{ .owned_copy = copy, .ptr = undefined };
    }

    fn series(self: *const SortedView) *const CandleSeries {
        return if (self.owned_copy.len() > 0) &self.owned_copy else self.ptr;
    }

    fn deinit(self: *SortedView, gpa: Allocator) void {
        self.owned_copy.deinit(gpa);
    }
};

/// Apply the configured zero-leakage gap policy (`mask` or causal `carry`) to `input`.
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

    var sv = try SortedView.init(gpa, input);
    defer sv.deinit(gpa);
    const src = sv.series();

    const interval_ms = opts.interval_ms;
    const gap_threshold = @divTrunc(interval_ms * 3, 2);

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
                }
            }
        }
    }
    try result.ensureTotalCapacity(gpa, n + total_insert);

    const nan = std.math.nan(f64);
    var stats: RepairStats = .{};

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
                            const last_ts = prev.open_time + @as(i64, @intCast(n_missing)) * interval_ms;
                            if (curr.open_time - last_ts <= gap_threshold) {
                                curr.flags &= ~candle.FLAG_GAP_BOUNDARY;
                            } else {
                                curr.flags |= candle.FLAG_GAP_BOUNDARY;
                                stats.gaps_marked_boundary += 1;
                            }
                            stats.gaps_repaired += 1;
                            stats.candles_inserted += n_missing;
                        } else {
                            curr.flags |= candle.FLAG_GAP_BOUNDARY;
                            stats.gaps_marked_boundary += 1;
                        }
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

    var p_sv = try SortedView.init(gpa, primary);
    defer p_sv.deinit(gpa);
    const p_src = p_sv.series();

    var f_sv = try SortedView.init(gpa, fallback);
    defer f_sv.deinit(gpa);
    const f_src = f_sv.series();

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
                } else {
                    fb_bar.flags &= ~candle.FLAG_GAP_BOUNDARY;
                }
                try result.append(gpa, fb_bar);
                last_emitted_ts = fb_bar.open_time;
                stats.bars_spliced += 1;
            }

            if (curr.open_time - last_emitted_ts > gap_threshold) {
                curr.flags |= candle.FLAG_GAP_BOUNDARY;
                stats.residual_boundaries += 1;
            } else {
                curr.flags &= ~candle.FLAG_GAP_BOUNDARY;
            }
        }

        try result.append(gpa, curr);
    }

    if (stats_out) |s| s.* = stats;
    return result;
}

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
    try std.testing.expect(!out.isGapBoundary(3));
    try std.testing.expect(out.isGapBoundary(4));
}

test "janitor: carry and splice clear stale FLAG_GAP_BOUNDARY on healed gaps" {
    const gpa = std.testing.allocator;
    var raw: CandleSeries = .empty;
    defer raw.deinit(gpa);

    try raw.append(gpa, .{ .open_time = 0, .open = 100, .high = 101, .low = 99, .close = 100, .volume = 10 });
    try raw.append(gpa, .{ .open_time = 180_000, .open = 102, .high = 103, .low = 101, .close = 102, .volume = 10 });
    try raw.append(gpa, .{ .open_time = 840_000, .open = 110, .high = 111, .low = 109, .close = 110, .volume = 10 });

    var pre_masked = try repairSeries(gpa, &raw, .{ .mode = .mask, .interval_ms = 60_000 }, null);
    defer pre_masked.deinit(gpa);
    try std.testing.expect(pre_masked.isGapBoundary(1));
    try std.testing.expect(pre_masked.isGapBoundary(2));

    var carried = try repairSeries(gpa, &pre_masked, .{ .mode = .carry, .interval_ms = 60_000, .max_gap_bars = 5 }, null);
    defer carried.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 5), carried.len());
    try std.testing.expect(!carried.isGapBoundary(3));
    try std.testing.expect(carried.isGapBoundary(4));

    var fb: CandleSeries = .empty;
    defer fb.deinit(gpa);
    try fb.append(gpa, .{ .open_time = 60_000, .open = 100.5, .high = 101, .low = 100, .close = 100.5, .volume = 5, .flags = candle.FLAG_GAP_BOUNDARY });
    try fb.append(gpa, .{ .open_time = 120_000, .open = 101.5, .high = 102, .low = 101, .close = 101.5, .volume = 6 });

    var st: SpliceStats = .{};
    var spliced = try spliceSeries(gpa, &pre_masked, &fb, 60_000, &st);
    defer spliced.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 5), spliced.len());
    try std.testing.expectEqual(@as(usize, 1), st.residual_boundaries);
    try std.testing.expect(!spliced.isGapBoundary(1));
    try std.testing.expect(!spliced.isGapBoundary(3));
    try std.testing.expect(spliced.isGapBoundary(4));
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
