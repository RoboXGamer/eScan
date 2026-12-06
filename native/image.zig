const std = @import("std");
const win = @import("windows.zig");
const c = win.c;
const A = std.mem.Allocator;
const Mode = @import("escl.zig").Mode;

const Bitmap = opaque {};
const Graphics = opaque {};
pub const max_pixels = 256 * 1024 * 1024;
const Startup = extern struct { version: u32 = 1, callback: ?*anyopaque = null, suppress_background: c.BOOL = 0, suppress_codecs: c.BOOL = 0 };
const Rect = extern struct { x: i32 = 0, y: i32 = 0, width: i32, height: i32 };
const BitmapData = extern struct { width: u32, height: u32, stride: i32, format: i32, scan: [*]u8, reserved: usize };
extern "gdiplus" fn GdiplusStartup(*usize, *const Startup, ?*anyopaque) callconv(.winapi) i32;
extern "gdiplus" fn GdipCreateBitmapFromStream(*c.IStream, *?*Bitmap) callconv(.winapi) i32;
extern "gdiplus" fn GdipCreateBitmapFromScan0(i32, i32, i32, i32, ?[*]u8, *?*Bitmap) callconv(.winapi) i32;
extern "gdiplus" fn GdipDisposeImage(*Bitmap) callconv(.winapi) i32;
extern "gdiplus" fn GdipGetImageWidth(*Bitmap, *u32) callconv(.winapi) i32;
extern "gdiplus" fn GdipGetImageHeight(*Bitmap, *u32) callconv(.winapi) i32;
extern "gdiplus" fn GdipGetImageHorizontalResolution(*Bitmap, *f32) callconv(.winapi) i32;
extern "gdiplus" fn GdipBitmapSetResolution(*Bitmap, f32, f32) callconv(.winapi) i32;
extern "gdiplus" fn GdipBitmapLockBits(*Bitmap, *const Rect, u32, i32, *BitmapData) callconv(.winapi) i32;
extern "gdiplus" fn GdipBitmapUnlockBits(*Bitmap, *BitmapData) callconv(.winapi) i32;
extern "gdiplus" fn GdipCreateFromHDC(c.HDC, *?*Graphics) callconv(.winapi) i32;
extern "gdiplus" fn GdipDeleteGraphics(*Graphics) callconv(.winapi) i32;
extern "gdiplus" fn GdipSetInterpolationMode(*Graphics, i32) callconv(.winapi) i32;
extern "gdiplus" fn GdipDrawImageRectRectI(*Graphics, *Bitmap, i32, i32, i32, i32, i32, i32, i32, i32, i32, ?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.winapi) i32;
extern "gdiplus" fn GdipSaveImageToStream(*Bitmap, *c.IStream, *const c.GUID, ?*const EncoderParameters) callconv(.winapi) i32;

const rgb24 = 0x21808;
const jpeg_guid: c.GUID = .{ .Data1 = 0x557cf401, .Data2 = 0x1a04, .Data3 = 0x11d3, .Data4 = .{ 0x9a, 0x73, 0, 0, 0xf8, 0x1e, 0xf3, 0x2e } };
const quality_guid: c.GUID = .{ .Data1 = 0x1d5be4b5, .Data2 = 0xfa4a, .Data3 = 0x452d, .Data4 = .{ 0x9c, 0xdd, 0x5d, 0xb3, 0x51, 0x05, 0xe7, 0xeb } };
const EncoderParameters = extern struct {
    count: u32 = 1,
    parameters: [1]extern struct { guid: c.GUID, count: u32, kind: u32, value: *const u32 },
};

pub fn startup() !void {
    var token: usize = 0;
    if (GdiplusStartup(&token, &.{}, null) != 0) return error.ImageServiceUnavailable;
}

pub fn stream(bytes: []const u8) !*c.IStream {
    if (bytes.len > std.math.maxInt(u32)) return error.ImageTooLarge;
    return c.SHCreateMemStream(if (bytes.len == 0) null else bytes.ptr, @intCast(bytes.len)) orelse error.CannotCreateStream;
}

pub fn releaseStream(value: *c.IStream) void {
    _ = value.lpVtbl.*.Release.?(value);
}

pub fn readStream(a: A, value: *c.IStream) ![]u8 {
    var size: c.ULARGE_INTEGER = undefined;
    var offset = std.mem.zeroes(c.LARGE_INTEGER);
    try win.hresult(value.lpVtbl.*.Seek.?(value, offset, c.STREAM_SEEK_END, &size));
    if (size.QuadPart > 512 * 1024 * 1024) return error.ImageTooLarge;
    offset.QuadPart = 0;
    try win.hresult(value.lpVtbl.*.Seek.?(value, offset, c.STREAM_SEEK_SET, null));
    const data = try a.alloc(u8, @intCast(size.QuadPart));
    errdefer a.free(data);
    var count: u32 = 0;
    try win.hresult(value.lpVtbl.*.Read.?(value, data.ptr, @intCast(data.len), &count));
    if (count != data.len) return error.IncompleteImageStream;
    return data;
}

pub const Image = struct {
    bitmap: *Bitmap,
    source: ?*c.IStream = null,
    width: u32,
    height: u32,

    pub fn open(bytes: []const u8) !Image {
        const source = try stream(bytes);
        errdefer releaseStream(source);
        var bitmap: ?*Bitmap = null;
        if (GdipCreateBitmapFromStream(source, &bitmap) != 0) return error.InvalidImage;
        const decoded = bitmap orelse return error.InvalidImage;
        errdefer _ = GdipDisposeImage(decoded);
        var width: u32 = 0;
        var height: u32 = 0;
        if (GdipGetImageWidth(decoded, &width) != 0 or GdipGetImageHeight(decoded, &height) != 0 or
            width == 0 or height == 0 or @as(u64, width) * height > max_pixels) return error.InvalidImageSize;
        return .{ .bitmap = decoded, .source = source, .width = width, .height = height };
    }

    pub fn close(self: Image) void {
        _ = GdipDisposeImage(self.bitmap);
        if (self.source) |source| releaseStream(source);
    }

    pub fn dpi(self: Image) u32 {
        var value: f32 = 0;
        _ = GdipGetImageHorizontalResolution(self.bitmap, &value);
        return if (value >= 1 and value <= 65535) @intFromFloat(@round(value)) else 96;
    }

    pub fn draw(self: Image, dc: c.HDC, x: i32, y: i32, width: i32, height: i32, edge: f32) void {
        var graphics: ?*Graphics = null;
        if (GdipCreateFromHDC(dc, &graphics) != 0) return;
        const target = graphics orelse return;
        defer _ = GdipDeleteGraphics(target);
        _ = GdipSetInterpolationMode(target, 7);
        const out_height: i32 = @intFromFloat(@as(f32, @floatFromInt(height)) * edge);
        const in_height: i32 = @intFromFloat(@as(f32, @floatFromInt(self.height)) * edge);
        if (out_height > 0 and in_height > 0) _ = GdipDrawImageRectRectI(target, self.bitmap, x, y, width, out_height, 0, 0, @intCast(self.width), in_height, 2, null, null, null);
    }

    fn lock(self: Image, access: u32) !BitmapData {
        var data: BitmapData = undefined;
        const rect: Rect = .{ .width = @intCast(self.width), .height = @intCast(self.height) };
        if (GdipBitmapLockBits(self.bitmap, &rect, access, rgb24, &data) != 0) return error.InvalidImagePixels;
        return data;
    }

    pub fn validate(self: Image) !void {
        var data = try self.lock(1);
        _ = GdipBitmapUnlockBits(self.bitmap, &data);
    }

    fn row(data: BitmapData, y: u32) []u8 {
        const offset = @as(isize, @intCast(y)) * data.stride;
        const address: usize = @bitCast(@as(isize, @bitCast(@intFromPtr(data.scan))) + offset);
        const ptr: [*]u8 = @ptrFromInt(address);
        return ptr[0 .. @as(usize, data.width) * 3];
    }

    pub fn jpeg(self: Image, a: A, dpi_value: u32) ![]u8 {
        const output = try stream("");
        defer releaseStream(output);
        const resolution: f32 = @floatFromInt(dpi_value);
        _ = GdipBitmapSetResolution(self.bitmap, resolution, resolution);
        const quality: u32 = 95;
        const params: EncoderParameters = .{ .parameters = .{.{ .guid = quality_guid, .count = 1, .kind = 4, .value = &quality }} };
        if (GdipSaveImageToStream(self.bitmap, output, &jpeg_guid, &params) != 0) return error.CannotEncodeJpeg;
        return readStream(a, output);
    }

    pub fn png(self: Image, a: A, mode: Mode, dpi_value: u32) ![]u8 {
        var pixels = try self.lock(1);
        defer _ = GdipBitmapUnlockBits(self.bitmap, &pixels);
        const packed_width = switch (mode) {
            .RGB24 => @as(usize, self.width) * 3,
            .Grayscale8 => self.width,
            .BlackAndWhite1 => (@as(usize, self.width) + 7) / 8,
        };
        var compressed = try std.Io.Writer.Allocating.initCapacity(a, 4096);
        defer compressed.deinit();
        const window = try a.alloc(u8, std.compress.flate.max_window_len);
        defer a.free(window);
        var compressor = try std.compress.flate.Compress.init(&compressed.writer, window, .zlib, std.compress.flate.Compress.Options.default);
        const scanline = try a.alloc(u8, packed_width + 1);
        defer a.free(scanline);
        scanline[0] = 0;
        const dest = scanline[1..];
        for (0..self.height) |y| {
            const line = row(pixels, @intCast(y));
            if (mode == .BlackAndWhite1) @memset(dest, 0);
            for (0..self.width) |x| {
                const blue = line[x * 3];
                const green = line[x * 3 + 1];
                const red = line[x * 3 + 2];
                const gray: u8 = @intCast((@as(u32, red) * 299 + @as(u32, green) * 587 + @as(u32, blue) * 114 + 500) / 1000);
                switch (mode) {
                    .RGB24 => dest[x * 3 ..][0..3].* = .{ red, green, blue },
                    .Grayscale8 => dest[x] = gray,
                    .BlackAndWhite1 => if (gray >= 128) {
                        dest[x / 8] |= @as(u8, 128) >> @as(u3, @intCast(x % 8));
                    },
                }
            }
            try compressor.writer.writeAll(scanline);
        }
        try compressor.finish();
        var result: win.Bytes = .empty;
        errdefer result.deinit(a);
        try result.appendSlice(a, png_signature);
        var header: [13]u8 = @splat(0);
        std.mem.writeInt(u32, header[0..4], self.width, .big);
        std.mem.writeInt(u32, header[4..8], self.height, .big);
        header[8] = if (mode == .BlackAndWhite1) 1 else 8;
        header[9] = if (mode == .RGB24) 2 else 0;
        try chunk(a, &result, "IHDR", &header);
        var density: [9]u8 = @splat(0);
        const ppm: u32 = @intCast((@as(u64, dpi_value) * 10000 + 127) / 254);
        std.mem.writeInt(u32, density[0..4], ppm, .big);
        std.mem.writeInt(u32, density[4..8], ppm, .big);
        density[8] = 1;
        try chunk(a, &result, "pHYs", &density);
        try chunk(a, &result, "IDAT", compressed.written());
        try chunk(a, &result, "IEND", "");
        return result.toOwnedSlice(a);
    }

    pub fn partialEdge(self: Image) f32 {
        var pixels = self.lock(1) catch return 0;
        defer _ = GdipBitmapUnlockBits(self.bitmap, &pixels);
        for (0..self.height) |y| {
            const line = row(pixels, @intCast(y));
            for (line) |value| {
                if (value < 122 or value > 134) break;
            } else return @as(f32, @floatFromInt(y)) / @as(f32, @floatFromInt(self.height));
        }
        return 0;
    }
};

pub const png_signature = "\x89PNG\r\n\x1a\n";
pub fn isPdf(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, "%PDF-");
}
pub fn isJpeg(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, "\xff\xd8\xff");
}

pub const Jpeg = struct { components: u8, sequential: bool };
pub fn jpegInfo(bytes: []const u8) ?Jpeg {
    if (!isJpeg(bytes)) return null;
    var i: usize = 2;
    while (i + 4 < bytes.len) {
        if (bytes[i] != 0xff) return null;
        i += 1;
        if (bytes[i] == 0xff) {
            i -= 1;
            while (i + 1 < bytes.len and bytes[i + 1] == 0xff) : (i += 1) {}
            continue;
        }
        const marker = bytes[i];
        i += 1;
        const length = std.mem.readInt(u16, bytes[i..][0..2], .big);
        if (length < 2 or i + length > bytes.len) return null;
        if (marker >= 0xc0 and marker <= 0xcf and marker != 0xc4 and marker != 0xc8 and marker != 0xcc and length >= 8) {
            return .{ .components = bytes[i + 7], .sequential = marker == 0xc0 or marker == 0xc1 };
        }
        if (marker == 0xda or marker == 0xd9) return null;
        i += length;
    }
    return null;
}

fn chunk(a: A, out: *win.Bytes, name: *const [4]u8, data: []const u8) !void {
    var number: [4]u8 = undefined;
    std.mem.writeInt(u32, &number, @intCast(data.len), .big);
    try out.appendSlice(a, &number);
    const start = out.items.len;
    try out.appendSlice(a, name);
    try out.appendSlice(a, data);
    std.mem.writeInt(u32, &number, std.hash.Crc32.hash(out.items[start..]), .big);
    try out.appendSlice(a, &number);
}
