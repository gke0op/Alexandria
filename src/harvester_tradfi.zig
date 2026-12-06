const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;
const candle = @import("candle.zig");
const Candle = candle.Candle;
const CandleSeries = candle.CandleSeries;

pub const HISTDATA_BASE = "https://www.histdata.com";
pub const USER_AGENT = "Mozilla/5.0 (compatible; Google-Agent; +https://developers.google.com/crawling/docs/crawlers-fetchers/google-agent)";

const LFH_SIG = [_]u8{ 0x50, 0x4b, 0x03, 0x04 };

/// Resolve common index/commodity/FX aliases to HistData lowercase pair codes.
pub fn resolveSymbol(raw: []const u8, buf: *[32]u8) []const u8 {
    var upper: [32]u8 = undefined;
    var len: usize = 0;
    for (raw) |ch| {
        if (ch == '/' or ch == '-') continue;
        if (len < upper.len) {
            upper[len] = std.ascii.toUpper(ch);
            buf[len] = std.ascii.toLower(ch);
            len += 1;
        }
    }
    const key = upper[0..len];

    if (std.mem.eql(u8, key, "US100") or std.mem.eql(u8, key, "NASDAQ") or std.mem.eql(u8, key, "NSXUSD")) return "nsxusd";
    if (std.mem.eql(u8, key, "SPX") or std.mem.eql(u8, key, "SP500") or std.mem.eql(u8, key, "SPXUSD")) return "spxusd";
    if (std.mem.eql(u8, key, "DAX") or std.mem.eql(u8, key, "GER40") or std.mem.eql(u8, key, "GRXEUR")) return "grxeur";
    if (std.mem.eql(u8, key, "FTSE") or std.mem.eql(u8, key, "UK100") or std.mem.eql(u8, key, "UKXGBP")) return "ukxgbp";
    if (std.mem.eql(u8, key, "NIKKEI") or std.mem.eql(u8, key, "NKX") or std.mem.eql(u8, key, "JPXJPY")) return "jpxjpy";
    if (std.mem.eql(u8, key, "WTI") or std.mem.eql(u8, key, "WTIUSD")) return "wtiusd";
    if (std.mem.eql(u8, key, "BRENT") or std.mem.eql(u8, key, "BCOUSD")) return "bcousd";
    if (std.mem.eql(u8, key, "GOLD") or std.mem.eql(u8, key, "XAUUSD")) return "xauusd";
    return buf[0..len];
}

/// Zero-allocation parser for HistData GENERIC_ASCII semicolon CSV lines:
/// `YYYYMMDD HHMMSS;O;H;L;C;V`
pub fn parseHistDataCsvLine(line_raw: []const u8) !?Candle {
    const line = std.mem.trim(u8, line_raw, " \t\r\n");
    if (line.len < 15 or !std.ascii.isDigit(line[0])) return null;

    var it = std.mem.splitScalar(u8, line, ';');
    const dt_str = it.next() orelse return error.MalformedHistDataLine;
    const o_str = it.next() orelse return error.MalformedHistDataLine;
    const h_str = it.next() orelse return error.MalformedHistDataLine;
    const l_str = it.next() orelse return error.MalformedHistDataLine;
    const c_str = it.next() orelse return error.MalformedHistDataLine;
    const v_str = it.next() orelse "0";

    if (dt_str.len < 15 or dt_str[8] != ' ') return error.MalformedHistDataTimestamp;

    const year = try std.fmt.parseInt(i32, dt_str[0..4], 10);
    const month = try std.fmt.parseInt(u8, dt_str[4..6], 10);
    const day = try std.fmt.parseInt(u8, dt_str[6..8], 10);
    const hour = try std.fmt.parseInt(u8, dt_str[9..11], 10);
    const minute = try std.fmt.parseInt(u8, dt_str[11..13], 10);
    const second = try std.fmt.parseInt(u8, dt_str[13..15], 10);

    const open_time = candle.dateToEpochMs(year, month, day, hour, minute, second, 0);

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

/// Stream-parse HistData semicolon CSV from any `Io.Reader`, optionally filtering by `month_filter`.
pub fn streamParseHistDataCsv(
    r: *Io.Reader,
    gpa: Allocator,
    out: *CandleSeries,
    month_filter: ?u8,
) !void {
    while (true) {
        const maybe_line = r.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => return error.CsvLineTooLong,
            else => return err,
        };
        const line = maybe_line orelse break;
        if (try parseHistDataCsvLine(line)) |c| {
            if (month_filter) |mf| {
                const civ = candle.epochMsToCivil(c.open_time);
                if (civ.month != mf) continue;
            }
            try out.append(gpa, c);
        }
    }
}

/// Extract the first `.csv` entry from a ZIP buffer (streaming deflate inflate into `CandleSeries`).
pub fn parseHistDataZipBytes(
    gpa: Allocator,
    zip_bytes: []const u8,
    out: *CandleSeries,
    month_filter: ?u8,
) !void {
    var off: usize = 0;
    while (off + 30 <= zip_bytes.len) {
        if (!std.mem.eql(u8, zip_bytes[off .. off + 4], &LFH_SIG)) break;

        const comp_method = std.mem.readInt(u16, zip_bytes[off + 8 .. off + 10][0..2], .little);
        const comp_size: usize = std.mem.readInt(u32, zip_bytes[off + 18 .. off + 22][0..4], .little);
        const name_len: usize = std.mem.readInt(u16, zip_bytes[off + 26 .. off + 28][0..2], .little);
        const extra_len: usize = std.mem.readInt(u16, zip_bytes[off + 28 .. off + 30][0..2], .little);

        const name_start = off + 30;
        const data_start = name_start + name_len + extra_len;
        if (data_start > zip_bytes.len) return error.TruncatedZip;

        const name = zip_bytes[name_start .. name_start + name_len];
        const data_end = if (comp_size > 0 and data_start + comp_size <= zip_bytes.len)
            data_start + comp_size
        else
            zip_bytes.len;

        if (std.mem.endsWith(u8, name, ".csv")) {
            var fixed_r = Io.Reader.fixed(zip_bytes[data_start..data_end]);
            switch (comp_method) {
                0 => try streamParseHistDataCsv(&fixed_r, gpa, out, month_filter),
                8 => {
                    const win = try gpa.alloc(u8, std.compress.flate.max_window_len);
                    defer gpa.free(win);
                    var decomp = std.compress.flate.Decompress.init(&fixed_r, .raw, win);
                    try streamParseHistDataCsv(&decomp.reader, gpa, out, month_filter);
                },
                else => return error.UnsupportedZipCompressionMethod,
            }
            return;
        }

        if (comp_size == 0) break;
        off = data_start + comp_size;
    }

    return error.CsvNotFoundInZip;
}

/// Extract the hidden `id="tk"` token from HistData.com's download page HTML.
fn extractTkToken(html: []const u8) ?[]const u8 {
    const marker = "id=\"tk\" value=\"";
    const pos = std.mem.indexOf(u8, html, marker) orelse return null;
    const val_start = pos + marker.len;
    const end_rel = std.mem.indexOfScalar(u8, html[val_start..], '"') orelse return null;
    return html[val_start .. val_start + end_rel];
}

/// Fetch 1-minute HistData.com ZIP directly over HTTP (GET token -> POST `/get.php`)
/// and inflate/parse the semicolon CSV into `CandleSeries`.
pub fn fetchTradFi(
    io: Io,
    gpa: Allocator,
    raw_symbol: []const u8,
    year: i32,
    month: ?u8,
) !CandleSeries {
    var sym_buf: [32]u8 = undefined;
    const pair = resolveSymbol(raw_symbol, &sym_buf);

    var upper_pair_buf: [32]u8 = undefined;
    for (pair, 0..) |ch, i| upper_pair_buf[i] = std.ascii.toUpper(ch);
    const upper_pair = upper_pair_buf[0..pair.len];

    const page_url = if (month) |m|
        try std.fmt.allocPrint(
            gpa,
            "{s}/download-free-forex-historical-data/?/ascii/1-minute-bar-quotes/{s}/{d}/{d}",
            .{ HISTDATA_BASE, pair, year, m },
        )
    else
        try std.fmt.allocPrint(
            gpa,
            "{s}/download-free-forex-historical-data/?/ascii/1-minute-bar-quotes/{s}/{d}",
            .{ HISTDATA_BASE, pair, year },
        );
    defer gpa.free(page_url);

    var client: http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    var html_aw: Io.Writer.Allocating = .init(gpa);
    defer html_aw.deinit();

    const page_res = try client.fetch(.{
        .location = .{ .url = page_url },
        .method = .GET,
        .response_writer = &html_aw.writer,
        .extra_headers = &.{
            .{ .name = "User-Agent", .value = USER_AGENT },
        },
    });
    if (page_res.status != .ok) return error.HistDataPageUnavailable;

    const tk = extractTkToken(html_aw.written()) orelse return error.HistDataTokenNotFound;

    const datemonth = if (month) |m|
        try std.fmt.allocPrint(gpa, "{d}{d:0>2}", .{ year, m })
    else
        try std.fmt.allocPrint(gpa, "{d}", .{year});
    defer gpa.free(datemonth);

    const form_body = try std.fmt.allocPrint(
        gpa,
        "tk={s}&date={d}&datemonth={s}&platform=ASCII&timeframe=M1&fxpair={s}",
        .{ tk, year, datemonth, upper_pair },
    );
    defer gpa.free(form_body);

    var zip_aw: Io.Writer.Allocating = .init(gpa);
    defer zip_aw.deinit();

    const get_url = HISTDATA_BASE ++ "/get.php";
    const zip_res = try client.fetch(.{
        .location = .{ .url = get_url },
        .method = .POST,
        .payload = form_body,
        .response_writer = &zip_aw.writer,
        .headers = .{
            .content_type = .{ .override = "application/x-www-form-urlencoded" },
        },
        .extra_headers = &.{
            .{ .name = "Referer", .value = page_url },
            .{ .name = "Origin", .value = HISTDATA_BASE },
            .{ .name = "User-Agent", .value = USER_AGENT },
        },
    });
    if (zip_res.status != .ok) return error.HistDataDownloadFailed;

    var series: CandleSeries = .empty;
    errdefer series.deinit(gpa);
    try parseHistDataZipBytes(gpa, zip_aw.written(), &series, month);
    return series;
}

test "harvester_tradfi: zero-alloc semicolon CSV & ZIP inflate parser" {
    const gpa = std.testing.allocator;
    const csv_data =
        "20240102 000100;16825.50;16830.25;16820.00;16828.75;142\n" ++
        "20240102 000200;16828.75;16835.00;16827.50;16834.00;98\n" ++
        "20240201 000100;17100.00;17105.00;17095.00;17102.00;50\n";

    // Build a minimal valid ZIP containing a deflate-compressed .csv entry
    var comp_aw = try Io.Writer.Allocating.initCapacity(gpa, 1024);
    defer comp_aw.deinit();
    const c_win = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(c_win);
    var comp = try std.compress.flate.Compress.init(&comp_aw.writer, c_win, .raw, .level_3);
    try comp.writer.writeAll(csv_data);
    try comp.finish();
    const comp_bytes = comp_aw.written();

    const entry_name = "DAT_ASCII_NSXUSD_M1_2024.csv";
    var zip_aw: Io.Writer.Allocating = .init(gpa);
    defer zip_aw.deinit();
    var lfh: [30]u8 = @splat(0);
    @memcpy(lfh[0..4], &LFH_SIG);
    std.mem.writeInt(u16, lfh[8..10], 8, .little); // deflate
    std.mem.writeInt(u32, lfh[18..22], @intCast(comp_bytes.len), .little);
    std.mem.writeInt(u32, lfh[22..26], @intCast(csv_data.len), .little);
    std.mem.writeInt(u16, lfh[26..28], @intCast(entry_name.len), .little);
    try zip_aw.writer.writeAll(&lfh);
    try zip_aw.writer.writeAll(entry_name);
    try zip_aw.writer.writeAll(comp_bytes);

    var series: CandleSeries = .empty;
    defer series.deinit(gpa);
    try parseHistDataZipBytes(gpa, zip_aw.written(), &series, 1);

    // Month filter = 1 should keep only the 2 January rows
    try std.testing.expectEqual(@as(usize, 2), series.len());
    try std.testing.expectEqual(candle.dateToEpochMs(2024, 1, 2, 0, 1, 0, 0), series.open_time.items[0]);
    try std.testing.expectApproxEqAbs(@as(f64, 16828.75), series.close.items[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 16834.00), series.close.items[1], 1e-9);

    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("nsxusd", resolveSymbol("US100", &buf));
    try std.testing.expectEqualStrings("xauusd", resolveSymbol("GOLD", &buf));
}
