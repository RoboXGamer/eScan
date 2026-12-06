const std = @import("std");

pub const c = @import("win32");

pub const heap = std.heap.page_allocator;
pub const wide = std.unicode.utf8ToUtf16LeStringLiteral;
pub const zlen = std.mem.span;
pub const eql = std.mem.eql;

pub fn findAsciiIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len > haystack.len) return null;
    for (0..haystack.len - needle.len + 1) |i| {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return i;
    }
    return null;
}

pub fn utf8(a: std.mem.Allocator, value: [*:0]const u16) ![]u8 {
    return std.unicode.utf16LeToUtf8Alloc(a, zlen(value));
}

pub fn utf16(a: std.mem.Allocator, value: []const u8) ![:0]u16 {
    return std.unicode.utf8ToUtf16LeAllocZ(a, value);
}

pub fn hresult(value: c.HRESULT) !void {
    if (value < 0) return error.WindowsComponentFailed;
}

pub const Bytes = std.ArrayList(u8);

pub fn writeFile(path: [:0]const u16, bytes: []const u8) !void {
    const file = c.CreateFileW(path.ptr, c.GENERIC_WRITE, 0, null, c.CREATE_ALWAYS, c.FILE_ATTRIBUTE_NORMAL, null);
    if (file == c.INVALID_HANDLE_VALUE) return error.CannotOpenOutput;
    defer _ = c.CloseHandle(file);
    var remaining = bytes;
    while (remaining.len > 0) {
        var written: u32 = 0;
        const count: u32 = @intCast(@min(remaining.len, 1 << 24));
        if (c.WriteFile(file, remaining.ptr, count, &written, null) == 0 or written == 0) return error.CannotWriteOutput;
        remaining = remaining[written..];
    }
}
