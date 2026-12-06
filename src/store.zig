const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const candle = @import("candle.zig");
const CandleSeries = candle.CandleSeries;

pub const MAGIC: [4]u8 = .{ 'A', 'L', 'X', '1' };
pub const FORMAT_VERSION: u16 = 1;
pub const HEADER_SIZE: usize = 64;

pub const Compression = enum(u8) {
    none = 0,
    deflate = 1,
};

pub const Header = struct {
    magic: [4]u8 = MAGIC,
    version: u16 = FORMAT_VERSION,
    compression: Compression = .deflate,
    extra_col_count: u8 = 0,
    row_count: u64 = 0,
    interval_ms: i64 = 60_000,
    payload_uncompressed_bytes: u64 = 0,
    symbol_len: u8 = 0,
    symbol: [31]u8 = @splat(0),

    pub fn setSymbol(self: *Header, sym: []const u8) void {
        const n = @min(sym.len, self.symbol.len);
        @memset(&self.symbol, 0);
        @memcpy(self.symbol[0..n], sym[0..n]);
        self.symbol_len = @intCast(n);
    }

    pub fn symbolSlice(self: *const Header) []const u8 {
        const n = @min(@as(usize, self.symbol_len), self.symbol.len);
        return self.symbol[0..n];
    }

    pub fn encode(self: *const Header) [HEADER_SIZE]u8 {
        var buf: [HEADER_SIZE]u8 = @splat(0);
        @memcpy(buf[0..4], &self.magic);
        std.mem.writeInt(u16, buf[4..6], self.version, .little);
        buf[6] = @intFromEnum(self.compression);
        buf[7] = self.extra_col_count;
        std.mem.writeInt(u64, buf[8..16], self.row_count, .little);
        std.mem.writeInt(i64, buf[16..24], self.interval_ms, .little);
        std.mem.writeInt(u64, buf[24..32], self.payload_uncompressed_bytes, .little);
        buf[32] = self.symbol_len;
        @memcpy(buf[33..64], &self.symbol);
        return buf;
    }

    pub fn decode(buf: *const [HEADER_SIZE]u8) !Header {
        if (!std.mem.eql(u8, buf[0..4], &MAGIC)) return error.InvalidAlxMagic;
        const version = std.mem.readInt(u16, buf[4..6], .little);
        if (version != FORMAT_VERSION) return error.UnsupportedAlxVersion;
        const comp = std.enums.fromInt(Compression, buf[6]) orelse return error.UnsupportedCompression;
        var h: Header = .{
            .version = version,
            .compression = comp,
            .extra_col_count = buf[7],
            .row_count = std.mem.readInt(u64, buf[8..16], .little),
            .interval_ms = std.mem.readInt(i64, buf[16..24], .little),
            .payload_uncompressed_bytes = std.mem.readInt(u64, buf[24..32], .little),
            .symbol_len = buf[32],
            .symbol = buf[33..64].*,
        };
        if (h.symbol_len > h.symbol.len) h.symbol_len = h.symbol.len;
        return h;
    }
};

pub const ExtraColumn = struct {
    name: []const u8,
    values: []const f64,
};

pub const OwnedExtraColumn = struct {
    name: [31]u8 = @splat(0),
    name_len: u8 = 0,
    values: []f64,

    pub fn nameSlice(self: *const OwnedExtraColumn) []const u8 {
        return self.name[0..@min(@as(usize, self.name_len), self.name.len)];
    }
};

pub const AlxDataset = struct {
    header: Header,
    series: CandleSeries,
    extra_cols: []OwnedExtraColumn = &.{},
    file_size_bytes: u64 = 0,

    pub fn deinit(self: *AlxDataset, gpa: Allocator) void {
        self.series.deinit(gpa);
        for (self.extra_cols) |col| {
            gpa.free(col.values);
        }
        if (self.extra_cols.len > 0) gpa.free(self.extra_cols);
        self.* = undefined;
    }
};

fn computeUncompressedPayloadBytes(row_count: usize, extra_col_count: usize) u64 {
    const base: u64 = @as(u64, row_count) * (8 * 6 + 1);
    const extra: u64 = @as(u64, extra_col_count) * (32 + @as(u64, row_count) * 8);
    return base + extra;
}

fn writeColumnPayload(w: *Io.Writer, series: *const CandleSeries, extra_cols: []const ExtraColumn) !void {
    const n = series.len();
    var num_buf: [8]u8 = undefined;

    for (series.open_time.items) |v| {
        std.mem.writeInt(i64, &num_buf, v, .little);
        try w.writeAll(&num_buf);
    }
    const float_cols = [_][]const f64{
        series.open.items,
        series.high.items,
        series.low.items,
        series.close.items,
        series.volume.items,
    };
    for (float_cols) |col| {
        for (col) |v| {
            std.mem.writeInt(u64, &num_buf, @bitCast(v), .little);
            try w.writeAll(&num_buf);
        }
    }
    try w.writeAll(series.flags.items);

    for (extra_cols) |ec| {
        std.debug.assert(ec.values.len == n);
        var name_hdr: [32]u8 = @splat(0);
        const nl = @min(ec.name.len, 31);
        name_hdr[0] = @intCast(nl);
        @memcpy(name_hdr[1 .. 1 + nl], ec.name[0..nl]);
        try w.writeAll(&name_hdr);
        for (ec.values) |v| {
            std.mem.writeInt(u64, &num_buf, @bitCast(v), .little);
            try w.writeAll(&num_buf);
        }
    }
}

/// Write a `CandleSeries` (and optional extra indicator columns) to an `.alx` file.
pub fn writeAlx(
    io: Io,
    gpa: Allocator,
    path: []const u8,
    symbol: []const u8,
    interval_ms: i64,
    series: *const CandleSeries,
    extra_cols: []const ExtraColumn,
    compression: Compression,
) !void {
    if (std.fs.path.dirname(path)) |parent| {
        if (parent.len > 0) {
            try Io.Dir.cwd().createDirPath(io, parent);
        }
    }

    const file = try Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);

    var file_buf: [16 * 1024]u8 = undefined;
    var fw = file.writer(io, &file_buf);

    var header: Header = .{
        .compression = compression,
        .extra_col_count = @intCast(extra_cols.len),
        .row_count = series.len(),
        .interval_ms = interval_ms,
        .payload_uncompressed_bytes = computeUncompressedPayloadBytes(series.len(), extra_cols.len),
    };
    header.setSymbol(symbol);

    const enc = header.encode();
    try fw.interface.writeAll(&enc);

    switch (compression) {
        .none => {
            try writeColumnPayload(&fw.interface, series, extra_cols);
        },
        .deflate => {
            const comp_buf = try gpa.alloc(u8, std.compress.flate.max_window_len);
            defer gpa.free(comp_buf);
            var comp = try std.compress.flate.Compress.init(
                &fw.interface,
                comp_buf,
                .raw,
                .level_3,
            );
            try writeColumnPayload(&comp.writer, series, extra_cols);
            try comp.finish();
        },
    }

    try fw.interface.flush();
}

fn readColumnPayload(
    r: *Io.Reader,
    gpa: Allocator,
    row_count: usize,
    extra_col_count: usize,
) !struct { series: CandleSeries, extra: []OwnedExtraColumn } {
    var series: CandleSeries = .empty;
    errdefer series.deinit(gpa);
    try series.ensureTotalCapacity(gpa, row_count);

    try series.open_time.resize(gpa, row_count);
    try series.open.resize(gpa, row_count);
    try series.high.resize(gpa, row_count);
    try series.low.resize(gpa, row_count);
    try series.close.resize(gpa, row_count);
    try series.volume.resize(gpa, row_count);
    try series.flags.resize(gpa, row_count);

    for (0..row_count) |i| {
        series.open_time.items[i] = try r.takeInt(i64, .little);
    }
    const float_cols = [_][]f64{
        series.open.items,
        series.high.items,
        series.low.items,
        series.close.items,
        series.volume.items,
    };
    for (float_cols) |col| {
        for (0..row_count) |i| {
            col[i] = @bitCast(try r.takeInt(u64, .little));
        }
    }
    try r.readSliceAll(series.flags.items);

    var extra: []OwnedExtraColumn = &.{};
    if (extra_col_count > 0) {
        extra = try gpa.alloc(OwnedExtraColumn, extra_col_count);
        var loaded: usize = 0;
        errdefer {
            for (extra[0..loaded]) |c| gpa.free(c.values);
            gpa.free(extra);
        }
        for (0..extra_col_count) |c_idx| {
            var name_hdr: [32]u8 = undefined;
            try r.readSliceAll(&name_hdr);
            const vals = try gpa.alloc(f64, row_count);
            errdefer gpa.free(vals);
            for (0..row_count) |i| {
                vals[i] = @bitCast(try r.takeInt(u64, .little));
            }
            extra[c_idx] = .{
                .name = name_hdr[1..32].*,
                .name_len = @min(name_hdr[0], 31),
                .values = vals,
            };
            loaded += 1;
        }
    }

    return .{ .series = series, .extra = extra };
}

/// Read an `.alx` file into an `AlxDataset`.
pub fn readAlx(io: Io, gpa: Allocator, path: []const u8) !AlxDataset {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);

    const st = try file.stat(io);
    var file_buf: [16 * 1024]u8 = undefined;
    var fr = file.reader(io, &file_buf);

    var hdr_buf: [HEADER_SIZE]u8 = undefined;
    try fr.interface.readSliceAll(&hdr_buf);
    const header = try Header.decode(&hdr_buf);

    const row_count: usize = @intCast(header.row_count);
    const extra_count: usize = header.extra_col_count;

    const payload = switch (header.compression) {
        .none => try readColumnPayload(&fr.interface, gpa, row_count, extra_count),
        .deflate => blk: {
            const win = try gpa.alloc(u8, std.compress.flate.max_window_len);
            defer gpa.free(win);
            var decomp = std.compress.flate.Decompress.init(&fr.interface, .raw, win);
            break :blk try readColumnPayload(&decomp.reader, gpa, row_count, extra_count);
        },
    };

    return .{
        .header = header,
        .series = payload.series,
        .extra_cols = payload.extra,
        .file_size_bytes = st.size,
    };
}

/// Zero-copy read-only mmap view for uncompressed `.alx` files (`Compression.none`).
pub const MmapAlxView = struct {
    mapped: []align(std.heap.page_size_min) const u8,
    header: Header,
    open_time: []const i64,
    open: []const f64,
    high: []const f64,
    low: []const f64,
    close: []const f64,
    volume: []const f64,
    flags: []const u8,

    pub fn openFile(io: Io, path: []const u8) !MmapAlxView {
        const file = try Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        const st = try file.stat(io);
        if (st.size < HEADER_SIZE) return error.TruncatedFile;

        const mapped = try std.posix.mmap(
            null,
            @intCast(st.size),
            .{ .READ = true },
            .{ .TYPE = .PRIVATE },
            file.handle,
            0,
        );
        errdefer std.posix.munmap(mapped);

        const header = try Header.decode(mapped[0..HEADER_SIZE]);
        if (header.compression != .none) return error.CompressedFileRequiresDecompression;
        if (@import("builtin").cpu.arch.endian() != .little) return error.UnsupportedEndianness;

        const n: usize = @intCast(header.row_count);
        const expected = HEADER_SIZE + computeUncompressedPayloadBytes(n, 0);
        if (st.size < expected) return error.TruncatedFile;

        var off: usize = HEADER_SIZE;
        const open_time = std.mem.bytesAsSlice(i64, @as([]align(8) const u8, @alignCast(mapped[off .. off + n * 8])));
        off += n * 8;
        const open_col = std.mem.bytesAsSlice(f64, @as([]align(8) const u8, @alignCast(mapped[off .. off + n * 8])));
        off += n * 8;
        const high_col = std.mem.bytesAsSlice(f64, @as([]align(8) const u8, @alignCast(mapped[off .. off + n * 8])));
        off += n * 8;
        const low_col = std.mem.bytesAsSlice(f64, @as([]align(8) const u8, @alignCast(mapped[off .. off + n * 8])));
        off += n * 8;
        const close_col = std.mem.bytesAsSlice(f64, @as([]align(8) const u8, @alignCast(mapped[off .. off + n * 8])));
        off += n * 8;
        const vol_col = std.mem.bytesAsSlice(f64, @as([]align(8) const u8, @alignCast(mapped[off .. off + n * 8])));
        off += n * 8;
        const flags_col = mapped[off .. off + n];

        return .{
            .mapped = mapped,
            .header = header,
            .open_time = open_time,
            .open = open_col,
            .high = high_col,
            .low = low_col,
            .close = close_col,
            .volume = vol_col,
            .flags = flags_col,
        };
    }

    pub fn deinit(self: *MmapAlxView) void {
        std.posix.munmap(self.mapped);
        self.* = undefined;
    }
};

/// Write series into Hive-partitioned directory layout:
/// `<base_dir>/year=YYYY/month=MM/symbol=<SYMBOL>/part-0.alx`
pub fn writeHivePartition(
    io: Io,
    gpa: Allocator,
    base_dir: []const u8,
    symbol: []const u8,
    year: i32,
    month: u8,
    interval_ms: i64,
    series: *const CandleSeries,
    compression: Compression,
) ![]u8 {
    const out_path = try std.fmt.allocPrint(
        gpa,
        "{s}/year={d}/month={d:0>2}/symbol={s}/part-0.alx",
        .{ base_dir, year, month, symbol },
    );
    errdefer gpa.free(out_path);
    try writeAlx(io, gpa, out_path, symbol, interval_ms, series, &.{}, compression);
    return out_path;
}

fn writeCsvFloat(w: *Io.Writer, v: f64) !void {
    if (std.math.isNan(v)) return;
    try w.print("{d}", .{v});
}

fn writeJsonFloat(w: *Io.Writer, v: f64) !void {
    if (std.math.isNan(v)) {
        try w.writeAll("null");
    } else {
        try w.print("{d}", .{v});
    }
}

/// Stream CSV export to any `Io.Writer` (includes `flags` provenance bitmask).
pub fn exportCsv(
    w: *Io.Writer,
    series: *const CandleSeries,
    extra_cols: []const ExtraColumn,
) !void {
    try w.writeAll("open_time,open,high,low,close,volume,flags");
    for (extra_cols) |ec| {
        try w.writeByte(',');
        try w.writeAll(ec.name);
    }
    try w.writeByte('\n');

    const n = series.len();
    for (0..n) |i| {
        try w.print("{d},", .{series.open_time.items[i]});
        try writeCsvFloat(w, series.open.items[i]);
        try w.writeByte(',');
        try writeCsvFloat(w, series.high.items[i]);
        try w.writeByte(',');
        try writeCsvFloat(w, series.low.items[i]);
        try w.writeByte(',');
        try writeCsvFloat(w, series.close.items[i]);
        try w.writeByte(',');
        try writeCsvFloat(w, series.volume.items[i]);
        try w.print(",{d}", .{series.flags.items[i]});
        for (extra_cols) |ec| {
            const v = ec.values[i];
            if (std.math.isNan(v)) {
                try w.writeAll(",");
            } else {
                try w.print(",{d:.8}", .{v});
            }
        }
        try w.writeByte('\n');
    }
}

/// Stream JSONL export to any `Io.Writer` (includes `flags` provenance bitmask and JSON-safe nulls for NaN).
pub fn exportJsonl(
    w: *Io.Writer,
    series: *const CandleSeries,
    extra_cols: []const ExtraColumn,
) !void {
    const n = series.len();
    for (0..n) |i| {
        try w.print("{{\"open_time\":{d},\"open\":", .{series.open_time.items[i]});
        try writeJsonFloat(w, series.open.items[i]);
        try w.writeAll(",\"high\":");
        try writeJsonFloat(w, series.high.items[i]);
        try w.writeAll(",\"low\":");
        try writeJsonFloat(w, series.low.items[i]);
        try w.writeAll(",\"close\":");
        try writeJsonFloat(w, series.close.items[i]);
        try w.writeAll(",\"volume\":");
        try writeJsonFloat(w, series.volume.items[i]);
        try w.print(",\"flags\":{d}", .{series.flags.items[i]});
        for (extra_cols) |ec| {
            const v = ec.values[i];
            if (std.math.isNan(v)) {
                try w.print(",\"{s}\":null", .{ec.name});
            } else {
                try w.print(",\"{s}\":{d:.8}", .{ ec.name, v });
            }
        }
        try w.writeAll("}\n");
    }
}

test "store: .alx deflate & uncompressed mmap roundtrip" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var s: CandleSeries = .empty;
    defer s.deinit(gpa);

    for (0..64) |i| {
        const base = 100.0 + @as(f64, @floatFromInt(i)) * 0.5;
        try s.append(gpa, .{
            .open_time = 1704067200000 + @as(i64, @intCast(i)) * 60_000,
            .open = base,
            .high = base + 1.25,
            .low = base - 0.75,
            .close = base + 0.5,
            .volume = 42.0,
            .flags = if (i % 7 == 0) candle.FLAG_GAP_BOUNDARY else candle.FLAG_REAL,
        });
    }

    var extra_vals: [64]f64 = undefined;
    for (0..64) |i| extra_vals[i] = @as(f64, @floatFromInt(i)) * 1.5;
    const extras = [_]ExtraColumn{.{ .name = "rsi_14", .values = &extra_vals }};

    const p_comp = "/tmp/alexandria_test_comp.alx";
    const p_raw = "/tmp/alexandria_test_raw.alx";
    defer Io.Dir.cwd().deleteFile(io, p_comp) catch {};
    defer Io.Dir.cwd().deleteFile(io, p_raw) catch {};

    try writeAlx(io, gpa, p_comp, "BTCUSDT", 60_000, &s, &extras, .deflate);
    var ds = try readAlx(io, gpa, p_comp);
    defer ds.deinit(gpa);

    try std.testing.expectEqualStrings("BTCUSDT", ds.header.symbolSlice());
    try std.testing.expectEqual(@as(usize, 64), ds.series.len());
    try std.testing.expectEqual(@as(usize, 1), ds.extra_cols.len);
    try std.testing.expectEqualStrings("rsi_14", ds.extra_cols[0].nameSlice());
    for (0..64) |i| {
        try std.testing.expectEqual(s.open_time.items[i], ds.series.open_time.items[i]);
        try std.testing.expectEqual(s.close.items[i], ds.series.close.items[i]);
        try std.testing.expectEqual(s.flags.items[i], ds.series.flags.items[i]);
        try std.testing.expectEqual(extra_vals[i], ds.extra_cols[0].values[i]);
    }

    try writeAlx(io, gpa, p_raw, "BTCUSDT", 60_000, &s, &.{}, .none);
    var mv = try MmapAlxView.openFile(io, p_raw);
    defer mv.deinit();
    try std.testing.expectEqual(@as(usize, 64), mv.open_time.len);
    try std.testing.expectEqual(s.close.items[31], mv.close[31]);
    try std.testing.expectEqual(s.flags.items[7], mv.flags[7]);
}
