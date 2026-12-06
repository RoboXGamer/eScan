const std = @import("std");
const win = @import("windows.zig");
const c = win.c;
const image = @import("image.zig");
const heap = win.heap;
const Image = image.Image;

const Graphics = opaque {};
const Brush = opaque {};
const Pen = opaque {};
const Path = opaque {};
const FontFamily = opaque {};
const Font = opaque {};
const StringFormat = opaque {};

const RectF = extern struct { x: f32, y: f32, w: f32, h: f32 };
const GpStatus = i32;

extern "gdiplus" fn GdipCreateFromHDC(c.HDC, *?*Graphics) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipDeleteGraphics(*Graphics) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipSetSmoothingMode(*Graphics, i32) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipSetTextRenderingHint(*Graphics, i32) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipSetInterpolationMode(*Graphics, i32) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipSetPixelOffsetMode(*Graphics, i32) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipSetClipRect(*Graphics, f32, f32, f32, f32, i32) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipResetClip(*Graphics) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipCreateSolidFill(u32, *?*Brush) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipDeleteBrush(*Brush) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipSetSolidFillColor(*Brush, u32) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipFillRectangle(*Graphics, *Brush, f32, f32, f32, f32) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipFillPath(*Graphics, *Brush, *Path) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipDrawPath(*Graphics, *Pen, *Path) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipDrawLine(*Graphics, *Pen, f32, f32, f32, f32) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipDrawRectangle(*Graphics, *Pen, f32, f32, f32, f32) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipCreatePen1(u32, f32, i32, *?*Pen) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipDeletePen(*Pen) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipSetPenLineJoin(*Pen, i32) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipSetPenColor(*Pen, u32) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipSetPenWidth(*Pen, f32) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipCreatePath(i32, *?*Path) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipDeletePath(*Path) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipAddPathArc(*Path, f32, f32, f32, f32, f32, f32) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipStartPathFigure(*Path) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipClosePathFigure(*Path) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipCreateFontFamilyFromName([*:0]const u16, ?*anyopaque, *?*FontFamily) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipDeleteFontFamily(*FontFamily) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipCreateFont(*FontFamily, f32, i32, i32, *?*Font) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipDeleteFont(*Font) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipDrawString(*Graphics, [*]const u16, i32, *Font, *const RectF, *StringFormat, *Brush) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipMeasureString(*Graphics, [*]const u16, i32, *Font, *const RectF, *StringFormat, *RectF, ?*i32, ?*i32) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipCreateStringFormat(u32, u16, *?*StringFormat) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipDeleteStringFormat(*StringFormat) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipSetStringFormatAlign(*StringFormat, i32) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipSetStringFormatLineAlign(*StringFormat, i32) callconv(.winapi) GpStatus;
extern "gdiplus" fn GdipSetStringFormatTrimming(*StringFormat, i32) callconv(.winapi) GpStatus;

pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    pub fn right(self: Rect) f32 {
        return self.x + self.w;
    }
    pub fn bottom(self: Rect) f32 {
        return self.y + self.h;
    }
    pub fn contains(self: Rect, px: f32, py: f32) bool {
        return px >= self.x and py >= self.y and px < self.right() and py < self.bottom();
    }
    pub fn inset(self: Rect, dx: f32, dy: f32) Rect {
        return .{ .x = self.x + dx, .y = self.y + dy, .w = @max(0, self.w - 2 * dx), .h = @max(0, self.h - 2 * dy) };
    }
};

pub const Style = enum { body, title, section, muted, primary, small, page, dialog, plus };
pub const Align = enum { left, center, right };
pub const Valign = enum { top, middle, bottom };

var scale: f32 = 1;
var fonts: [9]?*Font = @splat(null);
var formats: [3][3]?*StringFormat = @splat(@splat(null));
var wrap_format: ?*StringFormat = null;
var brush: ?*Brush = null;
var pen: ?*Pen = null;
var scratch: std.heap.ArenaAllocator = .init(heap);
const no_wrap: u32 = 0x1000;

pub fn init(value: f32) void {
    deinit();
    scale = value;
    const family = blk: {
        var optional: ?*FontFamily = null;
        if (GdipCreateFontFamilyFromName(win.wide("Segoe UI").ptr, null, &optional) != 0) return;
        break :blk optional orelse return;
    };
    defer _ = GdipDeleteFontFamily(family);
    const sizes = [_]f32{ 14, 22, 14, 12, 16, 12, 14, 18, 24 };
    const weights = [_]i32{ 0, 1, 1, 0, 1, 0, 0, 1, 1 };
    for (&fonts, sizes, weights) |*font, size, weight| {
        var optional: ?*Font = null;
        if (GdipCreateFont(family, size * scale, weight, 2, &optional) == 0) font.* = optional;
    }
    for (&formats, 0..) |*row, alignment| {
        for (row, 0..) |*format, vertical| {
            var optional: ?*StringFormat = null;
            if (GdipCreateStringFormat(no_wrap, 0, &optional) != 0) continue;
            const value_format = optional orelse continue;
            _ = GdipSetStringFormatAlign(value_format, @intCast(alignment));
            _ = GdipSetStringFormatLineAlign(value_format, @intCast(vertical));
            _ = GdipSetStringFormatTrimming(value_format, 3);
            format.* = value_format;
        }
    }
    if (brush == null) _ = GdipCreateSolidFill(0, &brush);
    if (pen == null) {
        _ = GdipCreatePen1(0, 1, 2, &pen);
        _ = GdipSetPenLineJoin(pen.?, 2);
    }
    var wrapped: ?*StringFormat = null;
    if (GdipCreateStringFormat(0, 0, &wrapped) == 0) {
        _ = GdipSetStringFormatAlign(wrapped.?, 0);
        _ = GdipSetStringFormatLineAlign(wrapped.?, 0);
        _ = GdipSetStringFormatTrimming(wrapped.?, 0);
        wrap_format = wrapped;
    }
}

pub fn deinit() void {
    for (&fonts) |*font| {
        if (font.*) |value| _ = GdipDeleteFont(value);
        font.* = null;
    }
    for (&formats) |*row| {
        for (row) |*format| {
            if (format.*) |value| _ = GdipDeleteStringFormat(value);
            format.* = null;
        }
    }
    if (wrap_format) |value| _ = GdipDeleteStringFormat(value);
    wrap_format = null;
    if (brush) |value| _ = GdipDeleteBrush(value);
    brush = null;
    if (pen) |value| _ = GdipDeletePen(value);
    pen = null;
}

pub const Canvas = struct {
    graphics: *Graphics,
    hdc: c.HDC,

    pub fn begin(hdc: c.HDC) ?Canvas {
        var optional: ?*Graphics = null;
        if (GdipCreateFromHDC(hdc, &optional) != 0) return null;
        const graphics = optional orelse return null;
        _ = GdipSetSmoothingMode(graphics, 4);
        _ = GdipSetTextRenderingHint(graphics, 5);
        _ = GdipSetInterpolationMode(graphics, 7);
        _ = GdipSetPixelOffsetMode(graphics, 4);
        return .{ .graphics = graphics, .hdc = hdc };
    }

    pub fn end(self: Canvas) void {
        _ = GdipDeleteGraphics(self.graphics);
        _ = scratch.reset(.retain_capacity);
    }

    pub fn clear(self: Canvas, color: u32) void {
        fillRect(self.graphics, .{ .x = 0, .y = 0, .w = 10000 * scale, .h = 10000 * scale }, color);
    }

    pub fn fill(self: Canvas, rect: Rect, color: u32) void {
        fillRect(self.graphics, rect, color);
    }

    pub fn round(self: Canvas, rect: Rect, radius: f32, color: u32) void {
        if (radius <= 0.5) return self.fill(rect, color);
        const path = roundedPath(rect, radius * scale) orelse return;
        defer _ = GdipDeletePath(path);
        _ = GdipFillPath(self.graphics, setBrush(color) orelse return, path);
    }

    pub fn outline(self: Canvas, rect: Rect, radius: f32, color: u32, width: f32) void {
        const value = setPen(color, width) orelse return;
        if (radius <= 0.5) {
            _ = GdipDrawRectangle(self.graphics, value, rect.x, rect.y, rect.w, rect.h);
            return;
        }
        const path = roundedPath(rect, radius * scale) orelse return;
        defer _ = GdipDeletePath(path);
        _ = GdipDrawPath(self.graphics, value, path);
    }

    pub fn border(self: Canvas, rect: Rect, color: u32, width: f32) void {
        self.outline(rect, 0, color, width);
    }

    pub fn line(self: Canvas, x1: f32, y1: f32, x2: f32, y2: f32, color: u32, width: f32) void {
        _ = GdipDrawLine(self.graphics, setPen(color, width) orelse return, x1, y1, x2, y2);
    }

    pub fn clip(self: Canvas, rect: Rect) void {
        _ = GdipSetClipRect(self.graphics, rect.x, rect.y, rect.w, rect.h, 1);
    }

    pub fn unclip(self: Canvas) void {
        _ = GdipResetClip(self.graphics);
    }

    pub fn text(self: Canvas, rect: Rect, value: []const u8, style: Style, color: u32, horizontal: Align, vertical: Valign) void {
        if (value.len == 0) return;
        const font = fonts[@backingInt(style)] orelse return;
        const format = formats[@backingInt(horizontal)][@backingInt(vertical)] orelse return;
        const encoded = win.utf16(scratch.allocator(), value) catch return;

        const area = RectF{ .x = rect.x, .y = rect.y, .w = @max(rect.w, 1), .h = @max(rect.h, 1) };
        _ = GdipDrawString(self.graphics, encoded.ptr, @intCast(encoded.len), font, &area, format, setBrush(color) orelse return);
    }

    pub fn textWidth(self: Canvas, value: []const u8, style: Style) f32 {
        const font = fonts[@backingInt(style)] orelse return 0;
        const format = formats[0][1] orelse return 0;
        const encoded = win.utf16(scratch.allocator(), value) catch return 0;

        const bounds = RectF{ .x = 0, .y = 0, .w = 10000 * scale, .h = 1000 * scale };
        var measured: RectF = undefined;
        if (GdipMeasureString(self.graphics, encoded.ptr, @intCast(encoded.len), font, &bounds, format, &measured, null, null) != 0) return 0;
        return @max(measured.w, 0);
    }

    pub fn wrappedHeight(self: Canvas, value: []const u8, style: Style, width: f32) f32 {
        const font = fonts[@backingInt(style)] orelse return 0;
        const format = wrap_format orelse return 0;
        const encoded = win.utf16(scratch.allocator(), value) catch return 0;

        const bounds = RectF{ .x = 0, .y = 0, .w = @max(width, 1), .h = 100000 * scale };
        var measured: RectF = undefined;
        if (GdipMeasureString(self.graphics, encoded.ptr, @intCast(encoded.len), font, &bounds, format, &measured, null, null) != 0) return 0;
        return @max(measured.h, 0);
    }

    pub fn textWrapped(self: Canvas, rect: Rect, value: []const u8, style: Style, color: u32, offset: f32) void {
        if (value.len == 0) return;
        const font = fonts[@backingInt(style)] orelse return;
        const format = wrap_format orelse return;
        const encoded = win.utf16(scratch.allocator(), value) catch return;

        const area = RectF{ .x = rect.x, .y = rect.y - offset, .w = @max(rect.w, 1), .h = 100000 * scale };
        _ = GdipDrawString(self.graphics, encoded.ptr, @intCast(encoded.len), font, &area, format, setBrush(color) orelse return);
    }

    pub fn drawImage(self: Canvas, value: Image, rect: Rect, edge: f32) void {
        value.draw(self.hdc, @intFromFloat(rect.x), @intFromFloat(rect.y), @intFromFloat(rect.w), @intFromFloat(rect.h), edge);
    }
};

fn fillRect(graphics: *Graphics, rect: Rect, color: u32) void {
    _ = GdipFillRectangle(graphics, setBrush(color) orelse return, rect.x, rect.y, rect.w, rect.h);
}

fn setBrush(color: u32) ?*Brush {
    const value = brush orelse return null;
    _ = GdipSetSolidFillColor(value, color);
    return value;
}

fn setPen(color: u32, width: f32) ?*Pen {
    const value = pen orelse return null;
    _ = GdipSetPenColor(value, color);
    _ = GdipSetPenWidth(value, width * scale);
    return value;
}

fn roundedPath(rect: Rect, radius: f32) ?*Path {
    if (rect.w <= 0 or rect.h <= 0) return null;
    var optional: ?*Path = null;
    if (GdipCreatePath(0, &optional) != 0) return null;
    const path = optional orelse return null;
    const r = @min(radius, @min(rect.w, rect.h) / 2);
    if (r <= 0.5) {
        _ = GdipDeletePath(path);
        return null;
    }
    const d = r * 2;
    _ = GdipStartPathFigure(path);
    _ = GdipAddPathArc(path, rect.x, rect.y, d, d, 180, 90);
    _ = GdipAddPathArc(path, rect.right() - d, rect.y, d, d, 270, 90);
    _ = GdipAddPathArc(path, rect.right() - d, rect.bottom() - d, d, d, 0, 90);
    _ = GdipAddPathArc(path, rect.x, rect.bottom() - d, d, d, 90, 90);
    _ = GdipClosePathFigure(path);
    return path;
}
