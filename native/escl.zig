const std = @import("std");
const win = @import("windows.zig");
const c = win.c;
const Allocator = std.mem.Allocator;

pub const Mode = enum {
    RGB24,
    Grayscale8,
    BlackAndWhite1,

    pub fn label(self: Mode) [:0]const u16 {
        return switch (self) {
            .RGB24 => win.wide("Color"),
            .Grayscale8 => win.wide("Grayscale"),
            .BlackAndWhite1 => win.wide("Black and white"),
        };
    }
};
pub const Area = struct { width: u32, height: u32 };
pub const Capabilities = struct {
    area: Area = .{ .width = 2481, .height = 3508 },
    resolutions: [3]std.ArrayList(u32) = @splat(.empty),
    jpeg: bool = false,
    pdf: bool = false,
    formats: bool = false,
    format_ext: bool = false,

    pub fn fallback(a: Allocator) !Capabilities {
        var result: Capabilities = .{};
        try result.resolutions[0].append(a, 300);
        try result.resolutions[1].append(a, 300);
        return result;
    }
};

// Match local names so scanners can choose their own XML namespace prefixes.
fn tag(xml: *[]const u8, name: []const u8) ?[]const u8 {
    var start: usize = 0;
    while (std.mem.indexOfScalarPos(u8, xml.*, start, '<')) |open| {
        const end = std.mem.indexOfScalarPos(u8, xml.*, open + 1, '>') orelse return null;
        start = end + 1;
        const text = xml.*[open + 1 .. end];
        if (text.len == 0 or std.mem.indexOfScalar(u8, "/!?", text[0]) != null) continue;
        const head = text[0 .. std.mem.indexOfAny(u8, text, " \t\r\n/") orelse text.len];
        const local = if (std.mem.lastIndexOfScalar(u8, head, ':')) |i| head[i + 1 ..] else head;
        if (!win.eql(u8, local, name)) continue;
        var close = start;
        while (std.mem.indexOfPos(u8, xml.*, close, "</")) |at| {
            const finish = std.mem.indexOfScalarPos(u8, xml.*, at + 2, '>') orelse return null;
            close = finish + 1;
            if (win.eql(u8, std.mem.trim(u8, xml.*[at + 2 .. finish], " \t\r\n"), head)) {
                const result = xml.*[start..at];
                xml.* = xml.*[close..];
                return result;
            }
        }
        return null;
    }
    return null;
}

fn first(xml: []const u8, name: []const u8) ?[]const u8 {
    var remaining = xml;
    return std.mem.trim(u8, tag(&remaining, name) orelse return null, " \t\r\n");
}

fn number(xml: []const u8, name: []const u8) u32 {
    return std.fmt.parseInt(u32, first(xml, name) orelse return 0, 10) catch 0;
}

pub fn parse(a: Allocator, xml: []const u8) !Capabilities {
    const platen = first(xml, "PlatenInputCaps") orelse return error.NoFlatbed;
    var caps: Capabilities = .{ .area = .{ .width = number(platen, "MaxWidth"), .height = number(platen, "MaxHeight") } };
    if (caps.area.width == 0 or caps.area.height == 0) return error.NoScanArea;
    var entries = platen;
    while (tag(&entries, "SettingProfile")) |profile| {
        var modes: [3]bool = @splat(false);
        var colors = profile;
        while (tag(&colors, "ColorMode")) |value| {
            inline for (std.meta.tags(Mode)) |mode| {
                if (win.eql(u8, std.mem.trim(u8, value, " \t\r\n"), @tagName(mode))) modes[@backingInt(mode)] = true;
            }
        }
        var resolutions = profile;
        while (tag(&resolutions, "DiscreteResolution")) |resolution| {
            const x = number(resolution, "XResolution");
            if (x != 0 and x == number(resolution, "YResolution")) try addDpi(a, &caps, modes, x);
        }
        resolutions = profile;
        while (tag(&resolutions, "ResolutionRange")) |range| {
            const low = number(range, "Min");
            const high = number(range, "Max");
            for ([_]u32{ 75, 100, 150, 200, 300, 600, 1200 }) |dpi| {
                if (low != 0 and low <= dpi and dpi <= high) try addDpi(a, &caps, modes, dpi);
            }
        }
    }
    var supported = false;
    for (&caps.resolutions) |*list| {
        supported = supported or list.items.len > 0;
        std.mem.sort(u32, list.items, {}, std.sort.asc(u32));
    }
    if (!supported) return error.NoSupportedSettings;
    for ([_][]const u8{ "DocumentFormat", "DocumentFormatExt" }, 0..) |name, index| {
        var formats = platen;
        while (tag(&formats, name)) |raw| {
            const value = std.mem.trim(u8, raw, " \t\r\n");
            caps.formats = caps.formats or value.len > 0;
            caps.jpeg = caps.jpeg or win.eql(u8, value, "image/jpeg");
            caps.pdf = caps.pdf or win.eql(u8, value, "application/pdf");
            caps.format_ext = caps.format_ext or index == 1;
        }
    }
    return caps;
}

fn addDpi(a: Allocator, caps: *Capabilities, modes: [3]bool, dpi: u32) !void {
    for (modes, &caps.resolutions) |enabled, *list| {
        if (enabled and std.mem.indexOfScalar(u32, list.items, dpi) == null) try list.append(a, dpi);
    }
}

pub fn settings(a: Allocator, area: Area, dpi: u32, mode: Mode, caps: Capabilities) ![]const u8 {
    const gray = std.mem.indexOfScalar(u32, caps.resolutions[@backingInt(Mode.Grayscale8)].items, dpi) != null;
    const requested = if (mode == .BlackAndWhite1 and gray) .Grayscale8 else mode;
    if (requested == .BlackAndWhite1 and caps.formats and !caps.pdf) return error.NoCompatibleBlackAndWhiteFormat;
    const mime = if (requested == .BlackAndWhite1 and caps.pdf)
        "application/pdf"
    else if (requested != .BlackAndWhite1 and caps.jpeg)
        "image/jpeg"
    else
        "";
    const format = if (mime.len == 0) "" else try std.fmt.allocPrint(a, "<pwg:DocumentFormat>{s}</pwg:DocumentFormat>", .{mime});
    const ext = if (mime.len == 0 or !caps.format_ext) "" else try std.fmt.allocPrint(a, "<scan:DocumentFormatExt>{s}</scan:DocumentFormatExt>", .{mime});
    return std.fmt.allocPrint(
        a,
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>" ++
            "<scan:ScanSettings xmlns:scan=\"http://schemas.hp.com/imaging/escl/2011/05/03\" xmlns:pwg=\"http://www.pwg.org/schemas/2010/12/sm\">" ++
            "<pwg:Version>2.0</pwg:Version><scan:Intent>Document</scan:Intent><pwg:ScanRegions><pwg:ScanRegion>" ++
            "<pwg:ContentRegionUnits>escl:ThreeHundredthsOfInches</pwg:ContentRegionUnits><pwg:XOffset>0</pwg:XOffset><pwg:YOffset>0</pwg:YOffset>" ++
            "<pwg:Width>{d}</pwg:Width><pwg:Height>{d}</pwg:Height></pwg:ScanRegion></pwg:ScanRegions><pwg:InputSource>Platen</pwg:InputSource>" ++
            "<scan:ColorMode>{s}</scan:ColorMode>{s}{s}<scan:XResolution>{d}</scan:XResolution><scan:YResolution>{d}</scan:YResolution></scan:ScanSettings>",
        .{ area.width, area.height, @tagName(requested), format, ext, dpi, dpi },
    );
}

pub const Url = struct {
    host: []const u8,
    port: u16,
    secure: bool,
    path: []const u8,

    pub fn parseUrl(a: Allocator, input: []const u8) !Url {
        const prefix = std.mem.indexOf(u8, input, "://");
        const address = if (prefix == null) try std.fmt.allocPrint(a, "http://{s}", .{input}) else input;
        const text = try win.utf16(a, address);
        var parts = std.mem.zeroes(c.URL_COMPONENTS);
        parts.dwStructSize = @sizeOf(c.URL_COMPONENTS);
        parts.dwHostNameLength = 1;
        parts.dwUrlPathLength = 1;
        parts.dwExtraInfoLength = 1;
        if (c.WinHttpCrackUrl(text.ptr, 0, 0, &parts) == 0 or parts.dwHostNameLength == 0) return error.InvalidScannerAddress;
        if (parts.nScheme != c.INTERNET_SCHEME_HTTP and parts.nScheme != c.INTERNET_SCHEME_HTTPS) return error.InvalidScannerAddress;
        var host = try std.unicode.utf16LeToUtf8Alloc(a, parts.lpszHostName[0..parts.dwHostNameLength]);
        if (host.len > 1 and host[0] == '[' and host[host.len - 1] == ']') host = host[1 .. host.len - 1];
        const path = if (parts.dwUrlPathLength > 0)
            try std.unicode.utf16LeToUtf8Alloc(a, parts.lpszUrlPath[0..parts.dwUrlPathLength])
        else
            "";
        return .{ .host = host, .port = parts.nPort, .secure = parts.nScheme == c.INTERNET_SCHEME_HTTPS, .path = path };
    }

    pub fn endpoint(self: Url, a: Allocator, suffix: []const u8) ![]const u8 {
        const base = std.mem.trimEnd(u8, self.path, "/");
        const path = if (std.ascii.endsWithIgnoreCase(base, "/eSCL")) base else try std.fmt.allocPrint(a, "{s}/eSCL", .{base});
        return std.fmt.allocPrint(a, "{s}/{s}", .{ path, suffix });
    }
};

pub const Progress = *const fn ([]const u8) void;
pub const Preview = *const fn ([]const u8) void;
pub const Response = struct { status: u32, data: []const u8 = "", location: []const u8 = "" };

pub fn request(a: Allocator, server: Url, path: []const u8, body: ?[]const u8, timeout: c_int, progress: ?Progress, preview: ?Preview) !Response {
    const session = c.WinHttpOpen(win.wide("eScan/0.1"), c.WINHTTP_ACCESS_TYPE_NO_PROXY, null, null, 0) orelse return error.NetworkUnavailable;
    defer _ = c.WinHttpCloseHandle(session);
    _ = c.WinHttpSetTimeouts(session, timeout, timeout, timeout, timeout);
    const host = try win.utf16(a, server.host);
    const conn = c.WinHttpConnect(session, host.ptr, server.port, 0) orelse return error.ScannerConnectionFailed;
    defer _ = c.WinHttpCloseHandle(conn);
    const target = try win.utf16(a, path);
    const req = c.WinHttpOpenRequest(conn, if (body != null) win.wide("POST") else win.wide("GET"), target.ptr, null, null, null, if (server.secure) c.WINHTTP_FLAG_SECURE else 0) orelse return error.ScannerRequestFailed;
    defer _ = c.WinHttpCloseHandle(req);
    var redirects: u32 = c.WINHTTP_OPTION_REDIRECT_POLICY_NEVER;
    _ = c.WinHttpSetOption(req, c.WINHTTP_OPTION_REDIRECT_POLICY, &redirects, @sizeOf(u32));
    if (server.secure) {
        var flags: u32 = c.SECURITY_FLAG_IGNORE_UNKNOWN_CA | c.SECURITY_FLAG_IGNORE_CERT_CN_INVALID | c.SECURITY_FLAG_IGNORE_CERT_DATE_INVALID | c.SECURITY_FLAG_IGNORE_CERT_WRONG_USAGE;
        _ = c.WinHttpSetOption(req, c.WINHTTP_OPTION_SECURITY_FLAGS, &flags, @sizeOf(u32));
    }
    const len: u32 = @intCast(if (body) |data| data.len else 0);
    if (c.WinHttpSendRequest(req, if (body != null) win.wide("Content-Type: text/xml\r\n") else null, if (body != null) 24 else 0, if (body) |data| @constCast(data.ptr) else null, len, len, 0) == 0 or c.WinHttpReceiveResponse(req, null) == 0) return error.ScannerRequestFailed;
    var result: Response = .{ .status = 0 };
    var size: u32 = @sizeOf(u32);
    if (c.WinHttpQueryHeaders(req, c.WINHTTP_QUERY_STATUS_CODE | c.WINHTTP_QUERY_FLAG_NUMBER, null, &result.status, &size, null) == 0) return error.ScannerResponseInvalid;
    var location: [4096]u16 = undefined;
    size = @sizeOf(@TypeOf(location));
    if (c.WinHttpQueryHeaders(req, c.WINHTTP_QUERY_LOCATION, null, &location, &size, null) != 0) {
        result.location = try win.utf8(a, @ptrCast(&location));
    }
    if (result.status == 200 and progress != null) progress.?("Transferring scan...");
    var data: win.Bytes = .empty;
    var chunk: [8192]u8 = undefined;
    var last_preview: u64 = 0;
    while (true) {
        var count: u32 = 0;
        if (c.WinHttpReadData(req, &chunk, chunk.len, &count) == 0) return error.ScannerTransferFailed;
        if (count == 0) break;
        if (data.items.len + count > 512 * 1024 * 1024) return error.ScannerResponseTooLarge;
        try data.appendSlice(a, chunk[0..count]);
        if (preview) |show| {
            const now = c.GetTickCount64();
            if (result.status == 200 and now - last_preview >= 600) {
                last_preview = now;
                show(data.items);
            }
        }
    }
    result.data = data.items;
    return result;
}

pub fn documentPath(a: Allocator, job: []const u8, scan_path: []const u8) ![]const u8 {
    if (job.len == 0) return error.MissingScanJobLocation;
    const raw = if (std.mem.indexOf(u8, job, "://") != null)
        (try Url.parseUrl(a, job)).path
    else if (job[0] == '/')
        job
    else
        try std.fmt.allocPrint(a, "{s}/{s}", .{ scan_path[0..std.mem.lastIndexOfScalar(u8, scan_path, '/').?], job });
    return std.fmt.allocPrint(a, "{s}/NextDocument", .{std.mem.trimEnd(u8, raw, "/")});
}
