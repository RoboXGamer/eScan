const std = @import("std");
const win = @import("windows.zig");
const image = @import("image.zig");
const c = win.c;
const A = std.mem.Allocator;

// WinRT interfaces have six IInspectable entries before their own methods.
const Object = extern struct {
    vtable: [*]const *const anyopaque,

    fn method(self: *Object, slot: usize, comptime T: type) T {
        return @ptrCast(self.vtable[slot]);
    }

    fn release(self: *Object) void {
        _ = self.method(2, *const fn (*Object) callconv(.winapi) u32)(self);
    }

    fn query(self: *Object, iid: *const c.GUID) !*Object {
        var value: ?*Object = null;
        try win.hresult(self.method(0, *const fn (*Object, *const c.GUID, *?*Object) callconv(.winapi) c.HRESULT)(self, iid, &value));
        return value orelse error.PdfComponentUnavailable;
    }
};
const HString = ?*anyopaque;
extern "api-ms-win-core-winrt-l1-1-0" fn RoInitialize(u32) callconv(.winapi) c.HRESULT;
extern "api-ms-win-core-winrt-l1-1-0" fn RoUninitialize() callconv(.winapi) void;
extern "api-ms-win-core-winrt-l1-1-0" fn RoGetActivationFactory(HString, *const c.GUID, *?*Object) callconv(.winapi) c.HRESULT;
extern "api-ms-win-core-winrt-l1-1-0" fn RoActivateInstance(HString, *?*Object) callconv(.winapi) c.HRESULT;
extern "api-ms-win-core-winrt-string-l1-1-0" fn WindowsCreateString([*]const u16, u32, *HString) callconv(.winapi) c.HRESULT;
extern "api-ms-win-core-winrt-string-l1-1-0" fn WindowsDeleteString(HString) callconv(.winapi) c.HRESULT;
extern "shcore" fn CreateRandomAccessStreamOverStream(*c.IStream, u32, *const c.GUID, *?*Object) callconv(.winapi) c.HRESULT;

const random_stream: c.GUID = .{ .Data1 = 0x905a0fe1, .Data2 = 0xbc53, .Data3 = 0x11df, .Data4 = .{ 0x8c, 0x49, 0, 0x1e, 0x4f, 0xc6, 0x86, 0xda } };
const document_statics: c.GUID = .{ .Data1 = 0x433a0b5f, .Data2 = 0xc007, .Data3 = 0x4788, .Data4 = .{ 0x90, 0xf2, 8, 0x14, 0x3d, 0x92, 0x25, 0x99 } };
const options_iid: c.GUID = .{ .Data1 = 0x3c98056f, .Data2 = 0xb7cf, .Data3 = 0x4c29, .Data4 = .{ 0x9a, 4, 0x52, 0xd9, 2, 0x67, 0xf4, 0x25 } };
const async_info: c.GUID = .{ .Data1 = 0x36, .Data2 = 0, .Data3 = 0, .Data4 = .{ 0xc0, 0, 0, 0, 0, 0, 0, 0x46 } };
const closable_iid: c.GUID = .{ .Data1 = 0x30d5a829, .Data2 = 0x7fa4, .Data3 = 0x4026, .Data4 = .{ 0x83, 0xbb, 0xd7, 0x5b, 0xae, 0x4e, 0xa9, 0x9e } };

fn activate(comptime name: []const u8, iid: ?*const c.GUID) !*Object {
    const chars = win.wide(name);
    var string: HString = null;
    try win.hresult(WindowsCreateString(chars.ptr, chars.len, &string));
    defer _ = WindowsDeleteString(string);
    var output: ?*Object = null;
    try win.hresult(if (iid) |guid| RoGetActivationFactory(string, guid, &output) else RoActivateInstance(string, &output));
    return output orelse error.PdfComponentUnavailable;
}

fn randomAccess(stream: *c.IStream) !*Object {
    var result: ?*Object = null;
    try win.hresult(CreateRandomAccessStreamOverStream(stream, 0, &random_stream, &result));
    return result orelse error.PdfStreamUnavailable;
}

fn wait(op: *Object) !void {
    const info = try op.query(&async_info);
    defer info.release();
    const start = c.GetTickCount64();
    var status: i32 = 0;
    while (status == 0) {
        try win.hresult(info.method(7, *const fn (*Object, *i32) callconv(.winapi) c.HRESULT)(info, &status));
        if (status != 0) break;
        if (c.GetTickCount64() - start >= 60000) {
            _ = info.method(9, *const fn (*Object) callconv(.winapi) c.HRESULT)(info);
            return error.PdfOperationTimedOut;
        }
        c.Sleep(10);
    }
    if (status != 1) return error.PdfOperationFailed;
}

pub const Rendered = struct { bytes: []const u8, width: f32, height: f32 };
pub const Document = struct {
    object: *Object,
    count: u32,

    // Each caller opens and closes on its own MTA worker thread.
    pub fn open(bytes: []const u8) !Document {
        try win.hresult(RoInitialize(1));
        errdefer RoUninitialize();
        const source = try image.stream(bytes);
        defer image.releaseStream(source);
        const random = try randomAccess(source);
        defer random.release();
        const factory = try activate("Windows.Data.Pdf.PdfDocument", &document_statics);
        defer factory.release();
        var operation: ?*Object = null;
        try win.hresult(factory.method(8, *const fn (*Object, *Object, *?*Object) callconv(.winapi) c.HRESULT)(factory, random, &operation));
        const op = operation orelse return error.InvalidPdf;
        defer op.release();
        try wait(op);
        var result: ?*Object = null;
        try win.hresult(op.method(8, *const fn (*Object, *?*Object) callconv(.winapi) c.HRESULT)(op, &result));
        const document = result orelse return error.InvalidPdf;
        errdefer document.release();
        var count: u32 = 0;
        try win.hresult(document.method(7, *const fn (*Object, *u32) callconv(.winapi) c.HRESULT)(document, &count));
        if (count == 0) return error.EmptyPdf;
        return .{ .object = document, .count = count };
    }

    pub fn close(self: Document) void {
        self.object.release();
        RoUninitialize();
    }

    pub fn render(self: Document, a: A, index: u32, dpi: u32) !Rendered {
        var result: ?*Object = null;
        try win.hresult(self.object.method(6, *const fn (*Object, u32, *?*Object) callconv(.winapi) c.HRESULT)(self.object, index, &result));
        const page = result orelse return error.InvalidPdfPage;
        defer page.release();
        defer if (page.query(&closable_iid)) |closable| {
            _ = closable.method(6, *const fn (*Object) callconv(.winapi) c.HRESULT)(closable);
            closable.release();
        } else |_| {};

        var size: extern struct { width: f32, height: f32 } = undefined;
        try win.hresult(page.method(10, *const fn (*Object, *anyopaque) callconv(.winapi) c.HRESULT)(page, &size));
        const scale = @as(f32, @floatFromInt(dpi)) / 96;
        const width = @round(size.width * scale);
        const height = @round(size.height * scale);
        if (!(width >= 1 and height >= 1 and width * height <= image.max_pixels)) return error.InvalidPdfPageSize;
        const instance = try activate("Windows.Data.Pdf.PdfPageRenderOptions", null);
        defer instance.release();
        const options = try instance.query(&options_iid);
        defer options.release();
        const Dimension = *const fn (*Object, u32) callconv(.winapi) c.HRESULT;
        try win.hresult(options.method(9, Dimension)(options, @intFromFloat(width)));
        try win.hresult(options.method(11, Dimension)(options, @intFromFloat(height)));
        const output = try image.stream("");
        defer image.releaseStream(output);
        const random = try randomAccess(output);
        defer random.release();
        var operation: ?*Object = null;
        try win.hresult(page.method(7, *const fn (*Object, *Object, *Object, *?*Object) callconv(.winapi) c.HRESULT)(page, random, options, &operation));
        const op = operation orelse return error.PdfRenderFailed;
        defer op.release();
        try wait(op);
        try win.hresult(op.method(8, *const fn (*Object) callconv(.winapi) c.HRESULT)(op));
        return .{ .bytes = try image.readStream(a, output), .width = size.width * 0.75, .height = size.height * 0.75 };
    }
};

pub const Writer = struct {
    a: A,
    bytes: std.Io.Writer.Allocating,
    offsets: std.ArrayList(usize) = .empty,

    pub fn init(a: A) !Writer {
        var self: Writer = .{ .a = a, .bytes = .init(a) };
        errdefer self.deinit();
        try self.bytes.writer.writeAll("%PDF-1.4\n%\xe2\xe3\xcf\xd3\n");
        try self.offsets.append(a, 0);
        try self.object();
        try self.bytes.writer.writeAll("<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
        try self.offsets.append(a, 0); // The pages tree is written after its children.
        return self;
    }

    pub fn deinit(self: *Writer) void {
        self.bytes.deinit();
        self.offsets.deinit(self.a);
    }

    fn object(self: *Writer) !void {
        const index = self.offsets.items.len;
        try self.offsets.append(self.a, self.bytes.written().len);
        try self.bytes.writer.print("{d} 0 obj\n", .{index});
    }

    pub fn page(self: *Writer, png_or_jpeg: []const u8, width: u32, height: u32, points_w: f32, points_h: f32) !void {
        const w = &self.bytes.writer;
        const index = self.offsets.items.len;
        try self.object();
        try w.print("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {d:.4} {d:.4}] /Resources << /XObject << /Scan {d} 0 R >> >> /Contents {d} 0 R >>\nendobj\n", .{ points_w, points_h, index + 2, index + 1 });
        try self.object();
        var content_buffer: [256]u8 = undefined;
        const content = try std.fmt.bufPrint(&content_buffer, "q {d:.4} 0 0 {d:.4} 0 0 cm /Scan Do Q\n", .{ points_w, points_h });
        try w.print("<< /Length {d} >>\nstream\n{s}endstream\nendobj\n", .{ content.len, content });
        try self.object();
        try w.print("<< /Type /XObject /Subtype /Image /Width {d} /Height {d} ", .{ width, height });
        if (image.jpegInfo(png_or_jpeg)) |jpeg| {
            if (jpeg.components != 1 and jpeg.components != 3) return error.UnsupportedPdfImage;
            try w.print("/ColorSpace /Device{s} /BitsPerComponent 8 /Filter /DCTDecode /Length {d} >>\nstream\n", .{ if (jpeg.components == 1) "Gray" else "RGB", png_or_jpeg.len });
            try w.writeAll(png_or_jpeg);
        } else {
            if (!pdfPng(png_or_jpeg)) return error.UnsupportedPdfImage;
            const depth = png_or_jpeg[24];
            const colors: u8 = if (png_or_jpeg[25] == 0) 1 else 3;
            var chunks = PngChunks{ .remaining = png_or_jpeg[8..] };
            var length: usize = 0;
            while (chunks.next()) |data| length += data.len;
            if (length == 0) return error.InvalidPng;
            try w.print("/ColorSpace /Device{s} /BitsPerComponent {d} /Filter /FlateDecode /DecodeParms << /Predictor 15 /Colors {d} /BitsPerComponent {d} /Columns {d} >> /Length {d} >>\nstream\n", .{ if (colors == 1) "Gray" else "RGB", depth, colors, depth, width, length });
            chunks.remaining = png_or_jpeg[8..];
            while (chunks.next()) |data| try w.writeAll(data);
        }
        try w.writeAll("\nendstream\nendobj\n");
    }

    pub fn finish(self: *Writer) ![]const u8 {
        const w = &self.bytes.writer;
        self.offsets.items[2] = self.bytes.written().len;
        const count = self.offsets.items.len;
        try w.print("2 0 obj\n<< /Type /Pages /Count {d} /Kids [", .{(count - 3) / 3});
        var i: usize = 3;
        while (i < count) : (i += 3) try w.print("{d} 0 R ", .{i});
        try w.writeAll("] >>\nendobj\n");
        const xref = self.bytes.written().len;
        try w.print("xref\n0 {d}\n0000000000 65535 f \n", .{count});
        for (self.offsets.items[1..]) |offset| try w.print("{d:0>10} 00000 n \n", .{offset});
        try w.print("trailer\n<< /Size {d} /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{ count, xref });
        return self.bytes.written();
    }
};

pub fn pdfPng(bytes: []const u8) bool {
    if (bytes.len < 33 or !std.mem.startsWith(u8, bytes, image.png_signature)) return false;
    const depth = bytes[24];
    return bytes[28] == 0 and ((bytes[25] == 0 and (depth == 1 or depth == 2 or depth == 4 or depth == 8 or depth == 16)) or
        (bytes[25] == 2 and (depth == 8 or depth == 16)));
}

const PngChunks = struct {
    remaining: []const u8,
    fn next(self: *PngChunks) ?[]const u8 {
        while (self.remaining.len >= 12) {
            const length = std.mem.readInt(u32, self.remaining[0..4], .big);
            if (length > self.remaining.len - 12) return null;
            const kind = self.remaining[4..8];
            const data = self.remaining[8..][0..length];
            self.remaining = self.remaining[@as(usize, length) + 12 ..];
            if (win.eql(u8, kind, "IDAT")) return data;
            if (win.eql(u8, kind, "IEND")) return null;
        }
        return null;
    }
};
