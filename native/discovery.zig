const std = @import("std");
const win = @import("windows.zig");
const c = win.c;
const heap = win.heap;

pub const found_message = c.WM_APP + 1;
const browse_message = c.WM_APP + 2;
pub const Found = struct {
    arena: std.heap.ArenaAllocator,
    generation: usize,
    name: []const u8,
    url: []const u8,

    pub fn destroy(self: *Found) void {
        self.arena.deinit();
        heap.destroy(self);
    }
};
const Query = struct {
    generation: usize,
    name: [:0]u16,
    token: usize = 0,
    cancel: c.DNS_SERVICE_CANCEL = .{ .reserved = null },
};
var target: c.HWND = null;
var generation: usize = 0;
var resolve_serial: u32 = 0;
var cancel_handles: [2]c.DNS_SERVICE_CANCEL = @splat(.{ .reserved = null });
var pending: std.ArrayList(*Query) = .empty;
const services = .{ win.wide("_uscan._tcp.local"), win.wide("_uscans._tcp.local") };
// The translated SDK treats DNS_RECORDW as opaque because of C bitfields.
// PTR data is the first field in the payload union.
const PtrRecord = extern struct {
    next: ?*const PtrRecord,
    owner: ?[*:0]const u16,
    kind: u16,
    length: u16,
    flags: u32,
    ttl: u32,
    reserved: u32,
    host: ?[*:0]const u16,
};

pub fn start(window: c.HWND) void {
    stop();
    if (target == null) target = window;
    inline for (services, &cancel_handles) |service, *cancel| {
        var request = std.mem.zeroes(c.DNS_SERVICE_BROWSE_REQUEST);
        request.Version = 1;
        request.QueryName = service.ptr;
        request.unnamed_0.pBrowseCallback = browseCallback;
        request.pQueryContext = @ptrFromInt(generation);
        _ = c.DnsServiceBrowse(&request, cancel);
    }
}

pub fn stop() void {
    generation += 1;
    for (&cancel_handles) |*cancel| {
        if (cancel.reserved != null) _ = c.DnsServiceBrowseCancel(cancel);
        cancel.* = .{ .reserved = null };
    }
    for (pending.items) |query| {
        if (query.cancel.reserved != null) _ = c.DnsServiceResolveCancel(&query.cancel);
    }
}

fn browseCallback(status: u32, context: ?*anyopaque, records: c.PDNS_RECORD) callconv(.c) void {
    defer if (records != null) c.DnsFree(@ptrCast(records), c.DnsFreeRecordList);
    if (status != 0) return;
    var record: ?*const PtrRecord = @ptrCast(@alignCast(records));
    while (record) |rr| : (record = rr.next) {
        if (rr.kind != c.DNS_TYPE_PTR or rr.ttl == 0) continue;
        const host = rr.host orelse continue;
        const query = heap.create(Query) catch continue;
        const name = heap.dupeSentinel(u16, win.zlen(host), 0) catch {
            heap.destroy(query);
            continue;
        };
        query.* = .{ .name = name, .generation = @intFromPtr(context) };
        if (c.PostMessageW(target, browse_message, 0, @bitCast(@intFromPtr(query))) == 0) freeQuery(query);
    }
}

fn freeQuery(query: *Query) void {
    heap.free(query.name);
    heap.destroy(query);
}

pub fn handle(message: u32, wparam: c.WPARAM, lparam: c.LPARAM) bool {
    if (message != browse_message) return false;
    if (wparam == 1) {
        const token: usize = @bitCast(lparam);
        for (pending.items, 0..) |query, index| {
            if (query.token != token) continue;
            freeQuery(pending.swapRemove(index));
            break;
        }
        return true;
    }
    const query: *Query = @ptrFromInt(@as(usize, @bitCast(lparam)));
    if (query.generation != generation or pending.items.len >= 64) {
        freeQuery(query);
        return true;
    }
    for (pending.items) |existing| {
        if (existing.generation == generation and win.eql(u16, existing.name, query.name)) {
            freeQuery(query);
            return true;
        }
    }
    pending.append(heap, query) catch {
        freeQuery(query);
        return true;
    };
    var request = std.mem.zeroes(c.DNS_SERVICE_RESOLVE_REQUEST);
    request.Version = 1;
    request.QueryName = query.name.ptr;
    resolve_serial +%= 1;
    query.token = (query.generation << 32) | resolve_serial;
    request.pQueryContext = @ptrFromInt(query.token);
    request.pResolveCompletionCallback = resolveCallback;
    if (c.DnsServiceResolve(&request, &query.cancel) != c.DNS_REQUEST_PENDING) {
        _ = pending.pop();
        freeQuery(query);
    }
    return true;
}

fn resolveCallback(status: u32, context: ?*anyopaque, instance: [*c]c.DNS_SERVICE_INSTANCE) callconv(.c) void {
    defer if (instance != null) c.DnsServiceFreeInstance(instance);
    const token = @intFromPtr(context orelse return);
    defer _ = c.PostMessageW(target, browse_message, 1, @bitCast(token));
    if (status != 0 or instance == null) return;
    postFound(token >> 32, instance.*) catch {};
}

fn postFound(found_generation: usize, instance: c.DNS_SERVICE_INSTANCE) !void {
    const found = try heap.create(Found);
    errdefer heap.destroy(found);
    found.* = .{ .arena = .init(heap), .generation = found_generation, .name = "", .url = "" };
    errdefer found.arena.deinit();
    const a = found.arena.allocator();
    if (instance.pszInstanceName == null) return error.InvalidServiceName;
    const name = try win.utf8(a, @ptrCast(instance.pszInstanceName));
    const suffix = win.findAsciiIgnoreCase(name, "._uscan") orelse return error.InvalidServiceName;
    found.name = name[0..suffix];
    const secure = instance.wPort == 443 or std.ascii.startsWithIgnoreCase(name[suffix..], "._uscans.");
    var address: [64]u16 = undefined;
    const host = if (instance.ip4Address != null) blk: {
        if (c.InetNtopW(c.AF_INET, instance.ip4Address, &address, address.len) == null) return error.InvalidServiceAddress;
        break :blk try win.utf8(a, @ptrCast(&address));
    } else if (instance.ip6Address != null) blk: {
        if (c.InetNtopW(c.AF_INET6, instance.ip6Address, &address, address.len) == null) return error.InvalidServiceAddress;
        const ip = try win.utf8(a, @ptrCast(&address));
        break :blk if (std.ascii.startsWithIgnoreCase(ip, "fe80:") and instance.dwInterfaceIndex != 0)
            try std.fmt.allocPrint(a, "[{s}%{d}]", .{ ip, instance.dwInterfaceIndex })
        else
            try std.fmt.allocPrint(a, "[{s}]", .{ip});
    } else if (instance.pszHostName != null)
        std.mem.trimEnd(u8, try win.utf8(a, @ptrCast(instance.pszHostName)), ".")
    else
        return error.MissingServiceAddress;
    var path: []const u8 = "";
    for (0..instance.dwPropertyCount) |i| {
        if (instance.keys[i] == null or instance.values[i] == null) continue;
        const key = try win.utf8(a, @ptrCast(instance.keys[i]));
        if (std.ascii.eqlIgnoreCase(key, "rs")) {
            const value = std.mem.trim(u8, try win.utf8(a, @ptrCast(instance.values[i])), "/");
            if (value.len > 0) path = try std.fmt.allocPrint(a, "/{s}", .{value});
            break;
        }
    }
    found.url = try std.fmt.allocPrint(a, "{s}://{s}:{d}{s}", .{ if (secure) "https" else "http", host, instance.wPort, path });
    if (c.PostMessageW(target, found_message, 0, @bitCast(@intFromPtr(found))) == 0) return error.WindowClosed;
}

pub fn current(found: Found) bool {
    return generation == found.generation;
}
