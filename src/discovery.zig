const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;

pub const USER_AGENT = "Alexandria/2.0 (+https://github.com/gke0op/Alexandria)";
pub const DUKASCOPY_META_URL = "https://freeserv.dukascopy.com/2.0/index.php?path=common%2Finstruments";
pub const BINANCE_S3_LIST_BASE = "https://s3-ap-northeast-1.amazonaws.com/data.binance.vision";
pub const BINANCE_VISION_BASE = "https://data.binance.vision/data/spot/monthly/klines";

pub const DukascopyInstrument = struct {
    /// Canonical historical datafeed path code (e.g. "USA30IDXUSD", "EURUSD").
    code: []u8,
    /// Human-readable title (e.g. "USA30.IDX/USD", "EUR/USD").
    title: []u8,
    /// Description (e.g. "USA 30 Index").
    description: []u8,
    /// Integer-to-price scale factor derived live from `pipValue / 10.0`.
    point_value: f64,

    pub fn deinit(self: *DukascopyInstrument, gpa: Allocator) void {
        gpa.free(self.code);
        gpa.free(self.title);
        gpa.free(self.description);
        self.* = undefined;
    }
};

pub const DukascopyCatalog = struct {
    items: std.ArrayList(DukascopyInstrument) = .empty,

    pub const empty: DukascopyCatalog = .{};

    pub fn deinit(self: *DukascopyCatalog, gpa: Allocator) void {
        for (self.items.items) |*item| item.deinit(gpa);
        self.items.deinit(gpa);
        self.* = .empty;
    }

    /// Find the best matching instrument by canonical code, normalized title, or description.
    pub fn find(self: *const DukascopyCatalog, query: []const u8) ?*const DukascopyInstrument {
        var norm_q: [64]u8 = undefined;
        const q = normalizeAlphaNum(query, &norm_q);
        if (q.len == 0) return null;

        // Pass 1: exact canonical code match
        for (self.items.items) |*inst| {
            if (eqlIgnoreCase(inst.code, q)) return inst;
        }
        // Pass 2: normalized title match (strips '/', '-', '.')
        var norm_t: [64]u8 = undefined;
        for (self.items.items) |*inst| {
            const t = normalizeAlphaNum(inst.title, &norm_t);
            if (eqlIgnoreCase(t, q)) return inst;
        }
        // Pass 3: prefix match on code or title
        for (self.items.items) |*inst| {
            if (startsWithIgnoreCase(inst.code, q)) return inst;
        }
        // Pass 4: substring match on code, title, or description
        for (self.items.items) |*inst| {
            if (containsIgnoreCase(inst.code, q) or
                containsIgnoreCase(inst.title, query) or
                containsIgnoreCase(inst.description, query))
            {
                return inst;
            }
        }
        return null;
    }
};

pub fn normalizeAlphaNum(raw: []const u8, buf: []u8) []const u8 {
    var len: usize = 0;
    for (raw) |ch| {
        if (ch == '/' or ch == '-' or ch == '.' or ch == '_' or ch == ' ') continue;
        if (len < buf.len) {
            buf[len] = std.ascii.toUpper(ch);
            len += 1;
        }
    }
    return buf[0..len];
}

pub fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

pub fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    return eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// Parse Dukascopy's live JSONP (`jsonp({...})`) or raw JSON instrument metadata payload
/// into a `DukascopyCatalog` with exact `point_value = pipValue / 10.0`.
pub fn parseDukascopyCatalogJsonp(gpa: Allocator, raw_body: []const u8) !DukascopyCatalog {
    const start = std.mem.indexOfScalar(u8, raw_body, '{') orelse return error.InvalidMetadataJson;
    const end = std.mem.lastIndexOfScalar(u8, raw_body, '}') orelse return error.InvalidMetadataJson;
    if (end <= start) return error.InvalidMetadataJson;

    const json_slice = raw_body[start .. end + 1];
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, json_slice, .{});
    defer parsed.deinit();

    const root_obj = switch (parsed.value) {
        .object => |obj| obj,
        else => return error.InvalidMetadataJson,
    };

    const instruments_obj = if (root_obj.get("instruments")) |v| switch (v) {
        .object => |o| o,
        else => root_obj,
    } else root_obj;

    var catalog: DukascopyCatalog = .empty;
    errdefer catalog.deinit(gpa);

    var it = instruments_obj.iterator();
    while (it.next()) |entry| {
        const val_obj = switch (entry.value_ptr.*) {
            .object => |o| o,
            else => continue,
        };

        var norm_key_buf: [64]u8 = undefined;
        const code_slice: []const u8 = if (val_obj.get("historical_filename")) |hf| switch (hf) {
            .string => |s| if (s.len > 0) s else normalizeAlphaNum(entry.key_ptr.*, &norm_key_buf),
            else => normalizeAlphaNum(entry.key_ptr.*, &norm_key_buf),
        } else normalizeAlphaNum(entry.key_ptr.*, &norm_key_buf);

        const title_slice: []const u8 = if (val_obj.get("title")) |t| switch (t) {
            .string => |s| s,
            else => entry.key_ptr.*,
        } else if (val_obj.get("name")) |n| switch (n) {
            .string => |s| s,
            else => entry.key_ptr.*,
        } else entry.key_ptr.*;

        const desc_slice: []const u8 = if (val_obj.get("description")) |d| switch (d) {
            .string => |s| s,
            else => "",
        } else "";

        const pip_val: f64 = if (val_obj.get("pipValue")) |pv| switch (pv) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            .number_string => |ns| std.fmt.parseFloat(f64, ns) catch 0.0001,
            else => 0.0001,
        } else 0.0001;

        const point_val: f64 = if (pip_val > 0.0) pip_val / 10.0 else 0.00001;

        const code_owned = try gpa.dupe(u8, code_slice);
        errdefer gpa.free(code_owned);
        const title_owned = try gpa.dupe(u8, title_slice);
        errdefer gpa.free(title_owned);
        const desc_owned = try gpa.dupe(u8, desc_slice);
        errdefer gpa.free(desc_owned);

        try catalog.items.append(gpa, .{
            .code = code_owned,
            .title = title_owned,
            .description = desc_owned,
            .point_value = point_val,
        });
    }

    return catalog;
}

/// Fetch live Dukascopy instrument metadata (1,600+ instruments) over HTTPS.
pub fn fetchDukascopyCatalog(io: Io, gpa: Allocator) !DukascopyCatalog {
    var client: http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    const res = try client.fetch(.{
        .location = .{ .url = DUKASCOPY_META_URL },
        .method = .GET,
        .response_writer = &aw.writer,
        .extra_headers = &.{
            .{ .name = "User-Agent", .value = USER_AGENT },
            .{ .name = "Referer", .value = "https://freeserv.dukascopy.com/" },
        },
    });
    if (res.status != .ok) return error.DukascopyCatalogUnavailable;

    return parseDukascopyCatalogJsonp(gpa, aw.written());
}

pub const ResolvedDukascopy = struct {
    code: []u8,
    point_value: f64,

    pub fn deinit(self: *ResolvedDukascopy, gpa: Allocator) void {
        gpa.free(self.code);
        self.* = undefined;
    }
};

/// Dynamically resolve a Dukascopy instrument code and exact point scale from the live catalog.
pub fn resolveDukascopyInstrument(io: Io, gpa: Allocator, query: []const u8) !ResolvedDukascopy {
    var catalog = try fetchDukascopyCatalog(io, gpa);
    defer catalog.deinit(gpa);

    const inst = catalog.find(query) orelse return error.InstrumentNotFound;
    return .{
        .code = try gpa.dupe(u8, inst.code),
        .point_value = inst.point_value,
    };
}

/// Parse S3 `ListObjectsV2` XML `<CommonPrefixes><Prefix>...</Prefix></CommonPrefixes>`
/// to extract Binance Vision symbol names dynamically (zero hardcoded symbol lists).
pub fn parseBinanceS3SymbolsXml(gpa: Allocator, xml: []const u8) !std.ArrayList([]u8) {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |s| gpa.free(s);
        out.deinit(gpa);
    }

    const prefix_marker = "<Prefix>data/spot/monthly/klines/";
    const end_tag = "</Prefix>";
    var pos: usize = 0;

    while (std.mem.indexOfPos(u8, xml, pos, prefix_marker)) |m_idx| {
        const sym_start = m_idx + prefix_marker.len;
        const end_idx = std.mem.indexOfPos(u8, xml, sym_start, end_tag) orelse break;
        const raw_inner = xml[sym_start..end_idx];
        if (std.mem.endsWith(u8, raw_inner, "/")) {
            const inner = raw_inner[0 .. raw_inner.len - 1];
            if (inner.len > 0 and std.mem.indexOfScalar(u8, inner, '/') == null) {
                try out.append(gpa, try gpa.dupe(u8, inner));
            }
        }
        pos = end_idx + end_tag.len;
    }

    return out;
}

/// Discover available Binance Vision spot kline symbols matching `query_prefix` live via S3 XML.
pub fn discoverBinanceSymbols(io: Io, gpa: Allocator, query_prefix: []const u8) !std.ArrayList([]u8) {
    var upper_buf: [64]u8 = undefined;
    const prefix = normalizeAlphaNum(query_prefix, &upper_buf);

    const url = try std.fmt.allocPrint(
        gpa,
        "{s}?list-type=2&delimiter=/&prefix=data/spot/monthly/klines/{s}",
        .{ BINANCE_S3_LIST_BASE, prefix },
    );
    defer gpa.free(url);

    var client: http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    const res = try client.fetch(.{
        .location = .{ .url = url },
        .method = .GET,
        .response_writer = &aw.writer,
        .extra_headers = &.{
            .{ .name = "User-Agent", .value = USER_AGENT },
        },
    });
    if (res.status != .ok) return error.BinanceDiscoveryFailed;

    return parseBinanceS3SymbolsXml(gpa, aw.written());
}

/// Fast `HEAD` probe to check whether Binance Vision hosts a monthly kline archive for `(symbol, year, month, interval)`.
pub fn probeBinanceMonthly(
    io: Io,
    gpa: Allocator,
    symbol: []const u8,
    year: i32,
    month: u8,
    interval: []const u8,
) bool {
    var upper_buf: [32]u8 = undefined;
    const sym = normalizeAlphaNum(symbol, &upper_buf);
    if (sym.len == 0) return false;

    const url = std.fmt.allocPrint(
        gpa,
        "{s}/{s}/{s}/{s}-{s}-{d}-{d:0>2}.zip",
        .{ BINANCE_VISION_BASE, sym, interval, sym, interval, year, month },
    ) catch return false;
    defer gpa.free(url);

    var client: http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    const uri = std.Uri.parse(url) catch return false;
    var req = client.request(.HEAD, uri, .{
        .extra_headers = &.{
            .{ .name = "User-Agent", .value = USER_AGENT },
        },
    }) catch return false;
    defer req.deinit();

    req.sendBodiless() catch return false;
    var redirect_buf: [4096]u8 = undefined;
    const resp = req.receiveHead(&redirect_buf) catch return false;
    return resp.head.status == .ok;
}

test "discovery: parse Dukascopy JSONP instrument catalog & point_value" {
    const gpa = std.testing.allocator;
    const sample_jsonp =
        \\jsonp({
        \\  "instruments": {
        \\    "EUR/USD": {
        \\      "title": "EUR/USD",
        \\      "description": "Euro vs US Dollar",
        \\      "historical_filename": "EURUSD",
        \\      "pipValue": 0.0001
        \\    },
        \\    "USA30.IDX/USD": {
        \\      "title": "USA30.IDX/USD",
        \\      "description": "USA 30 Index",
        \\      "historical_filename": "USA30IDXUSD",
        \\      "pipValue": 0.01
        \\    }
        \\  }
        \\});
    ;

    var cat = try parseDukascopyCatalogJsonp(gpa, sample_jsonp);
    defer cat.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 2), cat.items.items.len);

    const eur = cat.find("eur/usd") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("EURUSD", eur.code);
    try std.testing.expectApproxEqAbs(@as(f64, 0.00001), eur.point_value, 1e-12);

    const dow = cat.find("USA30") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("USA30IDXUSD", dow.code);
    try std.testing.expectApproxEqAbs(@as(f64, 0.001), dow.point_value, 1e-12);
}

test "discovery: parse Binance Vision S3 ListObjectsV2 XML prefixes" {
    const gpa = std.testing.allocator;
    const xml =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<ListBucketResult>
        \\  <Prefix>data/spot/monthly/klines/BTC</Prefix>
        \\  <CommonPrefixes><Prefix>data/spot/monthly/klines/BTCUSDC/</Prefix></CommonPrefixes>
        \\  <CommonPrefixes><Prefix>data/spot/monthly/klines/BTCUSDT/</Prefix></CommonPrefixes>
        \\</ListBucketResult>
    ;

    var syms = try parseBinanceS3SymbolsXml(gpa, xml);
    defer {
        for (syms.items) |s| gpa.free(s);
        syms.deinit(gpa);
    }

    try std.testing.expectEqual(@as(usize, 2), syms.items.len);
    try std.testing.expectEqualStrings("BTCUSDC", syms.items[0]);
    try std.testing.expectEqualStrings("BTCUSDT", syms.items[1]);
}
