const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const alex = @import("alexandria");

const candle = alex.candle;
const store = alex.store;
const janitor = alex.janitor;
const indicators = alex.indicators;
const discovery = alex.discovery;
const binance = alex.harvester_binance;
const dukascopy = alex.harvester_dukascopy;
const tradfi = alex.harvester_tradfi;

const USAGE =
    \\alexandria — Pure Zig 0.17 financial OHLCV engine
    \\
    \\Usage:
    \\  alexandria discover <QUERY> [--limit 20]
    \\  alexandria fetch auto <SYMBOL> --from YYYY-MM-DD --to YYYY-MM-DD [--interval 1m] [--out ./data] [--uncompressed]
    \\  alexandria fetch binance <SYMBOL> --month YYYY-MM [--interval 1m] [--out ./data] [--uncompressed]
    \\  alexandria fetch dukascopy <SYMBOL> --from YYYY-MM-DD --to YYYY-MM-DD [--interval 1m] [--point-value F] [--out ./data] [--uncompressed]
    \\  alexandria fetch tradfi <SYMBOL> --year YYYY [--month MM] [--out ./data] [--uncompressed]
    \\  alexandria repair <INPUT.alx> [--mode mask|carry|bridge] [--interval 60000] [--max-gap-bars 5] [--nan-grid] [--seed 42] --out <OUT.alx> [--uncompressed]
    \\  alexandria splice <PRIMARY.alx> --fallback <SECONDARY.alx> [--interval 60000] --out <OUT.alx> [--uncompressed]
    \\  alexandria indicators <INPUT.alx> --add <SPEC> [--on-gap reset|ignore] --out <OUT.csv|OUT.alx>
    \\  alexandria inspect <INPUT.alx>
    \\  alexandria export <INPUT.alx> --format csv|jsonl [--out <FILE>]
    \\  alexandria bench [--rows 1000000]
    \\
    \\Gap policies (`repair --mode`):
    \\  mask   (default) Zero fabrication; tags post-gap bars with FLAG_GAP_BOUNDARY (optional --nan-grid)
    \\  carry  Causal flat carry-forward for short lulls <= --max-gap-bars; longer gaps marked FLAG_GAP_BOUNDARY
    \\  bridge Opt-in simulation only: seeded Geometric Brownian Bridge (contains look-ahead; not for causal backtests)
    \\
    \\Indicator spec examples:
    \\  --add rsi:14,ema:20,sma:50,macd:12:26:9,bbands:20:2
    \\
;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var stdout_buf: [16 * 1024]u8 = undefined;
    var stdout_w = Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout_w.interface;
    defer out.flush() catch {};

    if (args.len < 2 or std.mem.eql(u8, args[1], "-h") or std.mem.eql(u8, args[1], "--help")) {
        try out.writeAll(USAGE);
        return;
    }

    const cmd = args[1];
    const sub_args = args[2..];

    if (std.mem.eql(u8, cmd, "discover")) {
        try cmdDiscover(io, gpa, out, sub_args);
    } else if (std.mem.eql(u8, cmd, "fetch")) {
        try cmdFetch(io, gpa, out, sub_args);
    } else if (std.mem.eql(u8, cmd, "repair")) {
        try cmdRepair(io, gpa, out, sub_args);
    } else if (std.mem.eql(u8, cmd, "splice")) {
        try cmdSplice(io, gpa, out, sub_args);
    } else if (std.mem.eql(u8, cmd, "indicators")) {
        try cmdIndicators(io, gpa, out, sub_args);
    } else if (std.mem.eql(u8, cmd, "inspect")) {
        try cmdInspect(io, gpa, out, sub_args);
    } else if (std.mem.eql(u8, cmd, "export")) {
        try cmdExport(io, gpa, out, sub_args);
    } else if (std.mem.eql(u8, cmd, "bench")) {
        try cmdBench(io, gpa, out, sub_args);
    } else {
        try out.print("Unknown command: {s}\n\n{s}", .{ cmd, USAGE });
        std.process.exit(1);
    }
}

fn cmdDiscover(io: Io, gpa: Allocator, out: *Io.Writer, args: []const [:0]const u8) !void {
    if (args.len < 1) {
        try out.writeAll("Usage: alexandria discover <QUERY> [--limit 20]\n");
        std.process.exit(1);
    }
    const query = args[0];
    var limit: usize = 20;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--limit") and i + 1 < args.len) {
            i += 1;
            limit = try std.fmt.parseInt(usize, args[i], 10);
        }
    }

    try out.print("Discovering live catalogs for \"{s}\"...\n", .{query});

    // 1. Binance Vision S3 live prefix discovery
    if (discovery.discoverBinanceSymbols(io, gpa, query)) |syms_val| {
        var syms = syms_val;
        defer {
            for (syms.items) |s| gpa.free(s);
            syms.deinit(gpa);
        }
        const shown = @min(syms.items.len, limit);
        try out.print("\n[Binance Vision S3] {d} match(es) (showing {d}):\n", .{ syms.items.len, shown });
        for (syms.items[0..shown]) |s| {
            try out.print("  binance    {s}\n", .{s});
        }
    } else |_| {
        try out.writeAll("\n[Binance Vision S3] unavailable\n");
    }

    // 2. Dukascopy live 1,400+ instrument catalog
    if (discovery.fetchDukascopyCatalog(io, gpa)) |cat_val| {
        var cat = cat_val;
        defer cat.deinit(gpa);
        var norm_q: [64]u8 = undefined;
        const nq = discovery.normalizeAlphaNum(query, &norm_q);
        var count: usize = 0;
        try out.print("\n[Dukascopy Live Catalog] ({d} total instruments):\n", .{cat.items.items.len});
        for (cat.items.items) |inst| {
            if (discovery.containsIgnoreCase(inst.code, nq) or
                discovery.containsIgnoreCase(inst.title, query) or
                discovery.containsIgnoreCase(inst.description, query))
            {
                if (count < limit) {
                    try out.print("  dukascopy  {s:<16} scale={d:<10} {s} ({s})\n", .{
                        inst.code,
                        inst.point_value,
                        inst.title,
                        inst.description,
                    });
                }
                count += 1;
            }
        }
        if (count == 0) try out.writeAll("  (no matches)\n");
    } else |_| {
        try out.writeAll("\n[Dukascopy Live Catalog] unavailable\n");
    }
}

fn cmdFetch(io: Io, gpa: Allocator, out: *Io.Writer, args: []const [:0]const u8) !void {
    if (args.len < 2) {
        try out.writeAll("Usage: alexandria fetch <auto|binance|dukascopy|tradfi> <SYMBOL> [options]\n");
        std.process.exit(1);
    }
    const source = args[0];
    const symbol = args[1];
    const flags = args[2..];

    var out_dir: []const u8 = "./data";
    var compression: store.Compression = .deflate;

    if (std.mem.eql(u8, source, "auto")) {
        var from_str: ?[]const u8 = null;
        var to_str: ?[]const u8 = null;
        var interval_str: []const u8 = "1m";

        var i: usize = 0;
        while (i < flags.len) : (i += 1) {
            if (std.mem.eql(u8, flags[i], "--from") and i + 1 < flags.len) {
                i += 1;
                from_str = flags[i];
            } else if (std.mem.eql(u8, flags[i], "--to") and i + 1 < flags.len) {
                i += 1;
                to_str = flags[i];
            } else if (std.mem.eql(u8, flags[i], "--interval") and i + 1 < flags.len) {
                i += 1;
                interval_str = flags[i];
            } else if (std.mem.eql(u8, flags[i], "--out") and i + 1 < flags.len) {
                i += 1;
                out_dir = flags[i];
            } else if (std.mem.eql(u8, flags[i], "--uncompressed")) {
                compression = .none;
            }
        }

        const fs = from_str orelse {
            try out.writeAll("Missing required --from YYYY-MM-DD\n");
            std.process.exit(1);
        };
        const ts = to_str orelse fs;
        const from_d = try candle.parseYyyyMmDd(fs);
        const to_d = try candle.parseYyyyMmDd(ts);
        const interval_ms = try candle.parseIntervalMs(interval_str);
        const start_ms = candle.dateToEpochMs(from_d.year, from_d.month, from_d.day, 0, 0, 0, 0);
        const end_ms = candle.dateToEpochMs(to_d.year, to_d.month, to_d.day, 23, 59, 59, 999);

        const t0 = Io.Clock.now(.awake, io);

        // 1. Live probe Binance Vision S3 first (zero hardcoded symbol list)
        if (discovery.probeBinanceMonthly(io, gpa, symbol, from_d.year, from_d.month, interval_str)) {
            var raw_series = try binance.fetchMonthlyKlines(io, gpa, symbol, from_d.year, from_d.month, interval_str);
            defer raw_series.deinit(gpa);

            var filtered: candle.CandleSeries = .empty;
            defer filtered.deinit(gpa);
            for (0..raw_series.len()) |idx| {
                const c = raw_series.get(idx);
                if (c.open_time >= start_ms and c.open_time <= end_ms) {
                    try filtered.append(gpa, c);
                }
            }

            var masked = try janitor.repairSeries(gpa, &filtered, .{ .mode = .mask, .interval_ms = interval_ms }, null);
            defer masked.deinit(gpa);

            const t1 = Io.Clock.now(.awake, io);
            const elapsed_ms = @as(f64, @floatFromInt(t0.durationTo(t1).nanoseconds)) / 1e6;

            const out_path = if (std.mem.endsWith(u8, out_dir, ".alx")) blk: {
                try store.writeAlx(io, gpa, out_dir, symbol, interval_ms, &masked, &.{}, compression);
                break :blk try gpa.dupe(u8, out_dir);
            } else try store.writeHivePartition(io, gpa, out_dir, symbol, from_d.year, from_d.month, interval_ms, &masked, compression);
            defer gpa.free(out_path);

            try out.print(
                "[auto -> binance] {s} {s}..{s} ({s}): {d} candles in {d:.1} ms -> {s}\n",
                .{ symbol, fs, ts, interval_str, masked.len(), elapsed_ms, out_path },
            );
            return;
        }

        // 2. Live resolve against Dukascopy's 1,400+ instrument catalog
        var resolved_code: []u8 = &.{};
        defer if (resolved_code.len > 0) gpa.free(resolved_code);
        var fstats: dukascopy.FetchStats = .{};
        var raw_series = try dukascopy.fetchRange(io, gpa, symbol, from_d, to_d, interval_ms, null, &resolved_code, &fstats);
        defer raw_series.deinit(gpa);

        var masked = try janitor.repairSeries(gpa, &raw_series, .{ .mode = .mask, .interval_ms = interval_ms }, null);
        defer masked.deinit(gpa);

        const t1 = Io.Clock.now(.awake, io);
        const elapsed_ms = @as(f64, @floatFromInt(t0.durationTo(t1).nanoseconds)) / 1e6;

        const out_path = if (std.mem.endsWith(u8, out_dir, ".alx")) blk: {
            try store.writeAlx(io, gpa, out_dir, resolved_code, interval_ms, &masked, &.{}, compression);
            break :blk try gpa.dupe(u8, out_dir);
        } else try store.writeHivePartition(io, gpa, out_dir, resolved_code, from_d.year, from_d.month, interval_ms, &masked, compression);
        defer gpa.free(out_path);

        try out.print(
            "[auto -> dukascopy] {s} (scale={d}) {s}..{s} ({s}): {d} ticks -> {d} candles in {d:.1} ms -> {s}\n",
            .{ resolved_code, fstats.point_value, fs, ts, interval_str, fstats.ticks_processed, masked.len(), elapsed_ms, out_path },
        );
    } else if (std.mem.eql(u8, source, "binance")) {
        var month_str: ?[]const u8 = null;
        var interval_str: []const u8 = "1m";

        var i: usize = 0;
        while (i < flags.len) : (i += 1) {
            if (std.mem.eql(u8, flags[i], "--month") and i + 1 < flags.len) {
                i += 1;
                month_str = flags[i];
            } else if (std.mem.eql(u8, flags[i], "--interval") and i + 1 < flags.len) {
                i += 1;
                interval_str = flags[i];
            } else if (std.mem.eql(u8, flags[i], "--out") and i + 1 < flags.len) {
                i += 1;
                out_dir = flags[i];
            } else if (std.mem.eql(u8, flags[i], "--uncompressed")) {
                compression = .none;
            }
        }

        const ms = month_str orelse {
            try out.writeAll("Missing required --month YYYY-MM\n");
            std.process.exit(1);
        };
        const ym = try candle.parseYyyyMm(ms);
        const interval_ms = try candle.parseIntervalMs(interval_str);

        const t0 = Io.Clock.now(.awake, io);
        var series = try binance.fetchMonthlyKlines(io, gpa, symbol, ym.year, ym.month, interval_str);
        defer series.deinit(gpa);
        const t1 = Io.Clock.now(.awake, io);
        const elapsed_ms = @as(f64, @floatFromInt(t0.durationTo(t1).nanoseconds)) / 1e6;

        const out_path = if (std.mem.endsWith(u8, out_dir, ".alx")) blk: {
            try store.writeAlx(io, gpa, out_dir, symbol, interval_ms, &series, &.{}, compression);
            break :blk try gpa.dupe(u8, out_dir);
        } else try store.writeHivePartition(io, gpa, out_dir, symbol, ym.year, ym.month, interval_ms, &series, compression);
        defer gpa.free(out_path);

        const rep = series.inspect(interval_ms);
        try out.print(
            "Fetched Binance {s} {d}-{d:0>2} ({s}): {d} candles in {d:.1} ms | gaps={d} invalid_ohlc={d} -> {s}\n",
            .{ symbol, ym.year, ym.month, interval_str, series.len(), elapsed_ms, rep.gap_count, rep.invalid_ohlc_count, out_path },
        );
    } else if (std.mem.eql(u8, source, "dukascopy")) {
        var from_str: ?[]const u8 = null;
        var to_str: ?[]const u8 = null;
        var interval_str: []const u8 = "1m";
        var pv_override: ?f64 = null;

        var i: usize = 0;
        while (i < flags.len) : (i += 1) {
            if (std.mem.eql(u8, flags[i], "--from") and i + 1 < flags.len) {
                i += 1;
                from_str = flags[i];
            } else if (std.mem.eql(u8, flags[i], "--to") and i + 1 < flags.len) {
                i += 1;
                to_str = flags[i];
            } else if (std.mem.eql(u8, flags[i], "--interval") and i + 1 < flags.len) {
                i += 1;
                interval_str = flags[i];
            } else if (std.mem.eql(u8, flags[i], "--point-value") and i + 1 < flags.len) {
                i += 1;
                pv_override = try std.fmt.parseFloat(f64, flags[i]);
            } else if (std.mem.eql(u8, flags[i], "--out") and i + 1 < flags.len) {
                i += 1;
                out_dir = flags[i];
            } else if (std.mem.eql(u8, flags[i], "--uncompressed")) {
                compression = .none;
            }
        }

        const fs = from_str orelse {
            try out.writeAll("Missing required --from YYYY-MM-DD\n");
            std.process.exit(1);
        };
        const ts = to_str orelse fs;
        const from_d = try candle.parseYyyyMmDd(fs);
        const to_d = try candle.parseYyyyMmDd(ts);
        const interval_ms = try candle.parseIntervalMs(interval_str);

        const t0 = Io.Clock.now(.awake, io);
        var resolved_code: []u8 = &.{};
        defer if (resolved_code.len > 0) gpa.free(resolved_code);
        var fstats: dukascopy.FetchStats = .{};
        var series = try dukascopy.fetchRange(io, gpa, symbol, from_d, to_d, interval_ms, pv_override, &resolved_code, &fstats);
        defer series.deinit(gpa);
        const t1 = Io.Clock.now(.awake, io);
        const elapsed_ms = @as(f64, @floatFromInt(t0.durationTo(t1).nanoseconds)) / 1e6;

        const out_path = if (std.mem.endsWith(u8, out_dir, ".alx")) blk: {
            try store.writeAlx(io, gpa, out_dir, resolved_code, interval_ms, &series, &.{}, compression);
            break :blk try gpa.dupe(u8, out_dir);
        } else try store.writeHivePartition(io, gpa, out_dir, resolved_code, from_d.year, from_d.month, interval_ms, &series, compression);
        defer gpa.free(out_path);

        const rep = series.inspect(interval_ms);
        try out.print(
            "Fetched Dukascopy {s} (scale={d}) {s}..{s} ({s}): {d} ticks -> {d} candles ({d}h ok, {d}h empty) in {d:.1} ms | invalid_ohlc={d} -> {s}\n",
            .{ resolved_code, fstats.point_value, fs, ts, interval_str, fstats.ticks_processed, series.len(), fstats.hours_fetched, fstats.hours_empty, elapsed_ms, rep.invalid_ohlc_count, out_path },
        );
    } else if (std.mem.eql(u8, source, "tradfi")) {
        var year_val: ?i32 = null;
        var month_val: ?u8 = null;

        var i: usize = 0;
        while (i < flags.len) : (i += 1) {
            if (std.mem.eql(u8, flags[i], "--year") and i + 1 < flags.len) {
                i += 1;
                year_val = try std.fmt.parseInt(i32, flags[i], 10);
            } else if (std.mem.eql(u8, flags[i], "--month") and i + 1 < flags.len) {
                i += 1;
                month_val = try std.fmt.parseInt(u8, flags[i], 10);
            } else if (std.mem.eql(u8, flags[i], "--out") and i + 1 < flags.len) {
                i += 1;
                out_dir = flags[i];
            } else if (std.mem.eql(u8, flags[i], "--uncompressed")) {
                compression = .none;
            }
        }

        const yr = year_val orelse {
            try out.writeAll("Missing required --year YYYY\n");
            std.process.exit(1);
        };

        var sym_buf: [32]u8 = undefined;
        const pair = tradfi.normalizePair(symbol, &sym_buf);

        const t0 = Io.Clock.now(.awake, io);
        var series = try tradfi.fetchTradFi(io, gpa, pair, yr, month_val);
        defer series.deinit(gpa);
        const t1 = Io.Clock.now(.awake, io);
        const elapsed_ms = @as(f64, @floatFromInt(t0.durationTo(t1).nanoseconds)) / 1e6;

        const out_path = if (std.mem.endsWith(u8, out_dir, ".alx")) blk: {
            try store.writeAlx(io, gpa, out_dir, pair, 60_000, &series, &.{}, compression);
            break :blk try gpa.dupe(u8, out_dir);
        } else try store.writeHivePartition(io, gpa, out_dir, pair, yr, month_val orelse 0, 60_000, &series, compression);
        defer gpa.free(out_path);

        try out.print(
            "Fetched TradFi {s} {d}: {d} candles in {d:.1} ms -> {s}\n",
            .{ pair, yr, series.len(), elapsed_ms, out_path },
        );
    } else {
        try out.print("Unknown fetch source: {s}\n", .{source});
        std.process.exit(1);
    }
}

fn cmdRepair(io: Io, gpa: Allocator, out: *Io.Writer, args: []const [:0]const u8) !void {
    if (args.len < 1) {
        try out.writeAll("Usage: alexandria repair <INPUT.alx> [--mode mask|carry|bridge] [--interval 60000] [--max-gap-bars 5] [--nan-grid] [--seed 42] --out <OUT.alx>\n");
        std.process.exit(1);
    }
    const input_path = args[0];
    var opts: janitor.RepairOptions = .{};
    var out_path: ?[]const u8 = null;
    var compression: store.Compression = .deflate;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--mode") and i + 1 < args.len) {
            i += 1;
            if (std.mem.eql(u8, args[i], "mask")) {
                opts.mode = .mask;
            } else if (std.mem.eql(u8, args[i], "carry")) {
                opts.mode = .carry;
            } else if (std.mem.eql(u8, args[i], "bridge")) {
                opts.mode = .bridge;
            } else {
                try out.print("Unknown --mode: {s} (expected mask|carry|bridge)\n", .{args[i]});
                std.process.exit(1);
            }
        } else if (std.mem.eql(u8, args[i], "--interval") and i + 1 < args.len) {
            i += 1;
            opts.interval_ms = try candle.parseIntervalMs(args[i]);
        } else if (std.mem.eql(u8, args[i], "--max-gap-bars") and i + 1 < args.len) {
            i += 1;
            opts.max_gap_bars = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--nan-grid")) {
            opts.emit_nan_grid = true;
        } else if (std.mem.eql(u8, args[i], "--seed") and i + 1 < args.len) {
            i += 1;
            opts.seed = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--lookback") and i + 1 < args.len) {
            i += 1;
            opts.lookback = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--out") and i + 1 < args.len) {
            i += 1;
            out_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--uncompressed")) {
            compression = .none;
        }
    }

    const dst = out_path orelse {
        try out.writeAll("Missing required --out <OUT.alx>\n");
        std.process.exit(1);
    };

    var ds = try store.readAlx(io, gpa, input_path);
    defer ds.deinit(gpa);

    var stats: janitor.RepairStats = .{};
    const t0 = Io.Clock.now(.awake, io);
    var repaired = try janitor.repairSeries(gpa, &ds.series, opts, &stats);
    defer repaired.deinit(gpa);
    const t1 = Io.Clock.now(.awake, io);
    const elapsed_ms = @as(f64, @floatFromInt(t0.durationTo(t1).nanoseconds)) / 1e6;

    try store.writeAlx(io, gpa, dst, ds.header.symbolSlice(), opts.interval_ms, &repaired, &.{}, compression);

    try out.print(
        "Repaired {s} [mode={s}]: {d} -> {d} bars | gaps={d} (filled={d}, boundaries={d}, inserted={d}) in {d:.2} ms -> {s}\n",
        .{
            input_path,
            @tagName(opts.mode),
            ds.series.len(),
            repaired.len(),
            stats.gaps_detected,
            stats.gaps_repaired,
            stats.gaps_marked_boundary,
            stats.candles_inserted,
            elapsed_ms,
            dst,
        },
    );
}

fn cmdSplice(io: Io, gpa: Allocator, out: *Io.Writer, args: []const [:0]const u8) !void {
    if (args.len < 1) {
        try out.writeAll("Usage: alexandria splice <PRIMARY.alx> --fallback <SECONDARY.alx> [--interval 60000] --out <OUT.alx>\n");
        std.process.exit(1);
    }
    const primary_path = args[0];
    var fallback_path: ?[]const u8 = null;
    var out_path: ?[]const u8 = null;
    var interval_ms: i64 = 60_000;
    var compression: store.Compression = .deflate;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--fallback") and i + 1 < args.len) {
            i += 1;
            fallback_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--interval") and i + 1 < args.len) {
            i += 1;
            interval_ms = try candle.parseIntervalMs(args[i]);
        } else if (std.mem.eql(u8, args[i], "--out") and i + 1 < args.len) {
            i += 1;
            out_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--uncompressed")) {
            compression = .none;
        }
    }

    const fb_p = fallback_path orelse {
        try out.writeAll("Missing required --fallback <SECONDARY.alx>\n");
        std.process.exit(1);
    };
    const dst = out_path orelse {
        try out.writeAll("Missing required --out <OUT.alx>\n");
        std.process.exit(1);
    };

    var ds_primary = try store.readAlx(io, gpa, primary_path);
    defer ds_primary.deinit(gpa);
    var ds_fallback = try store.readAlx(io, gpa, fb_p);
    defer ds_fallback.deinit(gpa);

    var stats: janitor.SpliceStats = .{};
    const t0 = Io.Clock.now(.awake, io);
    var merged = try janitor.spliceSeries(gpa, &ds_primary.series, &ds_fallback.series, interval_ms, &stats);
    defer merged.deinit(gpa);
    const t1 = Io.Clock.now(.awake, io);
    const elapsed_ms = @as(f64, @floatFromInt(t0.durationTo(t1).nanoseconds)) / 1e6;

    try store.writeAlx(io, gpa, dst, ds_primary.header.symbolSlice(), interval_ms, &merged, &.{}, compression);

    try out.print(
        "Spliced {s} + {s}: {d} -> {d} bars | gaps={d} spliced={d} residual_boundaries={d} in {d:.2} ms -> {s}\n",
        .{ primary_path, fb_p, ds_primary.series.len(), merged.len(), stats.gaps_detected, stats.bars_spliced, stats.residual_boundaries, elapsed_ms, dst },
    );
}

fn cmdIndicators(io: Io, gpa: Allocator, out: *Io.Writer, args: []const [:0]const u8) !void {
    if (args.len < 1) {
        try out.writeAll("Usage: alexandria indicators <INPUT.alx> --add <SPEC> [--on-gap reset|ignore] --out <OUT.csv|OUT.alx>\n");
        std.process.exit(1);
    }
    const input_path = args[0];
    var add_spec: ?[]const u8 = null;
    var out_path: ?[]const u8 = null;
    var on_gap: indicators.OnGap = .reset;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--add") and i + 1 < args.len) {
            i += 1;
            add_spec = args[i];
        } else if (std.mem.eql(u8, args[i], "--on-gap") and i + 1 < args.len) {
            i += 1;
            if (std.mem.eql(u8, args[i], "reset")) {
                on_gap = .reset;
            } else if (std.mem.eql(u8, args[i], "ignore")) {
                on_gap = .ignore;
            } else {
                try out.print("Unknown --on-gap: {s} (expected reset|ignore)\n", .{args[i]});
                std.process.exit(1);
            }
        } else if (std.mem.eql(u8, args[i], "--out") and i + 1 < args.len) {
            i += 1;
            out_path = args[i];
        }
    }

    const spec_str = add_spec orelse {
        try out.writeAll("Missing required --add <SPEC>\n");
        std.process.exit(1);
    };
    const dst = out_path orelse {
        try out.writeAll("Missing required --out <OUT.csv|OUT.alx>\n");
        std.process.exit(1);
    };

    const specs = try indicators.parseSpecList(gpa, spec_str);
    defer gpa.free(specs);

    var ds = try store.readAlx(io, gpa, input_path);
    defer ds.deinit(gpa);

    const n = ds.series.len();
    const closes = ds.series.close.items;
    const flags = ds.series.flags.items;

    const ComputedCol = struct {
        name: []u8,
        values: []f64,
    };
    var computed: std.ArrayList(ComputedCol) = .empty;
    defer {
        for (computed.items) |c| {
            gpa.free(c.name);
            gpa.free(c.values);
        }
        computed.deinit(gpa);
    }

    const t0 = Io.Clock.now(.awake, io);
    for (specs) |sp| {
        switch (sp) {
            .sma => |p| {
                const vals = try gpa.alloc(f64, n);
                errdefer gpa.free(vals);
                try indicators.Sma.computeSliceWithFlags(gpa, closes, flags, on_gap, p, vals);
                const name = try std.fmt.allocPrint(gpa, "sma_{d}", .{p});
                try computed.append(gpa, .{ .name = name, .values = vals });
            },
            .ema => |p| {
                const vals = try gpa.alloc(f64, n);
                errdefer gpa.free(vals);
                try indicators.Ema.computeSliceWithFlags(closes, flags, on_gap, p, vals);
                const name = try std.fmt.allocPrint(gpa, "ema_{d}", .{p});
                try computed.append(gpa, .{ .name = name, .values = vals });
            },
            .rsi => |p| {
                const vals = try gpa.alloc(f64, n);
                errdefer gpa.free(vals);
                try indicators.Rsi.computeSliceWithFlags(closes, flags, on_gap, p, vals);
                const name = try std.fmt.allocPrint(gpa, "rsi_{d}", .{p});
                try computed.append(gpa, .{ .name = name, .values = vals });
            },
            .macd => |m| {
                const vm = try gpa.alloc(f64, n);
                errdefer gpa.free(vm);
                const vs = try gpa.alloc(f64, n);
                errdefer gpa.free(vs);
                const vh = try gpa.alloc(f64, n);
                errdefer gpa.free(vh);
                try indicators.Macd.computeSliceWithFlags(closes, flags, on_gap, m.fast, m.slow, m.signal, vm, vs, vh);
                try computed.append(gpa, .{ .name = try std.fmt.allocPrint(gpa, "macd_{d}_{d}_{d}", .{ m.fast, m.slow, m.signal }), .values = vm });
                try computed.append(gpa, .{ .name = try std.fmt.allocPrint(gpa, "macd_sig_{d}_{d}_{d}", .{ m.fast, m.slow, m.signal }), .values = vs });
                try computed.append(gpa, .{ .name = try std.fmt.allocPrint(gpa, "macd_hist_{d}_{d}_{d}", .{ m.fast, m.slow, m.signal }), .values = vh });
            },
            .bbands => |b| {
                const vu = try gpa.alloc(f64, n);
                errdefer gpa.free(vu);
                const vm = try gpa.alloc(f64, n);
                errdefer gpa.free(vm);
                const vl = try gpa.alloc(f64, n);
                errdefer gpa.free(vl);
                try indicators.Bbands.computeSliceWithFlags(gpa, closes, flags, on_gap, b.period, b.std_mult, vu, vm, vl);
                try computed.append(gpa, .{ .name = try std.fmt.allocPrint(gpa, "bb_upper_{d}", .{b.period}), .values = vu });
                try computed.append(gpa, .{ .name = try std.fmt.allocPrint(gpa, "bb_mid_{d}", .{b.period}), .values = vm });
                try computed.append(gpa, .{ .name = try std.fmt.allocPrint(gpa, "bb_lower_{d}", .{b.period}), .values = vl });
            },
        }
    }
    const t1 = Io.Clock.now(.awake, io);
    const elapsed_ms = @as(f64, @floatFromInt(t0.durationTo(t1).nanoseconds)) / 1e6;

    const extras = try gpa.alloc(store.ExtraColumn, computed.items.len);
    defer gpa.free(extras);
    for (computed.items, 0..) |c, idx| {
        extras[idx] = .{ .name = c.name, .values = c.values };
    }

    if (std.mem.endsWith(u8, dst, ".alx")) {
        try store.writeAlx(io, gpa, dst, ds.header.symbolSlice(), ds.header.interval_ms, &ds.series, extras, ds.header.compression);
    } else {
        if (std.fs.path.dirname(dst)) |parent| {
            if (parent.len > 0) try Io.Dir.cwd().createDirPath(io, parent);
        }
        const f = try Io.Dir.cwd().createFile(io, dst, .{});
        defer f.close(io);
        var buf: [32 * 1024]u8 = undefined;
        var fw = f.writer(io, &buf);
        try store.exportCsv(&fw.interface, &ds.series, extras);
        try fw.interface.flush();
    }

    try out.print(
        "Computed {d} indicator column(s) [on_gap={s}] over {d} candles in {d:.2} ms -> {s}\n",
        .{ extras.len, @tagName(on_gap), n, elapsed_ms, dst },
    );
}

fn cmdInspect(io: Io, gpa: Allocator, out: *Io.Writer, args: []const [:0]const u8) !void {
    if (args.len < 1) {
        try out.writeAll("Usage: alexandria inspect <INPUT.alx>\n");
        std.process.exit(1);
    }
    const path = args[0];
    var ds = try store.readAlx(io, gpa, path);
    defer ds.deinit(gpa);

    const n = ds.series.len();
    const rep = ds.series.inspect(ds.header.interval_ms);
    const uncomp_total = store.HEADER_SIZE + ds.header.payload_uncompressed_bytes;
    const ratio: f64 = if (ds.file_size_bytes > 0)
        @as(f64, @floatFromInt(uncomp_total)) / @as(f64, @floatFromInt(ds.file_size_bytes))
    else
        1.0;

    try out.print("File:        {s}\n", .{path});
    try out.print("Symbol:      {s}\n", .{ds.header.symbolSlice()});
    try out.print("Rows:        {d} (carry={d}, spliced={d}, boundaries={d}, missing_nan={d}, synthetic={d})\n", .{
        n,
        rep.carry_forward_count,
        rep.spliced_count,
        rep.gap_boundary_count,
        rep.missing_sentinel_count,
        rep.synthetic_count,
    });
    try out.print("Interval:    {d} ms\n", .{ds.header.interval_ms});
    try out.print("Extra cols:  {d}\n", .{ds.extra_cols.len});
    if (n > 0) {
        const start_c = candle.epochMsToCivil(ds.series.open_time.items[0]);
        const end_c = candle.epochMsToCivil(ds.series.open_time.items[n - 1]);
        try out.print(
            "Date range:  {d}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z .. {d}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z\n",
            .{
                start_c.year, start_c.month, start_c.day, start_c.hour, start_c.minute, start_c.second,
                end_c.year,   end_c.month,   end_c.day,   end_c.hour,   end_c.minute,   end_c.second,
            },
        );
    }
    try out.print("Gaps:        {d} ({d} missing bars)\n", .{ rep.gap_count, rep.missing_bars });
    try out.print("OHLC sanity: {s} (invalid={d}, non_monotonic={d})\n", .{
        if (rep.invalid_ohlc_count == 0 and rep.non_monotonic_count == 0) "OK" else "FAILED",
        rep.invalid_ohlc_count,
        rep.non_monotonic_count,
    });
    try out.print("Compression: {s} | {d} bytes on disk ({d} raw, {d:.2}x ratio)\n", .{
        @tagName(ds.header.compression),
        ds.file_size_bytes,
        uncomp_total,
        ratio,
    });
}

fn cmdExport(io: Io, gpa: Allocator, out: *Io.Writer, args: []const [:0]const u8) !void {
    if (args.len < 1) {
        try out.writeAll("Usage: alexandria export <INPUT.alx> --format csv|jsonl [--out <FILE>]\n");
        std.process.exit(1);
    }
    const input_path = args[0];
    var format: []const u8 = "csv";
    var out_path: ?[]const u8 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--format") and i + 1 < args.len) {
            i += 1;
            format = args[i];
        } else if (std.mem.eql(u8, args[i], "--out") and i + 1 < args.len) {
            i += 1;
            out_path = args[i];
        }
    }

    var ds = try store.readAlx(io, gpa, input_path);
    defer ds.deinit(gpa);

    const extras = try gpa.alloc(store.ExtraColumn, ds.extra_cols.len);
    defer gpa.free(extras);
    for (ds.extra_cols, 0..) |*ec, idx| {
        extras[idx] = .{ .name = ec.nameSlice(), .values = ec.values };
    }

    if (out_path) |dst| {
        const f = try Io.Dir.cwd().createFile(io, dst, .{});
        defer f.close(io);
        var buf: [32 * 1024]u8 = undefined;
        var fw = f.writer(io, &buf);
        if (std.mem.eql(u8, format, "jsonl")) {
            try store.exportJsonl(&fw.interface, &ds.series, extras);
        } else {
            try store.exportCsv(&fw.interface, &ds.series, extras);
        }
        try fw.interface.flush();
    } else {
        if (std.mem.eql(u8, format, "jsonl")) {
            try store.exportJsonl(out, &ds.series, extras);
        } else {
            try store.exportCsv(out, &ds.series, extras);
        }
    }
}

fn cmdBench(io: Io, gpa: Allocator, out: *Io.Writer, args: []const [:0]const u8) !void {
    var n_rows: usize = 1_000_000;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--rows") and i + 1 < args.len) {
            i += 1;
            n_rows = try std.fmt.parseInt(usize, args[i], 10);
        }
    }

    var raw: candle.CandleSeries = .empty;
    defer raw.deinit(gpa);
    try raw.ensureTotalCapacity(gpa, n_rows);

    var prng = std.Random.Xoshiro256.init(1337);
    const r = prng.random();
    var price: f64 = 60_000.0;
    var t_ms: i64 = 1704067200000;
    var generated: usize = 0;

    while (generated < n_rows) : (generated += 1) {
        if (generated > 0 and generated % 500 == 0) {
            t_ms += if (generated % 1000 == 0) 30 * 60_000 else 3 * 60_000;
        }
        const open = price;
        const close = open * @exp(0.0012 * r.floatNorm(f64));
        try raw.append(gpa, .{
            .open_time = t_ms,
            .open = open,
            .high = @max(open, close) * 1.0002,
            .low = @min(open, close) * 0.9998,
            .close = close,
            .volume = 10.0,
        });
        price = close;
        t_ms += 60_000;
    }

    var cstats: janitor.RepairStats = .{};
    const c_t0 = Io.Clock.now(.awake, io);
    var carried = try janitor.repairSeries(gpa, &raw, .{ .mode = .carry, .interval_ms = 60_000, .max_gap_bars = 5 }, &cstats);
    defer carried.deinit(gpa);
    const c_t1 = Io.Clock.now(.awake, io);
    const carry_s = @as(f64, @floatFromInt(c_t0.durationTo(c_t1).nanoseconds)) / 1e9;
    const carry_m_per_s = (@as(f64, @floatFromInt(carried.len())) / 1e6) / carry_s;

    const closes = carried.close.items;
    const flags = carried.flags.items;
    const m = closes.len;
    const out1 = try gpa.alloc(f64, m);
    defer gpa.free(out1);
    const out2 = try gpa.alloc(f64, m);
    defer gpa.free(out2);
    const out3 = try gpa.alloc(f64, m);
    defer gpa.free(out3);

    const sma_t0 = Io.Clock.now(.awake, io);
    try indicators.Sma.computeSliceWithFlags(gpa, closes, flags, .reset, 20, out1);
    const sma_t1 = Io.Clock.now(.awake, io);
    const sma_s = @as(f64, @floatFromInt(sma_t0.durationTo(sma_t1).nanoseconds)) / 1e9;
    std.mem.doNotOptimizeAway(out1[m - 1]);

    const ema_t0 = Io.Clock.now(.awake, io);
    try indicators.Ema.computeSliceWithFlags(closes, flags, .reset, 20, out1);
    const ema_t1 = Io.Clock.now(.awake, io);
    const ema_s = @as(f64, @floatFromInt(ema_t0.durationTo(ema_t1).nanoseconds)) / 1e9;
    std.mem.doNotOptimizeAway(out1[m - 1]);

    const rsi_t0 = Io.Clock.now(.awake, io);
    try indicators.Rsi.computeSliceWithFlags(closes, flags, .reset, 14, out1);
    const rsi_t1 = Io.Clock.now(.awake, io);
    const rsi_s = @as(f64, @floatFromInt(rsi_t0.durationTo(rsi_t1).nanoseconds)) / 1e9;
    std.mem.doNotOptimizeAway(out1[m - 1]);

    const macd_t0 = Io.Clock.now(.awake, io);
    try indicators.Macd.computeSliceWithFlags(closes, flags, .reset, 12, 26, 9, out1, out2, out3);
    const macd_t1 = Io.Clock.now(.awake, io);
    const macd_s = @as(f64, @floatFromInt(macd_t0.durationTo(macd_t1).nanoseconds)) / 1e9;
    std.mem.doNotOptimizeAway(out3[m - 1]);

    const bb_t0 = Io.Clock.now(.awake, io);
    try indicators.Bbands.computeSliceWithFlags(gpa, closes, flags, .reset, 20, 2.0, out1, out2, out3);
    const bb_t1 = Io.Clock.now(.awake, io);
    const bb_s = @as(f64, @floatFromInt(bb_t0.durationTo(bb_t1).nanoseconds)) / 1e9;
    std.mem.doNotOptimizeAway(out1[m - 1]);

    const total_ind_s = sma_s + ema_s + rsi_s + macd_s + bb_s;
    const m_f = @as(f64, @floatFromInt(m)) / 1e6;

    try out.print("Alexandria Benchmark ({d} bars: {d} short carry-fills, {d} hard gap boundaries)\n", .{ m, cstats.gaps_repaired, cstats.gaps_marked_boundary });
    try out.print("  Gap Policy (Carry + Mask): {d:7.2} M candles/s ({d:6.2} ms)\n", .{ carry_m_per_s, carry_s * 1e3 });
    try out.print("  SMA(20) [gap-reset]:       {d:7.2} M candles/s ({d:6.2} ms)\n", .{ m_f / sma_s, sma_s * 1e3 });
    try out.print("  EMA(20) [gap-reset]:       {d:7.2} M candles/s ({d:6.2} ms)\n", .{ m_f / ema_s, ema_s * 1e3 });
    try out.print("  RSI(14) [gap-reset]:       {d:7.2} M candles/s ({d:6.2} ms)\n", .{ m_f / rsi_s, rsi_s * 1e3 });
    try out.print("  MACD(12,26,9) [gap-reset]: {d:7.2} M candles/s ({d:6.2} ms)\n", .{ m_f / macd_s, macd_s * 1e3 });
    try out.print("  BBands(20,2) [gap-reset]:  {d:7.2} M candles/s ({d:6.2} ms)\n", .{ m_f / bb_s, bb_s * 1e3 });
    try out.print("  All 5 Indicators Combined: {d:7.2} M candles/s ({d:6.2} ms)\n", .{ m_f / total_ind_s, total_ind_s * 1e3 });
}

test "cli indicator spec parser integration" {
    const gpa = std.testing.allocator;
    const specs = try indicators.parseSpecList(gpa, "rsi:14,ema:20,macd:12:26:9,bbands:20:2");
    defer gpa.free(specs);
    try std.testing.expectEqual(@as(usize, 4), specs.len);
}
