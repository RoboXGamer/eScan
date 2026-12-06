const std = @import("std");
const win = @import("windows.zig");
const escl = @import("escl.zig");
const image = @import("image.zig");
const pdf = @import("pdf.zig");
const discovery = @import("discovery.zig");
const ui = @import("ui.zig");
const c = win.c;
const heap = win.heap;
const wide = win.wide;
const A = std.mem.Allocator;

const app_title = "eScan 0.1.0-alpha.2 — eSCL Scanner";
const version = "0.1.0-alpha.2";

const untitled = "Choose a scanner";
const complete_message = c.WM_APP + 3;
const progress_message = c.WM_APP + 4;
const partial_message = c.WM_APP + 5;
const automation_message = c.WM_APP + 20;
const wm_copydata = 0x004a;
const wm_dpichanged = 0x02e0;
const wm_mouseleave = 0x02a3;

const Color = struct {
    const background: u32 = 0xff0d1a33;
    const header: u32 = 0xff14233d;
    const sidebar: u32 = 0xff16253f;
    const line: u32 = 0xff293a56;
    const green: u32 = 0xffcff3a4;
    const text: u32 = 0xfff5f7fb;
    const muted: u32 = 0xff9daec4;
    const field: u32 = 0xff22324c;
    const field_border: u32 = 0xff53617a;
    const field_hover: u32 = 0xffa7bad1;
    const field_focus: u32 = 0xffb7e88c;
    const button_hover: u32 = 0xff30435f;
    const disabled_text: u32 = 0xff758399;
    const disabled: u32 = 0xff1b2940;
    const disabled_border: u32 = 0xff34445a;
    const primary: u32 = 0xffcdf3a1;
    const primary_hover: u32 = 0xffdcffb5;
    const primary_text: u32 = 0xff102039;
    const primary_disabled: u32 = 0xff526b54;
    const primary_disabled_text: u32 = 0xffa2b3a3;
    const ghost: u32 = 0xffa5b4c8;
    const progress: u32 = 0xff30415b;
    const list: u32 = 0xff101f38;
    const list_border: u32 = 0xff34445d;
    const selected: u32 = 0xff304660;
    const card_hover: u32 = 0xff3a5068;
    const scan: u32 = 0xff8caeff;
    const status: u32 = 0xff30425d;
    const status_border: u32 = 0xff526580;
    const chevron: u32 = 0xffb6c8dd;
    const info: u32 = 0xff101f38;
};

const Job = enum { capabilities, scan, save };
const Output = enum { pdf, png, jpeg };
const Overlay = enum { none, scanners, info };

const Kind = enum {
    none,
    scanner,
    area,
    color,
    dpi,
    scan,
    save,
    add_page,
    new_doc,
    previous,
    next,
    dialog_close,
    dialog_add,
    dialog_refresh,
    dialog_retry,
    dialog_info,
    dialog_details,
    dialog_input,
    dialog_card,
    drop_item,
    info_close,
};

const Target = struct {
    kind: Kind = .none,
    index: usize = 0,

    fn is(self: Target, kind: Kind) bool {
        return self.kind == kind;
    }
};

fn same(a: Target, b: Target) bool {
    return a.kind == b.kind and a.index == b.index;
}

const Scanner = struct {
    name: []const u8,
    address: []const u8,
    host: []const u8,
    secure: bool,

    fn free(self: Scanner) void {
        heap.free(self.name);
        heap.free(self.address);
        heap.free(self.host);
    }
};

const Page = struct {
    data: []const u8,
    preview: image.Image,
    area: escl.Area,
    mode: escl.Mode,
    dpi: u32,

    fn free(self: Page) void {
        self.preview.close();
        heap.free(self.data);
    }
};

const Partial = struct { preview: image.Image, edge: f32 };

const Task = struct {
    arena: std.heap.ArenaAllocator = .init(heap),
    job: Job,
    failure: ?anyerror = null,
    detail: []const u8 = "",
    name: []const u8 = "",
    url: escl.Url = undefined,
    caps: escl.Capabilities = .{},
    xml: []const u8 = "",
    generation: usize = 0,
    area: escl.Area = undefined,
    mode: escl.Mode = .RGB24,
    dpi: u32 = 300,
    append: bool = false,
    page: ?Page = null,
    pages: []const Page = &.{},
    output: Output = .pdf,
    filename: []const u8 = "",

    fn create(job: Job) !*Task {
        const task = try heap.create(Task);
        task.* = .{ .job = job };
        return task;
    }

    fn destroy(self: *Task) void {
        if (self.page) |page| page.free();
        self.arena.deinit();
        heap.destroy(self);
    }
};

var window: c.HWND = null;
var instance: c.HINSTANCE = null;
var dpi_scale: f32 = 1;
var client_width: i32 = 1080;
var client_height: i32 = 720;
var hover: Target = .{};
var pressed: Target = .{};
var tracking_mouse = false;
var open_dropdown: ?Kind = null;
var dropdown_hover: usize = 0;
var overlay: Overlay = .none;
var overlay_scroll: f32 = 0;
var info_scroll: f32 = 0;
var info_max_scroll: f32 = 0;
var info_title_buf: [64]u8 = undefined;
var info_title_len: usize = 0;
var info: std.ArrayList(u8) = .empty;
var manual: [2048]u8 = undefined;
var manual_len: usize = 0;
var manual_focus = false;
var manual_caret: usize = 0;
var manual_high_surrogate: u16 = 0;
var toast: [512]u8 = undefined;
var toast_len: usize = 0;
var toast_until: u64 = 0;
var reveal: f32 = 1;
var phase: f32 = 0;

var scanners: std.ArrayList(Scanner) = .empty;
var selected: ?usize = null;
var areas: [5]escl.Area = undefined;
var area_labels: [5][]const u8 = undefined;
var area_count: usize = 0;
var modes: [3]escl.Mode = undefined;
var mode_count: usize = 0;
var selected_area: usize = 0;
var selected_mode: usize = 0;
var selected_dpi: usize = 0;
var caps_task: ?*Task = null;
var capability_generation: usize = 0;
var loading = false;
var busy: ?Job = null;
var pending_reload = false;
var pages: std.ArrayList(Page) = .empty;
var page_index: usize = 0;
var saved = true;
var log: win.Bytes = .empty;
var partial: ?*Partial = null;
var scan_area: escl.Area = .{ .width = 2481, .height = 3508 };

extern "user32" fn GetDpiForWindow(c.HWND) u32;
extern "user32" fn GetDpiForSystem() u32;
extern "user32" fn AdjustWindowRectExForDpi(*c.RECT, u32, c.BOOL, u32, u32) c.BOOL;
extern "user32" fn SetProcessDPIAware() callconv(.winapi) c.BOOL;
extern "shcore" fn SetProcessDpiAwareness(i32) callconv(.winapi) c.HRESULT;
extern "user32" fn ScreenToClient(c.HWND, *c.POINT) callconv(.winapi) c.BOOL;
extern "user32" fn GetCursorPos(*c.POINT) callconv(.winapi) c.BOOL;

const CopyData = extern struct {
    data: usize,
    count: u32,
    pointer: [*]u8,
};

fn px(value: f32) f32 {
    return value * dpi_scale;
}

fn rect(x: f32, y: f32, width: f32, height: f32) ui.Rect {
    return .{ .x = x, .y = y, .w = width, .h = height };
}

fn invalidate() void {
    _ = c.InvalidateRect(window, null, 0);
}

fn selectedName() []const u8 {
    if (selected) |index| return scanners.items[index].name;
    return untitled;
}

fn dpiItems() []const u32 {
    if (mode_count == 0) return &.{};
    if (caps_task) |task| return task.caps.resolutions[@backingInt(modes[selected_mode])].items;
    return &.{};
}

fn canScan() bool {
    return busy == null and caps_task != null and mode_count > 0 and dpiItems().len > 0;
}

fn setToast(value: []const u8, auto_hide: bool) void {
    const count = @min(value.len, toast.len);
    @memcpy(toast[0..count], value[0..count]);
    toast_len = count;
    toast_until = if (auto_hide) c.GetTickCount64() + 5000 else 0;
    ensureTimer();
    invalidate();
}

fn setReady(value: []const u8) void {
    setToast(value, true);
}

fn record(value: []const u8) void {
    if (log.items.len > 128 * 1024) log.clearRetainingCapacity();
    log.appendSlice(heap, value) catch return;
    log.appendSlice(heap, "\r\n") catch {};
}

fn message(title: [:0]const u16, value: []const u8, flags: u32) c_int {
    const caption = win.utf16(heap, value) catch return 0;
    defer heap.free(caption);
    return c.MessageBoxW(window, caption.ptr, title.ptr, flags);
}

fn ensureTimer() void {
    const active = busy != null or reveal < 1 or manual_focus or toast_until != 0;
    if (active) {
        _ = c.SetTimer(window, 1, 16, null);
    } else {
        _ = c.KillTimer(window, 1);
    }
}

fn tick() void {
    if (busy != null) phase = @mod(phase + 0.012, 1);
    if (busy != .scan and reveal < 1) reveal = @min(1, reveal + 0.035);
    if (toast_until != 0 and c.GetTickCount64() >= toast_until) {
        toast_len = 0;
        toast_until = 0;
    }
    invalidate();
    if (busy == null and reveal >= 1 and !manual_focus and toast_until == 0) _ = c.KillTimer(window, 1);
}

const Layout = struct {
    header: ui.Rect,
    sidebar: ui.Rect,
    canvas: ui.Rect,
    title: ui.Rect,
    scanner: ui.Rect,
    label_area: ui.Rect,
    area: ui.Rect,
    label_color: ui.Rect,
    color: ui.Rect,
    label_dpi: ui.Rect,
    dpi: ui.Rect,
    progress: ui.Rect,
    ghost: ui.Rect,
    scan: ui.Rect,
    save: ui.Rect,
    plus: ui.Rect,
    nav: ui.Rect,
    previous: ui.Rect,
    page_label: ui.Rect,
    next: ui.Rect,
    dialog: ui.Rect,
    dialog_title: ui.Rect,
    dialog_close: ui.Rect,
    dialog_list: ui.Rect,
    dialog_input: ui.Rect,
    dialog_add: ui.Rect,
    dialog_refresh: ui.Rect,
    dialog_retry: ui.Rect,
    dialog_info: ui.Rect,
    dialog_details: ui.Rect,
    info_panel: ui.Rect,
    info_box: ui.Rect,
    info_close: ui.Rect,
    dropdown: ui.Rect,
    page: ui.Rect,
    item_height: f32,
};

fn makeLayout() Layout {
    const header_height = px(49);
    const sidebar_width = px(300);
    const pad = px(24);
    const content_x = @as(f32, @floatFromInt(client_width)) - sidebar_width + pad;
    const content_width = sidebar_width - 2 * pad;
    var result: Layout = undefined;
    result.header = rect(0, 0, @floatFromInt(client_width), header_height);
    result.sidebar = rect(@as(f32, @floatFromInt(client_width)) - sidebar_width, header_height, sidebar_width, @as(f32, @floatFromInt(client_height)) - header_height);
    result.canvas = rect(px(8), header_height + px(6), @as(f32, @floatFromInt(client_width)) - sidebar_width - px(16), @as(f32, @floatFromInt(client_height)) - header_height - px(12));
    result.title = rect(px(18), 0, px(70), header_height);
    const name = selectedName();
    const want = px(7.2) * @as(f32, @floatFromInt(name.len)) + px(52);
    const available = @max(px(80), @as(f32, @floatFromInt(client_width)) - sidebar_width - px(150));
    result.scanner = rect(px(18 + 70 + 20), @divTrunc(header_height - px(32), 2), @min(want, available), px(32));

    var y = header_height + px(28);
    result.label_area = rect(content_x, y, content_width, px(20));
    y += px(30);
    result.area = rect(content_x, y, content_width, px(42));
    y += px(42 + 26);
    result.label_color = rect(content_x, y, content_width, px(20));
    y += px(30);
    result.color = rect(content_x, y, content_width, px(42));
    y += px(42 + 26);
    result.label_dpi = rect(content_x, y, content_width, px(20));
    y += px(30);
    result.dpi = rect(content_x, y, content_width, px(42));

    const bottom = @as(f32, @floatFromInt(client_height)) - px(24);
    const height = px(48);
    const has_document = pages.items.len > 0;
    result.ghost = .{};
    result.scan = .{};
    result.save = .{};
    result.plus = .{};
    if (has_document) {
        result.save = rect(content_x, bottom - height, content_width - px(60), height);
        result.plus = rect(content_x + content_width - px(50), bottom - height, px(50), height);
        result.ghost = rect(content_x, bottom - height - px(40), content_width, px(30));
    } else {
        result.scan = rect(content_x, bottom - height, content_width, height);
    }
    result.progress = rect(content_x, (if (has_document) result.ghost.y else result.scan.y) - px(15), content_width, px(5));

    const nav_height = px(38);
    result.canvas.h = @max(px(60), result.canvas.h - nav_height);
    result.nav = rect(result.canvas.x, result.canvas.bottom(), result.canvas.w, nav_height);
    const center = result.canvas.x + result.canvas.w / 2;
    result.previous = rect(center - px(84), result.nav.y + px(5), px(36), px(28));
    result.page_label = rect(center - px(45), result.nav.y + px(5), px(90), px(28));
    result.next = rect(center + px(48), result.nav.y + px(5), px(36), px(28));

    const page_ratio = pageAspect();
    const max_width = @max(px(1), result.canvas.w - px(16));
    const max_height = @max(px(1), result.canvas.h - px(16));
    var page_width = @min(max_width, max_height * page_ratio);
    var page_height = page_width / page_ratio;
    if (page_height > max_height) {
        page_height = max_height;
        page_width = page_height * page_ratio;
    }
    result.page = rect(result.canvas.x + (result.canvas.w - page_width) / 2, result.canvas.y + (result.canvas.h - page_height) / 2, page_width, page_height);

    const panel_width = @min(px(480), @as(f32, @floatFromInt(client_width)) - px(40));
    const panel_height = @min(px(480), @as(f32, @floatFromInt(client_height)) - px(40));
    result.dialog = rect((@as(f32, @floatFromInt(client_width)) - panel_width) / 2, (@as(f32, @floatFromInt(client_height)) - panel_height) / 2, panel_width, panel_height);
    const dialog_pad = px(20);
    result.dialog_title = rect(result.dialog.x + dialog_pad, result.dialog.y + px(14), result.dialog.w - 2 * dialog_pad - px(30), px(28));
    result.dialog_close = rect(result.dialog.right() - dialog_pad - px(24), result.dialog.y + px(14), px(24), px(24));
    result.dialog_list = rect(result.dialog.x + dialog_pad, result.dialog.y + px(94), result.dialog.w - 2 * dialog_pad, @max(px(60), result.dialog.h - px(94 + 20 + 42 + 10 + 32 + 20)));
    result.dialog_input = rect(result.dialog.x + dialog_pad, result.dialog_list.bottom() + px(10), result.dialog.w - 2 * dialog_pad - px(72), px(42));
    result.dialog_add = rect(result.dialog_input.right() + px(8), result.dialog_input.y, px(64), px(42));
    const action_y = result.dialog.bottom() - px(20 + 32);
    const action_width = (result.dialog.w - 2 * dialog_pad - px(24)) / 4;
    result.dialog_refresh = rect(result.dialog.x + dialog_pad, action_y, action_width, px(32));
    result.dialog_retry = rect(result.dialog_refresh.right() + px(8), action_y, action_width, px(32));
    result.dialog_info = rect(result.dialog_retry.right() + px(8), action_y, action_width, px(32));
    result.dialog_details = rect(result.dialog_info.right() + px(8), action_y, action_width, px(32));

    result.info_panel = rect((@as(f32, @floatFromInt(client_width)) - @min(px(720), @as(f32, @floatFromInt(client_width)) - px(60))) / 2, (@as(f32, @floatFromInt(client_height)) - @min(px(520), @as(f32, @floatFromInt(client_height)) - px(60))) / 2, @min(px(720), @as(f32, @floatFromInt(client_width)) - px(60)), @min(px(520), @as(f32, @floatFromInt(client_height)) - px(60)));
    result.info_box = rect(result.info_panel.x + px(20), result.info_panel.y + px(60), result.info_panel.w - px(40), result.info_panel.h - px(60 + 20 + 36 + 16));
    result.info_close = rect(result.info_panel.right() - px(20 + 90), result.info_panel.bottom() - px(20 + 34), px(90), px(34));

    result.dropdown = .{};
    result.item_height = px(34);
    if (open_dropdown) |kind| {
        const combo = switch (kind) {
            .area => result.area,
            .color => result.color,
            .dpi => result.dpi,
            else => result.area,
        };
        const count = dropdownCount(kind);
        const panel = rect(combo.x, combo.bottom() + px(4), combo.w, @as(f32, @floatFromInt(count)) * px(34) + px(8));
        var placed = panel;
        if (placed.bottom() > @as(f32, @floatFromInt(client_height)) - px(6)) {
            placed.y = combo.y - placed.h - px(4);
        }
        result.dropdown = placed;
    }
    return result;
}

fn pageAspect() f32 {
    if (busy != .scan and pages.items.len > 0 and partial == null) {
        const preview = pages.items[page_index].preview;
        if (preview.height > 0) return @as(f32, @floatFromInt(preview.width)) / @as(f32, @floatFromInt(preview.height));
    }
    return @as(f32, @floatFromInt(scan_area.width)) / @as(f32, @floatFromInt(scan_area.height));
}

fn dropdownCount(kind: Kind) usize {
    return switch (kind) {
        .area => area_count,
        .color => mode_count,
        .dpi => dpiItems().len,
        else => 0,
    };
}

fn dropdownLabel(kind: Kind, index: usize, buffer: []u8) []const u8 {
    return switch (kind) {
        .area => if (index < area_count) area_labels[index] else "",
        .color => if (index < mode_count) modeLabel(modes[index]) else "",
        .dpi => if (index < dpiItems().len) std.fmt.bufPrint(buffer, "{d} dpi", .{dpiItems()[index]}) catch "" else "",
        else => "",
    };
}

fn modeLabel(mode: escl.Mode) []const u8 {
    return switch (mode) {
        .RGB24 => "Color",
        .Grayscale8 => "Grayscale",
        .BlackAndWhite1 => "Black and white",
    };
}

fn comboValue(kind: Kind, buffer: []u8) []const u8 {
    return switch (kind) {
        .area => if (selected_area < area_count) area_labels[selected_area] else "",
        .color => if (selected_mode < mode_count) modeLabel(modes[selected_mode]) else "",
        .dpi => if (selected_dpi < dpiItems().len) std.fmt.bufPrint(buffer, "{d} dpi", .{dpiItems()[selected_dpi]}) catch "" else "",
        else => "",
    };
}

fn targetAt(point: c.POINT) Target {
    const x: f32 = @floatFromInt(point.x);
    const y: f32 = @floatFromInt(point.y);
    const layout = makeLayout();
    if (overlay == .scanners) {
        if (layout.dialog_close.contains(x, y)) return .{ .kind = .dialog_close };
        if (layout.dialog_input.contains(x, y)) return .{ .kind = .dialog_input };
        if (layout.dialog_add.contains(x, y)) return .{ .kind = .dialog_add };
        if (layout.dialog_refresh.contains(x, y)) return .{ .kind = .dialog_refresh };
        if (layout.dialog_retry.contains(x, y)) return .{ .kind = .dialog_retry };
        if (layout.dialog_info.contains(x, y)) return .{ .kind = .dialog_info };
        if (layout.dialog_details.contains(x, y)) return .{ .kind = .dialog_details };
        for (scanners.items, 0..) |_, index| {
            const card = cardRect(layout, index);
            if (card.contains(x, y)) return .{ .kind = .dialog_card, .index = index };
        }
        return .{};
    }
    if (overlay == .info) {
        if (layout.info_close.contains(x, y)) return .{ .kind = .info_close };
        return .{};
    }
    if (open_dropdown) |kind| {
        const combo = switch (kind) {
            .area => layout.area,
            .color => layout.color,
            .dpi => layout.dpi,
            else => layout.area,
        };
        if (combo.contains(x, y)) return .{ .kind = kind };
        for (0..dropdownCount(kind)) |index| {
            const item = dropdownItemRect(layout, index);
            if (item.contains(x, y)) return .{ .kind = .drop_item, .index = index };
        }
    }
    if (layout.scanner.contains(x, y)) return .{ .kind = .scanner };
    if (layout.area.contains(x, y)) return .{ .kind = .area };
    if (layout.color.contains(x, y)) return .{ .kind = .color };
    if (layout.dpi.contains(x, y)) return .{ .kind = .dpi };
    if (pages.items.len > 0) {
        if (layout.ghost.contains(x, y)) return .{ .kind = .new_doc };
        if (layout.save.contains(x, y)) return .{ .kind = .save };
        if (layout.plus.contains(x, y)) return .{ .kind = .add_page };
    } else if (layout.scan.contains(x, y)) {
        return .{ .kind = .scan };
    }
    if (pages.items.len > 1) {
        if (layout.previous.contains(x, y)) return .{ .kind = .previous };
        if (layout.next.contains(x, y)) return .{ .kind = .next };
    }
    return .{};
}

fn cardRect(layout: Layout, index: usize) ui.Rect {
    return rect(layout.dialog_list.x + px(4), layout.dialog_list.y + px(4) - overlay_scroll + @as(f32, @floatFromInt(index)) * px(62), layout.dialog_list.w - px(8), px(58));
}

fn dropdownItemRect(layout: Layout, index: usize) ui.Rect {
    return rect(layout.dropdown.x + px(4), layout.dropdown.y + px(4) + @as(f32, @floatFromInt(index)) * px(34), layout.dropdown.w - px(8), px(34));
}

fn isClickable(target: Target) bool {
    return target.kind != .none;
}

fn isTextTarget(target: Target) bool {
    return target.kind == .dialog_input;
}

fn updateCursor(target: Target) void {
    const id: usize = if (isTextTarget(target)) 32513 else if (isClickable(target)) 32649 else 32512;
    _ = c.SetCursor(c.LoadCursorW(null, @ptrFromInt(id)));
}

fn setHover(target: Target) void {
    if (same(hover, target)) return;
    hover = target;
    updateCursor(target);
    invalidate();
}

fn closeOverlay() void {
    overlay = .none;
    overlay_scroll = 0;
    info_scroll = 0;
    manual_focus = false;
    invalidate();
    ensureTimer();
}

fn openScanners() void {
    overlay = .scanners;
    overlay_scroll = 0;
    manual_focus = false;
    invalidate();
}

fn addScanner(name: []const u8, address: []const u8, manual_entry: bool) !void {
    var arena = std.heap.ArenaAllocator.init(heap);
    defer arena.deinit();
    const url = try escl.Url.parseUrl(arena.allocator(), address);
    for (scanners.items, 0..) |*scanner, index| {
        const same_host = std.ascii.eqlIgnoreCase(scanner.host, url.host);
        if (!same_host and !win.eql(u8, scanner.name, name)) continue;
        if (manual_entry) {
            try loadCaps(index);
            closeOverlay();
        } else if ((scanner.secure or !url.secure) and !win.eql(u8, scanner.address, address)) {
            const copied_address = try heap.dupe(u8, address);
            errdefer heap.free(copied_address);
            const copied_host = try heap.dupe(u8, url.host);
            heap.free(scanner.address);
            heap.free(scanner.host);
            scanner.address = copied_address;
            scanner.host = copied_host;
            scanner.secure = url.secure;
            if (selected == index and (loading or (caps_task != null and caps_task.?.failure != null))) {
                if (busy == null) loadCaps(index) catch |err| record(@errorName(err)) else pending_reload = true;
            }
        }
        return;
    }
    const copied_name = try heap.dupe(u8, name);
    errdefer heap.free(copied_name);
    const copied_address = try heap.dupe(u8, address);
    errdefer heap.free(copied_address);
    const copied_host = try heap.dupe(u8, url.host);
    errdefer heap.free(copied_host);
    try scanners.append(heap, .{ .name = copied_name, .address = copied_address, .host = copied_host, .secure = url.secure });
    record(address);
    invalidate();
    if (manual_entry or selected == null) loadCaps(scanners.items.len - 1) catch |err| {
        record(@errorName(err));
        setToast("Could not load scanner settings", false);
    };
    if (manual_entry) closeOverlay();
}

fn addManual() !void {
    const address = std.mem.trim(u8, manual[0..manual_len], " \t\r\n");
    if (address.len == 0) return;
    var arena = std.heap.ArenaAllocator.init(heap);
    defer arena.deinit();
    const allocator = arena.allocator();
    const url = try escl.Url.parseUrl(allocator, address);
    try addScanner(try std.fmt.allocPrint(allocator, "Manual — {s}", .{url.host}), address, true);
    manual_len = 0;
    manual_caret = 0;
    manual_focus = false;
    invalidate();
}

fn loadCaps(index: usize) !void {
    const task = try Task.create(.capabilities);
    errdefer task.destroy();
    const allocator = task.arena.allocator();
    task.name = try allocator.dupe(u8, scanners.items[index].name);
    task.url = try escl.Url.parseUrl(allocator, scanners.items[index].address);
    capability_generation += 1;
    task.generation = capability_generation;
    try launch(task);
    selected = index;
    loading = true;
    setToast("Loading scanner settings...", false);
}

fn settings(caps: escl.Capabilities) void {
    area_count = 0;
    areas[0] = caps.area;
    area_labels[0] = "Entire scan area";
    area_count = 1;
    const presets = .{
        .{ 2550, 3300, "Letter (8.5 × 11 in)" },
        .{ 2481, 3508, "A4 (210 × 297 mm)" },
        .{ 1200, 1800, "4 × 6 in (10 × 15 cm)" },
        .{ 1500, 2100, "5 × 7 in (13 × 18 cm)" },
    };
    inline for (presets) |preset| {
        if (preset[0] <= caps.area.width and preset[1] <= caps.area.height) {
            areas[area_count] = .{ .width = preset[0], .height = preset[1] };
            area_labels[area_count] = preset[2];
            area_count += 1;
        }
    }
    selected_area = 0;
    mode_count = 0;
    for (std.meta.tags(escl.Mode)) |mode| {
        if (caps.resolutions[@backingInt(mode)].items.len == 0) continue;
        modes[mode_count] = mode;
        mode_count += 1;
    }
    selected_mode = 0;
    selectResolution(300);
}

fn selectResolution(preferred: u32) void {
    if (mode_count == 0) {
        selected_dpi = 0;
        return;
    }
    const items = dpiItems();
    selected_dpi = 0;
    for (items, 0..) |dpi, index| {
        if (dpi == preferred) {
            selected_dpi = index;
            return;
        }
    }
    for (items, 0..) |dpi, index| {
        if (dpi == 300) {
            selected_dpi = index;
            return;
        }
    }
}

fn refresh() void {
    capability_generation += 1;
    loading = false;
    selected = null;
    pending_reload = false;
    if (caps_task) |task| task.destroy();
    caps_task = null;
    for (scanners.items) |scanner| scanner.free();
    scanners.clearRetainingCapacity();
    area_count = 0;
    mode_count = 0;
    selected_area = 0;
    selected_mode = 0;
    selected_dpi = 0;
    discovery.start(window);
    setToast("Looking for scanners...", false);
    invalidate();
}

fn launch(task: *Task) !void {
    const thread = c.CreateThread(null, 0, worker, task, 0, null) orelse return error.CannotStartWorker;
    _ = c.CloseHandle(thread);
}

fn scan(append: bool) !void {
    if (!canScan()) return;
    const caps = caps_task orelse return;
    const color = modes[selected_mode];
    const area = areas[selected_area];
    const dpi = dpiItems()[selected_dpi];
    if (!append and !saved and pages.items.len > 0) {
        if (message(wide("Start a new document?"), "The current document has not been saved. Starting a new one will replace it after the scan succeeds. Continue?", c.MB_YESNO | c.MB_DEFBUTTON2 | c.MB_ICONQUESTION) != c.IDYES) return;
    }
    const task = try Task.create(.scan);
    errdefer task.destroy();
    task.url = caps.url;
    task.area = area;
    task.mode = color;
    task.dpi = dpi;
    task.append = append and pages.items.len > 0;
    task.xml = try escl.settings(task.arena.allocator(), area, dpi, color, caps.caps);
    try launch(task);
    scan_area = area;
    busy = .scan;
    phase = 0;
    reveal = 1;
    setToast("Starting scan...", false);
    invalidate();
}

fn save() !void {
    if (pages.items.len == 0 or busy != null) return;
    var filename: [32768]u16 = @splat(0);
    @memcpy(filename[0..4], wide("scan"));
    var dialog = std.mem.zeroes(c.OPENFILENAMEW);
    dialog.lStructSize = @sizeOf(c.OPENFILENAMEW);
    dialog.hwndOwner = window;
    dialog.lpstrFilter = wide("PDF document (*.pdf)\x00*.pdf\x00PNG images (*.png)\x00*.png\x00JPEG images (*.jpg;*.jpeg)\x00*.jpg;*.jpeg\x00").ptr;
    dialog.nFilterIndex = 1;
    dialog.lpstrFile = &filename;
    dialog.nMaxFile = filename.len;
    dialog.Flags = c.OFN_EXPLORER | c.OFN_PATHMUSTEXIST | c.OFN_NOCHANGEDIR;
    dialog.lpstrTitle = wide("Save document").ptr;
    if (c.GetSaveFileNameW(&dialog) == 0) return;
    const task = try Task.create(.save);
    errdefer task.destroy();
    task.filename = try win.utf8(task.arena.allocator(), @ptrCast(&filename));
    const ext = task.filename[pathStem(task.filename).len..];
    task.output = if (std.ascii.eqlIgnoreCase(ext, ".pdf"))
        .pdf
    else if (std.ascii.eqlIgnoreCase(ext, ".png"))
        .png
    else if (std.ascii.eqlIgnoreCase(ext, ".jpg") or std.ascii.eqlIgnoreCase(ext, ".jpeg"))
        .jpeg
    else
        @fromBackingInt(@intCast(dialog.nFilterIndex - 1));
    task.pages = pages.items;
    try launch(task);
    busy = .save;
    setToast("Saving document...", false);
    invalidate();
}

fn navigate(index: isize) void {
    if (busy != null) return;
    if (index < 0 or index >= @as(isize, @intCast(pages.items.len))) return;
    page_index = @intCast(index);
    reveal = 1;
    invalidate();
}

fn activate(target: Target) !void {
    return switch (target.kind) {
        .scanner => openScanners(),
        .area, .color, .dpi => {
            if (open_dropdown != null and open_dropdown.? == target.kind) {
                open_dropdown = null;
            } else {
                open_dropdown = target.kind;
                dropdown_hover = switch (target.kind) {
                    .area => selected_area,
                    .color => selected_mode,
                    .dpi => selected_dpi,
                    else => 0,
                };
            }
            invalidate();
        },
        .scan, .new_doc => scan(false),
        .add_page => scan(true),
        .save => save(),
        .previous => navigate(@as(isize, @intCast(page_index)) - 1),
        .next => navigate(@as(isize, @intCast(page_index)) + 1),
        .dialog_close, .info_close => closeOverlay(),
        .dialog_add => try addManual(),
        .dialog_refresh => refresh(),
        .dialog_retry => if (selected) |index| try loadCaps(index) else {},
        .dialog_info => showInfo(),
        .dialog_details => showDetails(),
        .dialog_input => {
            manual_focus = true;
            manual_caret = manual_len;
            ensureTimer();
            invalidate();
        },
        .dialog_card => if (target.index < scanners.items.len) {
            const index = target.index;
            closeOverlay();
            try loadCaps(index);
        } else {},
        .drop_item => {
            const index = target.index;
            const kind = open_dropdown orelse return;
            switch (kind) {
                .area => {
                    if (index < area_count) selected_area = index;
                },
                .color => {
                    if (index < mode_count) {
                        selected_mode = index;
                        selectResolution(300);
                    }
                },
                .dpi => {
                    if (index < dpiItems().len) selected_dpi = index;
                },
                else => {},
            }
            open_dropdown = null;
            invalidate();
        },
        else => {},
    };
}

fn mousePoint(lparam: c.LPARAM) c.POINT {
    const bits: usize = @bitCast(lparam);
    return .{ .x = @as(i16, @bitCast(@as(u16, @truncate(bits)))), .y = @as(i16, @bitCast(@as(u16, @truncate(bits >> 16)))) };
}

fn onDown(point: c.POINT) void {
    const target = targetAt(point);
    if (open_dropdown) |kind| {
        if (!target.is(.drop_item) and !target.is(kind)) open_dropdown = null;
    }
    pressed = target;
    invalidate();
}

fn onUp(point: c.POINT) void {
    const target = targetAt(point);
    const was = pressed;
    pressed = .{};
    if (!same(was, target) or target.kind == .none) {
        if (open_dropdown != null and !target.is(.drop_item)) open_dropdown = null;
        invalidate();
        return;
    }
    if (target.kind != .dialog_input) manual_focus = false;
    activate(target) catch |err| {
        if (err == error.NoCompatibleBlackAndWhiteFormat) {
            _ = message(wide("Output unavailable"), "This scanner does not report a compatible format for black-and-white scanning at this resolution.", c.MB_ICONWARNING);
        } else {
            record(@errorName(err));
            _ = message(wide("eScan"), @errorName(err), c.MB_ICONWARNING);
        }
    };
    ensureTimer();
    invalidate();
}

fn onWheel(delta: i16, point: c.POINT) void {
    const amount = @as(f32, @floatFromInt(delta)) / 120;
    if (overlay == .scanners) {
        const layout = makeLayout();
        const max = @max(0, @as(f32, @floatFromInt(scanners.items.len)) * px(62) - (layout.dialog_list.h - px(8)));
        overlay_scroll = std.math.clamp(overlay_scroll - amount * px(62), 0, max);
        invalidate();
    } else if (overlay == .info) {
        info_scroll = std.math.clamp(info_scroll - amount * px(90), 0, info_max_scroll);
        invalidate();
    }
    _ = point;
}

fn appendManual(codepoint: u21) void {
    var buffer: [4]u8 = undefined;
    const count = std.unicode.utf8Encode(codepoint, &buffer) catch return;
    if (manual_len + count > manual.len) return;
    @memcpy(manual[manual_len..][0..count], buffer[0..count]);
    manual_len += count;
    manual_caret = manual_len;
    invalidate();
}

fn handleChar(code: u32) void {
    if (!manual_focus) return;
    switch (code) {
        8 => if (manual_caret > 0) {
            var start = manual_caret - 1;
            while (start > 0 and (manual[start] & 0xc0) == 0x80) start -= 1;
            std.mem.copyForwards(u8, manual[start .. manual_len - 1], manual[manual_caret..manual_len]);
            manual_len -= manual_caret - start;
            manual_caret = start;
            invalidate();
        },
        13 => addManual() catch {},
        27 => {},
        else => if (code >= 32 and code < 0xd800) {
            manual_high_surrogate = 0;
            appendManual(@intCast(code));
        } else if (code >= 0xd800 and code <= 0xdbff) {
            manual_high_surrogate = @intCast(code);
        } else if (code >= 0xdc00 and code <= 0xdfff) {
            if (manual_high_surrogate != 0) {
                const point: u21 = @intCast(0x10000 + ((@as(u32, manual_high_surrogate) - 0xd800) << 10) + (code - 0xdc00));
                manual_high_surrogate = 0;
                appendManual(point);
            }
        },
    }
}

fn pasteClipboard() void {
    if (!manual_focus) return;
    if (c.OpenClipboard(window) == 0) return;
    defer _ = c.CloseClipboard();
    const handle = c.GetClipboardData(13) orelse return;
    const pointer = c.GlobalLock(handle) orelse return;
    defer _ = c.GlobalUnlock(handle);
    const value = win.utf8(heap, @ptrCast(@alignCast(pointer))) catch return;
    defer heap.free(value);
    const trimmed = std.mem.trim(u8, value, "\r\n");
    const count = @min(trimmed.len, manual.len - manual_len);
    @memcpy(manual[manual_len..][0..count], trimmed[0..count]);
    manual_len += count;
    manual_caret = manual_len;
    invalidate();
}

fn showInfo() void {
    const content = if (caps_task) |task| (if (task.xml.len > 0) task.xml else "Scanner capabilities unavailable.") else "Scanner capabilities unavailable.";
    setInfo("Scanner info", content);
}

fn showDetails() void {
    setInfo("Details", log.items);
}

fn setInfo(title: []const u8, content: []const u8) void {
    const count = @min(title.len, info_title_buf.len);
    @memcpy(info_title_buf[0..count], title[0..count]);
    info_title_len = count;
    info.clearRetainingCapacity();
    info.appendSlice(heap, content) catch {};
    overlay = .info;
    info_scroll = 0;
    info_max_scroll = 0;
    manual_focus = false;
    invalidate();
}

fn worker(context: ?*anyopaque) callconv(.winapi) u32 {
    const task: *Task = @ptrCast(@alignCast(context orelse return 0));
    (switch (task.job) {
        .capabilities => fetchCaps(task),
        .scan => fetchScan(task),
        .save => exportDocument(task),
    }) catch |err| {
        task.failure = err;
        if (task.job == .capabilities) task.caps = escl.Capabilities.fallback(task.arena.allocator()) catch .{};
    };
    if (c.PostMessageW(window, complete_message, 0, @bitCast(@intFromPtr(task))) == 0) task.destroy();
    return 0;
}

fn fetchCaps(task: *Task) !void {
    const allocator = task.arena.allocator();
    var candidates = [_]escl.Url{ task.url, task.url };
    var count: usize = 1;
    if (task.url.secure and task.url.port == 443 and win.findAsciiIgnoreCase(task.name, "hp") != null) {
        candidates[1].secure = false;
        candidates[1].port = 8080;
        count = 2;
    }
    var last: anyerror = error.ScannerUnavailable;
    for (0..3) |attempt| {
        for (candidates[0..count]) |candidate| {
            const path = try candidate.endpoint(allocator, "ScannerCapabilities");
            const reply = escl.request(allocator, candidate, path, null, 8000, null, null) catch |err| {
                last = err;
                continue;
            };
            if (reply.status == 200) {
                task.xml = reply.data;
                task.caps = try escl.parse(allocator, reply.data);
                task.url = candidate;
                return;
            }
            last = error.ScannerCapabilitiesHttpError;
            task.detail = try std.fmt.allocPrint(allocator, "Scanner settings returned HTTP {d}", .{reply.status});
            switch (reply.status) {
                408, 429, 500, 502, 503, 504 => {},
                else => return last,
            }
        }
        if (attempt < 2) c.Sleep(@intCast((attempt + 1) * 500));
    }
    return last;
}

fn report(value: []const u8) void {
    _ = c.PostMessageW(window, progress_message, value.len, @bitCast(@intFromPtr(value.ptr)));
}

fn receivePartial(bytes: []const u8) void {
    const header = image.jpegInfo(bytes) orelse return;
    if (!header.sequential or bytes.len > 64 * 1024 * 1024) return;
    const patched = heap.alloc(u8, bytes.len + 2) catch return;
    defer heap.free(patched);
    @memcpy(patched[0..bytes.len], bytes);
    patched[bytes.len..][0..2].* = .{ 0xff, 0xd9 };
    const preview = image.Image.open(patched) catch return;
    const edge = preview.partialEdge();
    if (edge <= 0 or edge >= 1) {
        preview.close();
        return;
    }
    const result = heap.create(Partial) catch {
        preview.close();
        return;
    };
    result.* = .{ .preview = preview, .edge = edge };
    if (c.PostMessageW(window, partial_message, 0, @bitCast(@intFromPtr(result))) == 0) {
        preview.close();
        heap.destroy(result);
    }
}

fn fetchScan(task: *Task) !void {
    const allocator = task.arena.allocator();
    const path = try task.url.endpoint(allocator, "ScanJobs");
    var created: escl.Response = undefined;
    for (0..10) |attempt| {
        created = try escl.request(allocator, task.url, path, task.xml, 30000, null, null);
        if (created.status == 200 or created.status == 201) break;
        if (attempt == 9 or (created.status != 409 and created.status != 503)) {
            task.detail = try std.fmt.allocPrint(allocator, "Scanner rejected the scan (HTTP {d}).", .{created.status});
            return error.ScanRejected;
        }
        c.Sleep(3000);
    }
    const path_next = try escl.documentPath(allocator, created.location, path);
    report("Scanning...");
    for (0..90) |_| {
        var scratch = std.heap.ArenaAllocator.init(heap);
        defer scratch.deinit();
        const next = escl.request(scratch.allocator(), task.url, path_next, null, 60000, report, receivePartial) catch {
            c.Sleep(1000);
            continue;
        };
        if (next.status == 200 and next.data.len > 0) {
            report("Checking scan...");
            task.page = try prepare(task, next.data);
            return;
        }
        switch (next.status) {
            200, 202, 404, 409, 503 => c.Sleep(1000),
            else => {
                task.detail = try std.fmt.allocPrint(allocator, "Scanner returned HTTP {d} while retrieving the page.", .{next.status});
                return error.ScanTransferRejected;
            },
        }
    }
    return error.ScanTimedOut;
}

fn prepare(task: *Task, bytes: []const u8) !Page {
    const allocator = task.arena.allocator();
    var source = bytes;
    const is_pdf = image.isPdf(bytes);
    if (is_pdf) {
        const doc = try pdf.Document.open(bytes);
        defer doc.close();
        source = (try doc.render(allocator, 0, if (task.mode == .RGB24) 150 else task.dpi)).bytes;
    }
    const decoded = try image.Image.open(source);
    defer decoded.close();
    try decoded.validate();
    if (!is_pdf) {
        const dpi: f64 = @floatFromInt(task.dpi);
        const desired_w = @as(f64, @floatFromInt(task.area.width)) * dpi / 300;
        const desired_h = @as(f64, @floatFromInt(task.area.height)) * dpi / 300;
        if (@abs(@as(f64, @floatFromInt(decoded.width)) - desired_w) > @max(3, desired_w * 0.03) or
            @abs(@as(f64, @floatFromInt(decoded.height)) - desired_h) > @max(3, desired_h * 0.03))
        {
            task.detail = try std.fmt.allocPrint(allocator, "Scanner returned {d} x {d} pixels. Expected approximately {d:.0} x {d:.0}.", .{ decoded.width, decoded.height, desired_w, desired_h });
            return error.ScanSettingsNotApplied;
        }
        if (task.mode == .RGB24) {
            if (image.jpegInfo(bytes)) |jpeg| {
                if (jpeg.components == 1) return error.ScannerReturnedGrayscale;
            }
            if (std.mem.startsWith(u8, bytes, image.png_signature) and bytes.len >= 26 and (bytes[25] == 0 or bytes[25] == 4)) return error.ScannerReturnedGrayscale;
        }
    }
    const png_source = std.mem.startsWith(u8, bytes, image.png_signature);
    const gray_jpeg = if (image.jpegInfo(bytes)) |jpeg| jpeg.components == 1 else false;
    const gray_png = png_source and bytes.len >= 26 and bytes[24] == 8 and bytes[25] == 0;
    const needs_conversion = switch (task.mode) {
        .RGB24 => !is_pdf and !image.isJpeg(bytes) and !png_source,
        .Grayscale8 => !gray_jpeg and !gray_png,
        .BlackAndWhite1 => true,
    };
    if (needs_conversion) source = try decoded.png(allocator, task.mode, task.dpi);
    const output = try heap.dupe(u8, if (needs_conversion) source else bytes);
    errdefer heap.free(output);
    return .{ .data = output, .preview = try image.Image.open(source), .area = task.area, .mode = task.mode, .dpi = task.dpi };
}

fn suffix(output: Output) []const u8 {
    return switch (output) {
        .pdf => ".pdf",
        .png => ".png",
        .jpeg => ".jpg",
    };
}

fn pathStem(path: []const u8) []const u8 {
    const start = if (std.mem.lastIndexOfAny(u8, path, "\\/")) |last| last + 1 else 0;
    const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return path;
    return if (dot > start) path[0..dot] else path;
}

fn outputPath(allocator: A, task: *Task, index: usize, count: usize) ![:0]u16 {
    const stem = pathStem(task.filename);
    const extension = task.filename[stem.len..];
    const ext = if (std.ascii.eqlIgnoreCase(extension, suffix(task.output)) or
        (task.output == .jpeg and std.ascii.eqlIgnoreCase(extension, ".jpeg"))) extension else suffix(task.output);
    const target = if (count > 1)
        try std.fmt.allocPrint(allocator, "{s}-{d:0>3}{s}", .{ stem, index + 1, ext })
    else
        try std.fmt.allocPrint(allocator, "{s}{s}", .{ stem, ext });
    return win.utf16(allocator, target);
}

const TargetFile = struct { path: [:0]const u16, replace: bool, temp: ?[:0]const u16 = null };

fn stage(allocator: A, target: *TargetFile, bytes: []const u8) !void {
    const name = try win.utf8(allocator, target.path.ptr);
    const split = (std.mem.lastIndexOfAny(u8, name, "\\/") orelse return error.InvalidOutputPath) + 1;
    const directory = try win.utf16(allocator, name[0..split]);
    var filename: [260]u16 = undefined;
    if (c.GetTempFileNameW(directory.ptr, wide("esc"), 0, &filename) == 0) return error.CannotCreateTemporaryOutput;
    const temp = std.mem.span(@as([*:0]const u16, @ptrCast(&filename)));
    errdefer _ = c.DeleteFileW(temp.ptr);
    const path = try allocator.dupeSentinel(u16, temp, 0);
    try win.writeFile(path, bytes);
    target.temp = path;
}

fn exportDocument(task: *Task) !void {
    const allocator = task.arena.allocator();
    var page_count: usize = 0;
    if (task.output == .pdf) {
        page_count = 1;
    } else for (task.pages) |page| {
        if (image.isPdf(page.data)) {
            const doc = try pdf.Document.open(page.data);
            defer doc.close();
            page_count += doc.count;
        } else page_count += 1;
    }
    const targets = try allocator.alloc(TargetFile, page_count);
    var replacements: usize = 0;
    for (targets, 0..) |*target, index| {
        const path = try outputPath(allocator, task, index, page_count);
        const replace = c.GetFileAttributesW(path.ptr) != c.INVALID_FILE_ATTRIBUTES;
        target.* = .{ .path = path, .replace = replace };
        if (replace) replacements += 1;
    }
    defer for (targets) |target| {
        if (target.temp) |temp| _ = c.DeleteFileW(temp.ptr);
    };
    if (replacements > 0) {
        const prompt = try std.fmt.allocPrint(allocator, "{d} output file(s) already exist. Replace them?", .{replacements});
        if (message(wide("Replace files?"), prompt, c.MB_YESNO | c.MB_DEFBUTTON2 | c.MB_ICONQUESTION) != c.IDYES) return error.SaveCancelled;
    }
    if (task.output == .pdf) {
        if (task.pages.len == 1 and image.isPdf(task.pages[0].data)) {
            try stage(allocator, &targets[0], task.pages[0].data);
        } else {
            var writer = try pdf.Writer.init(heap);
            defer writer.deinit();
            for (task.pages) |page| {
                if (image.isPdf(page.data)) {
                    const doc = try pdf.Document.open(page.data);
                    defer doc.close();
                    for (0..doc.count) |i| {
                        var scratch = std.heap.ArenaAllocator.init(heap);
                        defer scratch.deinit();
                        const local = scratch.allocator();
                        const rendered = try doc.render(local, @intCast(i), 300);
                        try appendPdfPage(&writer, local, rendered.bytes, rendered.width, rendered.height, 300);
                    }
                } else {
                    const width = @as(f32, @floatFromInt(page.area.width)) * 72 / 300;
                    const height = @as(f32, @floatFromInt(page.area.height)) * 72 / 300;
                    var scratch = std.heap.ArenaAllocator.init(heap);
                    defer scratch.deinit();
                    try appendPdfPage(&writer, scratch.allocator(), page.data, width, height, page.dpi);
                }
            }
            try stage(allocator, &targets[0], try writer.finish());
        }
    } else {
        var index: usize = 0;
        for (task.pages) |page| {
            if (image.isPdf(page.data)) {
                const doc = try pdf.Document.open(page.data);
                defer doc.close();
                for (0..doc.count) |i| {
                    var scratch = std.heap.ArenaAllocator.init(heap);
                    defer scratch.deinit();
                    const local = scratch.allocator();
                    const rendered = try doc.render(local, @intCast(i), 300);
                    try stage(allocator, &targets[index], try exportImage(local, rendered.bytes, task.output, page.mode, 300, false));
                    index += 1;
                }
            } else {
                var scratch = std.heap.ArenaAllocator.init(heap);
                defer scratch.deinit();
                try stage(allocator, &targets[index], try exportImage(scratch.allocator(), page.data, task.output, page.mode, page.dpi, true));
                index += 1;
            }
        }
    }
    for (targets) |*target| {
        const flags: u32 = @intCast(c.MOVEFILE_WRITE_THROUGH | @as(c_int, if (target.replace) c.MOVEFILE_REPLACE_EXISTING else 0));
        if (c.MoveFileExW(target.temp.?.ptr, target.path.ptr, flags) == 0) return error.CannotReplaceOutput;
        target.temp = null;
    }
    task.detail = if (page_count == 1)
        try std.fmt.allocPrint(allocator, "Saved to {s}", .{try win.utf8(allocator, targets[0].path.ptr)})
    else
        try std.fmt.allocPrint(allocator, "Saved {d} images", .{page_count});
}

fn appendPdfPage(writer: *pdf.Writer, allocator: A, bytes: []const u8, width: f32, height: f32, dpi: u32) !void {
    const decoded = try image.Image.open(bytes);
    defer decoded.close();
    const jpeg = image.jpegInfo(bytes);
    const data = if (pdf.pdfPng(bytes) or (jpeg != null and (jpeg.?.components == 1 or jpeg.?.components == 3)))
        bytes
    else
        try decoded.png(allocator, .RGB24, dpi);
    try writer.page(data, decoded.width, decoded.height, width, height);
}

fn exportImage(allocator: A, bytes: []const u8, output: Output, mode: escl.Mode, dpi: u32, allow_original: bool) ![]const u8 {
    if (allow_original and ((output == .jpeg and image.isJpeg(bytes)) or
        (output == .png and std.mem.startsWith(u8, bytes, image.png_signature)))) return bytes;
    const decoded = try image.Image.open(bytes);
    defer decoded.close();
    return switch (output) {
        .jpeg => decoded.jpeg(allocator, dpi),
        .png => decoded.png(allocator, mode, dpi),
        .pdf => unreachable,
    };
}

fn clearPartial() void {
    if (partial) |preview| {
        preview.preview.close();
        heap.destroy(preview);
    }
    partial = null;
}

fn complete(task: *Task) void {
    if (task.job == .capabilities) {
        if (task.generation != capability_generation) {
            task.destroy();
            return;
        }
        if (caps_task) |previous| previous.destroy();
        caps_task = task;
        loading = false;
        settings(task.caps);
        if (task.failure) |err| {
            if (mode_count > 0) {
                setToast("Scanner settings unavailable; using basic A4 / 300 dpi defaults", false);
            } else {
                setToast("No supported output modes reported by this scanner", false);
            }
            record(if (task.detail.len > 0) task.detail else @errorName(err));
        } else if (mode_count == 0) {
            setToast("No supported output modes reported by this scanner", false);
        } else {
            setReady("Scanner ready");
            record("Scanner settings loaded");
        }
        invalidate();
        return;
    }
    defer task.destroy();
    busy = null;
    const start_edge = if (partial) |preview| preview.edge else 0;
    clearPartial();
    if (task.failure) |err| {
        if (err == error.SaveCancelled) {
            setToast("Save cancelled", false);
        } else {
            const title = if (task.job == .scan) wide("Scan failed") else wide("Save failed");
            setToast(if (task.job == .scan) "Scan failed" else "Save failed", false);
            const explanation = if (task.detail.len > 0) task.detail else @errorName(err);
            record(explanation);
            invalidate();
            _ = message(title, explanation, c.MB_ICONWARNING);
        }
    } else if (task.page) |page| {
        pages.ensureUnusedCapacity(heap, 1) catch {
            setToast("Not enough memory to store the scan", false);
            invalidate();
            return;
        };
        if (!task.append) {
            for (pages.items) |old| old.free();
            pages.clearRetainingCapacity();
        }
        pages.appendAssumeCapacity(page);
        task.page = null;
        page_index = pages.items.len - 1;
        saved = false;
        reveal = if (start_edge > 0 and start_edge < 1) start_edge else 0;
        var buffer: [90]u8 = undefined;
        const caption = if (pages.items.len > 1)
            std.fmt.bufPrint(&buffer, "Page {d} ready — save your document or add another page", .{pages.items.len}) catch "Page ready"
        else
            std.fmt.bufPrint(&buffer, "Page {d} ready — save or add a page", .{pages.items.len}) catch "Page ready";
        setReady(caption);
        record(caption);
    } else {
        saved = true;
        setReady(task.detail);
        record(task.detail);
    }
    if (pending_reload) {
        pending_reload = false;
        if (selected) |index| loadCaps(index) catch |err| record(@errorName(err));
    }
    ensureTimer();
    invalidate();
}

fn drawButton(canvas: ui.Canvas, area: ui.Rect, label: []const u8, style: enum { normal, primary, ghost }, enabled: bool, active: bool) void {
    if (style == .ghost) {
        canvas.text(area, label, .body, if (enabled) Color.ghost else Color.disabled_text, .center, .middle);
        return;
    }
    if (style == .primary) {
        canvas.round(area, 8, if (!enabled) Color.primary_disabled else if (active) Color.primary_hover else Color.primary);
        canvas.text(area, label, .primary, if (enabled) Color.primary_text else Color.primary_disabled_text, .center, .middle);
        return;
    }
    canvas.round(area, 8, if (!enabled) Color.disabled else if (active) Color.button_hover else Color.field);
    canvas.outline(area, 8, if (enabled) Color.field_border else Color.disabled_border, 1);
    canvas.text(area, label, .body, if (enabled) Color.text else Color.disabled_text, .center, .middle);
}

fn drawCombo(canvas: ui.Canvas, area: ui.Rect, label: []const u8, enabled: bool, open: bool, kind: Kind) void {
    canvas.round(area, 7, Color.field);
    const hovered = hover.kind == kind;
    const border = if (open) Color.field_focus else if (hovered) Color.field_hover else Color.field_border;
    canvas.outline(area, 7, if (enabled) border else Color.disabled_border, 1);
    const inner = area.inset(px(11), 0);
    canvas.text(inner, label, .body, if (enabled) Color.text else Color.disabled_text, .left, .middle);
    const x = area.right() - px(21);
    const y = area.y + area.h / 2;
    canvas.line(x - px(5), y - px(2), x, y + px(3), Color.chevron, 1.8);
    canvas.line(x, y + px(3), x + px(5), y - px(2), Color.chevron, 1.8);
}

fn drawHeader(canvas: ui.Canvas, layout: Layout) void {
    canvas.fill(layout.header, Color.header);
    canvas.line(0, layout.header.bottom() - 1, @floatFromInt(client_width), layout.header.bottom() - 1, Color.line, 1);
    canvas.text(rect(px(18), 0, px(80), layout.header.h), "eScan", .title, Color.green, .left, .middle);
    canvas.round(layout.scanner, 8, if (busy == null and hover.kind == .scanner) Color.button_hover else Color.field);
    canvas.outline(layout.scanner, 8, Color.field_border, 1);
    canvas.text(rect(layout.scanner.x + px(11), layout.scanner.y, layout.scanner.w - px(34), layout.scanner.h), selectedName(), .body, Color.text, .left, .middle);
    const x = layout.scanner.right() - px(21);
    const y = layout.scanner.y + layout.scanner.h / 2 + px(1);
    canvas.line(x - px(4), y - px(2), x, y + px(2), Color.chevron, 1.5);
    canvas.line(x, y + px(2), x + px(4), y - px(2), Color.chevron, 1.5);
}

fn drawSidebar(canvas: ui.Canvas, layout: Layout) void {
    canvas.fill(layout.sidebar, Color.sidebar);
    canvas.line(layout.sidebar.x, layout.sidebar.y, layout.sidebar.x, @floatFromInt(client_height), Color.line, 1);
    canvas.text(layout.label_area, "Scan area", .section, Color.text, .left, .middle);
    var buffer: [40]u8 = undefined;
    drawCombo(canvas, layout.area, comboValue(.area, &buffer), canScan(), open_dropdown != null and open_dropdown.? == .area, .area);
    canvas.text(layout.label_color, "Output", .section, Color.text, .left, .middle);
    drawCombo(canvas, layout.color, comboValue(.color, &buffer), canScan(), open_dropdown != null and open_dropdown.? == .color, .color);
    canvas.text(layout.label_dpi, "Resolution", .section, Color.text, .left, .middle);
    var dpi_buffer: [40]u8 = undefined;
    drawCombo(canvas, layout.dpi, comboValue(.dpi, &dpi_buffer), canScan(), open_dropdown != null and open_dropdown.? == .dpi, .dpi);

    if (busy == .scan) {
        canvas.round(layout.progress, 3, Color.progress);
        const chunk = @max(px(30), layout.progress.w * 0.28);
        const span = layout.progress.w + chunk;
        const x = layout.progress.x - chunk + span * phase;
        const clip = ui.Rect{ .x = layout.progress.x, .y = layout.progress.y, .w = layout.progress.w, .h = layout.progress.h };
        canvas.clip(clip);
        canvas.round(rect(x, layout.progress.y, chunk, layout.progress.h), 3, Color.primary);
        canvas.unclip();
    }

    if (pages.items.len > 0) {
        drawButton(canvas, layout.ghost, "Start new document", .ghost, canScan(), false);
        drawButton(canvas, layout.save, "Save", .primary, busy == null, same(hover, .{ .kind = .save }));
        drawButton(canvas, layout.plus, "+", .primary, canScan(), same(hover, .{ .kind = .add_page }));
    } else {
        drawButton(canvas, layout.scan, "Scan", .primary, canScan(), same(hover, .{ .kind = .scan }));
    }
}

fn drawPage(canvas: ui.Canvas, layout: Layout) void {
    const preview_page = if (pages.items.len > 0) pages.items[page_index] else null;
    if (busy == .scan and partial != null) {
        canvas.drawImage(partial.?.preview, layout.page, partial.?.edge);
    } else if (preview_page) |page| {
        canvas.drawImage(page.preview, layout.page, reveal);
    }
    if (busy == .scan or reveal < 1 or preview_page == null) {
        canvas.outline(layout.page, 0, Color.scan, 1.5);
    }
    if (busy == .scan or reveal < 1) {
        const progress = if (busy == .scan) (if (partial != null) partial.?.edge else phase) else reveal;
        const y = layout.page.y + layout.page.h * progress;
        canvas.line(layout.page.x, y, layout.page.right(), y, Color.scan, 2);
    }
}

fn drawNavigation(canvas: ui.Canvas, layout: Layout) void {
    if (pages.items.len <= 1) return;
    drawButton(canvas, layout.previous, "‹", .normal, busy == null and page_index > 0, same(hover, .{ .kind = .previous }));
    var buffer: [40]u8 = undefined;
    const label = std.fmt.bufPrint(&buffer, "{d} / {d}", .{ page_index + 1, pages.items.len }) catch "";
    canvas.text(layout.page_label, label, .page, Color.text, .center, .middle);
    drawButton(canvas, layout.next, "›", .normal, busy == null and page_index + 1 < pages.items.len, same(hover, .{ .kind = .next }));
}

fn drawToast(canvas: ui.Canvas, layout: Layout) void {
    if (toast_len == 0) return;
    const value = toast[0..toast_len];
    const width = @min(layout.canvas.w - px(20), canvas.textWidth(value, .small) + px(24));
    const area = rect(layout.canvas.x + (layout.canvas.w - width) / 2, layout.canvas.bottom() - px(38), width, px(26));
    canvas.round(area, 12, Color.status);
    canvas.outline(area, 12, Color.status_border, 1);
    canvas.text(area.inset(px(12), 0), value, .small, Color.text, .center, .middle);
}

fn drawDropdown(canvas: ui.Canvas, layout: Layout) void {
    const kind = open_dropdown orelse return;
    const count = dropdownCount(kind);
    if (count == 0) return;
    canvas.round(layout.dropdown, 7, Color.field);
    canvas.outline(layout.dropdown, 7, Color.field_border, 1);
    var buffer: [40]u8 = undefined;
    const selected_value: usize = switch (kind) {
        .area => selected_area,
        .color => selected_mode,
        .dpi => selected_dpi,
        else => 0,
    };
    for (0..count) |index| {
        const item = dropdownItemRect(layout, index);
        if (index == dropdown_hover or index == selected_value) canvas.round(item, 4, Color.selected);
        const label = dropdownLabel(kind, index, &buffer);
        canvas.text(item.inset(px(10), 0), label, .body, Color.text, .left, .middle);
    }
}

fn drawScanners(canvas: ui.Canvas, layout: Layout) void {
    canvas.round(rect(layout.dialog.x + px(3), layout.dialog.y + px(5), layout.dialog.w, layout.dialog.h), 10, 0x66000000);
    canvas.round(layout.dialog, 10, Color.background);
    canvas.outline(layout.dialog, 10, Color.line, 1);
    canvas.text(layout.dialog_title, "Scanners", .dialog, Color.text, .left, .middle);
    canvas.text(layout.dialog_close.inset(px(4), 0), "×", .body, Color.muted, .center, .middle);
    canvas.text(rect(layout.dialog.x + px(20), layout.dialog.y + px(44), layout.dialog.w - px(40), px(24)), "Choose a scanner", .section, Color.text, .left, .middle);
    canvas.text(rect(layout.dialog.x + px(20), layout.dialog.y + px(66), layout.dialog.w - px(40), px(20)), "Scanners on your network", .muted, Color.muted, .left, .middle);
    canvas.round(layout.dialog_list, 8, Color.list);
    canvas.outline(layout.dialog_list, 8, Color.list_border, 1);
    canvas.clip(layout.dialog_list.inset(px(1), px(1)));
    for (scanners.items, 0..) |scanner, index| {
        const card = cardRect(layout, index);
        if (card.bottom() < layout.dialog_list.y or card.y > layout.dialog_list.bottom()) continue;
        const active = selected != null and selected.? == index;
        const card_hover = hover.kind == .dialog_card and hover.index == index;
        if (active or card_hover) {
            canvas.round(card, 8, if (card_hover and !active) Color.card_hover else Color.selected);
        }
        canvas.text(rect(card.x + px(12), card.y + px(7), card.w - px(24), px(22)), scanner.name, .section, Color.text, .left, .middle);
        canvas.text(rect(card.x + px(12), card.y + px(31), card.w - px(24), px(18)), scanner.address, .muted, Color.muted, .left, .middle);
    }
    canvas.unclip();

    canvas.round(layout.dialog_input, 7, Color.field);
    canvas.outline(layout.dialog_input, 7, if (manual_focus) Color.field_focus else if (hover.kind == .dialog_input) Color.field_hover else Color.field_border, 1);
    canvas.clip(layout.dialog_input.inset(px(2), px(2)));
    if (manual_len == 0 and !manual_focus) {
        canvas.text(layout.dialog_input.inset(px(11), 0), "Scanner address, e.g. http://192.168.1.10:8080", .muted, Color.muted, .left, .middle);
    } else {
        const prefix = manual[0..manual_caret];
        const caretx = layout.dialog_input.x + px(11) + canvas.textWidth(prefix, .body);
        canvas.text(layout.dialog_input.inset(px(11), 0), manual[0..manual_len], .body, Color.text, .left, .middle);
        if (manual_focus and (@as(u64, @intCast(c.GetTickCount64() / 500)) % 2 == 0)) {
            canvas.line(caretx, layout.dialog_input.y + px(10), caretx, layout.dialog_input.bottom() - px(10), Color.text, 1);
        }
    }
    canvas.unclip();
    drawButton(canvas, layout.dialog_add, "Add", .normal, busy == null, same(hover, .{ .kind = .dialog_add }));

    drawButton(canvas, layout.dialog_refresh, "Refresh", .normal, busy == null, same(hover, .{ .kind = .dialog_refresh }));
    drawButton(canvas, layout.dialog_retry, "Retry settings", .normal, selected != null and busy == null and !loading, same(hover, .{ .kind = .dialog_retry }));
    drawButton(canvas, layout.dialog_info, "Scanner info", .normal, caps_task != null, same(hover, .{ .kind = .dialog_info }));
    drawButton(canvas, layout.dialog_details, "Details", .normal, true, same(hover, .{ .kind = .dialog_details }));
}

fn drawInfo(canvas: ui.Canvas, layout: Layout) void {
    canvas.round(rect(layout.info_panel.x + px(3), layout.info_panel.y + px(5), layout.info_panel.w, layout.info_panel.h), 10, 0x66000000);
    canvas.round(layout.info_panel, 10, Color.background);
    canvas.outline(layout.info_panel, 10, Color.line, 1);
    canvas.text(rect(layout.info_panel.x + px(20), layout.info_panel.y + px(14), layout.info_panel.w - px(40), px(30)), info_title_buf[0..info_title_len], .dialog, Color.text, .left, .middle);
    canvas.round(layout.info_box, 8, Color.info);
    canvas.outline(layout.info_box, 8, Color.list_border, 1);
    canvas.clip(layout.info_box.inset(px(1), px(1)));
    if (info.items.len == 0) {
        canvas.text(layout.info_box.inset(px(12), px(8)), "No details yet.", .body, Color.muted, .left, .top);
    } else {
        const content = info.items;
        const height = canvas.wrappedHeight(content, .body, layout.info_box.w - px(24));
        info_max_scroll = @max(0, height + px(16) - layout.info_box.h);
        if (info_scroll > info_max_scroll) info_scroll = info_max_scroll;
        canvas.textWrapped(rect(layout.info_box.x + px(12), layout.info_box.y + px(8), layout.info_box.w - px(24), layout.info_box.h), content, .body, Color.text, info_scroll);
    }
    canvas.unclip();
    drawButton(canvas, layout.info_close, "Close", .normal, true, same(hover, .{ .kind = .info_close }));
}

var back_dc: c.HDC = null;
var back_bmp: c.HBITMAP = null;
var back_old: c.HGDIOBJ = null;
var back_w: i32 = 0;
var back_h: i32 = 0;

fn ensureBackBuffer(dc: c.HDC, width: i32, height: i32) bool {
    if (back_dc != null and back_bmp != null and back_w == width and back_h == height) return true;
    releaseBackBuffer();
    const memory = c.CreateCompatibleDC(dc);
    if (memory == null) return false;
    const bitmap = c.CreateCompatibleBitmap(dc, width, height) orelse {
        _ = c.DeleteDC(memory);
        return false;
    };
    back_dc = memory;
    back_bmp = bitmap;
    back_old = c.SelectObject(memory, bitmap);
    back_w = width;
    back_h = height;
    return true;
}

fn releaseBackBuffer() void {
    if (back_dc) |memory| {
        if (back_old != null) _ = c.SelectObject(memory, back_old);
        if (back_bmp) |bitmap| _ = c.DeleteObject(bitmap);
        _ = c.DeleteDC(memory);
    }
    back_dc = null;
    back_bmp = null;
    back_old = null;
    back_w = 0;
    back_h = 0;
}

fn paint() void {
    var paint_struct: c.PAINTSTRUCT = undefined;
    const dc = c.BeginPaint(window, &paint_struct);
    defer _ = c.EndPaint(window, &paint_struct);
    var client: c.RECT = undefined;
    _ = c.GetClientRect(window, &client);
    client_width = @max(1, client.right - client.left);
    client_height = @max(1, client.bottom - client.top);

    if (!ensureBackBuffer(dc, client_width, client_height)) return;
    const memory = back_dc.?;

    const layout = makeLayout();
    const canvas = ui.Canvas.begin(memory) orelse return;
    defer canvas.end();
    canvas.fill(rect(0, 0, @floatFromInt(client_width), @floatFromInt(client_height)), Color.background);
    drawHeader(canvas, layout);
    drawSidebar(canvas, layout);
    drawPage(canvas, layout);
    drawNavigation(canvas, layout);
    drawToast(canvas, layout);
    drawDropdown(canvas, layout);
    if (overlay == .scanners) drawScanners(canvas, layout);
    if (overlay == .info) drawInfo(canvas, layout);

    _ = c.BitBlt(dc, 0, 0, client_width, client_height, memory, 0, 0, c.SRCCOPY);
}

fn automation(wparam: usize, lparam: c.LPARAM) c.LRESULT {
    switch (wparam) {
        0 => {
            var state: usize = 0;
            if (caps_task != null and !loading) state |= 1;
            if (pages.items.len > 0) state |= 2;
            if (pages.items.len > 1) state |= 4;
            if (busy != null) state |= 8;
            state |= mode_count << 8;
            state |= page_index << 16;
            return @intCast(state);
        },
        1 => addManual() catch {},
        2 => scan(false) catch {},
        3 => scan(true) catch {},
        4 => save() catch {},
        5 => navigate(@as(isize, @intCast(page_index)) - 1),
        6 => navigate(@as(isize, @intCast(page_index)) + 1),
        7 => if (lparam >= 0 and lparam < area_count) {
            selected_area = @intCast(lparam);
            invalidate();
        },
        8 => if (lparam >= 0 and lparam < mode_count) {
            selected_mode = @intCast(lparam);
            selectResolution(300);
            invalidate();
        },
        9 => if (lparam >= 0 and lparam < dpiItems().len) {
            selected_dpi = @intCast(lparam);
            invalidate();
        },
        10 => openScanners(),
        11 => closeOverlay(),
        12 => refresh(),
        else => {},
    }
    return 0;
}

fn procedure(hwnd: c.HWND, msg: u32, wparam: c.WPARAM, lparam: c.LPARAM) callconv(.winapi) c.LRESULT {
    if (discovery.handle(msg, wparam, lparam)) return 0;
    switch (msg) {
        c.WM_CREATE => {
            window = hwnd;
            var client: c.RECT = undefined;
            _ = c.GetClientRect(hwnd, &client);
            client_width = @max(1, client.right - client.left);
            client_height = @max(1, client.bottom - client.top);
            dpi_scale = @as(f32, @floatFromInt(GetDpiForWindow(hwnd))) / 96;
            ui.init(dpi_scale);
            discovery.start(hwnd);
            setToast("Looking for scanners...", false);
            return 0;
        },
        c.WM_GETMINMAXINFO => {
            const limits: *c.MINMAXINFO = @ptrFromInt(@as(usize, @bitCast(lparam)));
            limits.ptMinTrackSize = .{ .x = @intFromFloat(px(880)), .y = @intFromFloat(px(600)) };
            return 0;
        },
        c.WM_SIZE => {
            var client: c.RECT = undefined;
            _ = c.GetClientRect(hwnd, &client);
            client_width = @max(1, client.right - client.left);
            client_height = @max(1, client.bottom - client.top);
            invalidate();
            return 0;
        },
        wm_dpichanged => {
            dpi_scale = @as(f32, @floatFromInt(wparam & 0xffff)) / 96;
            ui.init(dpi_scale);
            const suggested: *c.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
            _ = c.SetWindowPos(hwnd, null, suggested.left, suggested.top, suggested.right - suggested.left, suggested.bottom - suggested.top, c.SWP_NOZORDER | c.SWP_NOACTIVATE);
            invalidate();
            return 0;
        },
        c.WM_PAINT => {
            paint();
            return 0;
        },
        c.WM_ERASEBKGND => return 1,
        c.WM_MOUSEMOVE => {
            if (!tracking_mouse) {
                var track = std.mem.zeroes(c.TRACKMOUSEEVENT);
                track.cbSize = @sizeOf(c.TRACKMOUSEEVENT);
                track.dwFlags = 2;
                track.hwndTrack = hwnd;
                tracking_mouse = c.TrackMouseEvent(&track) != 0;
            }
            const point = mousePoint(lparam);
            setHover(targetAt(point));
            if (open_dropdown != null) {
                const target = targetAt(point);
                if (target.is(.drop_item) and dropdown_hover != target.index) {
                    dropdown_hover = target.index;
                    invalidate();
                }
            }
            return 0;
        },
        wm_mouseleave => {
            tracking_mouse = false;
            setHover(.{});
            return 0;
        },
        c.WM_SETCURSOR => {
            if ((lparam & 0xffff) == 1) {
                var point: c.POINT = undefined;
                if (c.GetCursorPos(&point) != 0 and c.ScreenToClient(hwnd, &point) != 0) {
                    updateCursor(targetAt(point));
                    return 1;
                }
            }
            return c.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        c.WM_LBUTTONDOWN => {
            onDown(mousePoint(lparam));
            return 0;
        },
        c.WM_LBUTTONUP => {
            onUp(mousePoint(lparam));
            return 0;
        },
        c.WM_MOUSEWHEEL => {
            const delta: i16 = @bitCast(@as(u16, @truncate(wparam >> 16)));
            var point: c.POINT = undefined;
            if (c.GetCursorPos(&point) != 0) _ = c.ScreenToClient(hwnd, &point);
            onWheel(delta, point);
            return 0;
        },
        c.WM_CHAR => {
            handleChar(@intCast(wparam));
            return 0;
        },
        c.WM_KEYDOWN => {
            const key: u32 = @intCast(wparam);
            const control = c.GetKeyState(c.VK_CONTROL) < 0;
            if (key == c.VK_ESCAPE) {
                if (overlay != .none) {
                    closeOverlay();
                } else if (open_dropdown != null) {
                    open_dropdown = null;
                    invalidate();
                } else if (manual_focus) {
                    manual_focus = false;
                    invalidate();
                }
                return 0;
            }
            if (overlay == .scanners and manual_focus) {
                switch (key) {
                    c.VK_LEFT => {
                        if (manual_caret > 0) {
                            manual_caret -= 1;
                            while (manual_caret > 0 and (manual[manual_caret] & 0xc0) == 0x80) manual_caret -= 1;
                            invalidate();
                        }
                        return 0;
                    },
                    c.VK_RIGHT => {
                        if (manual_caret < manual_len) {
                            manual_caret += 1;
                            while (manual_caret < manual_len and (manual[manual_caret] & 0xc0) == 0x80) manual_caret += 1;
                            invalidate();
                        }
                        return 0;
                    },
                    c.VK_HOME => {
                        manual_caret = 0;
                        invalidate();
                        return 0;
                    },
                    c.VK_END => {
                        manual_caret = manual_len;
                        invalidate();
                        return 0;
                    },
                    c.VK_DELETE => {
                        if (manual_caret < manual_len) {
                            var end = manual_caret + 1;
                            while (end < manual_len and (manual[end] & 0xc0) == 0x80) end += 1;
                            std.mem.copyForwards(u8, manual[manual_caret .. manual_len - (end - manual_caret)], manual[end..manual_len]);
                            manual_len -= end - manual_caret;
                            invalidate();
                        }
                        return 0;
                    },
                    else => {},
                }
                if (control and key == 'V') {
                    pasteClipboard();
                    return 0;
                }
            }
            if (control and (key == c.VK_RETURN or key == 'S')) {
                if (key == 'S') {
                    save() catch |err| record(@errorName(err));
                } else if (pages.items.len == 0) {
                    scan(false) catch |err| record(@errorName(err));
                } else {
                    scan(true) catch |err| record(@errorName(err));
                }
                return 0;
            }
            return 0;
        },
        c.WM_TIMER => {
            if (wparam == 1) tick();
            return 0;
        },
        wm_copydata => {
            const data: *CopyData = @ptrFromInt(@as(usize, @bitCast(lparam)));
            const count = @min(@as(usize, data.count), manual.len);
            @memcpy(manual[0..count], data.pointer[0..count]);
            manual_len = count;
            manual_caret = count;
            manual_focus = true;
            ensureTimer();
            invalidate();
            return 1;
        },
        automation_message => return automation(wparam, lparam),
        discovery.found_message => {
            const found: *discovery.Found = @ptrFromInt(@as(usize, @bitCast(lparam)));
            defer found.destroy();
            if (discovery.current(found.*)) addScanner(found.name, found.url, false) catch |err| record(@errorName(err));
            return 0;
        },
        complete_message => {
            complete(@ptrFromInt(@as(usize, @bitCast(lparam))));
            return 0;
        },
        progress_message => {
            if (busy == .scan) {
                const bytes: [*]const u8 = @ptrFromInt(@as(usize, @bitCast(lparam)));
                setToast(bytes[0..wparam], false);
                record(bytes[0..wparam]);
            }
            return 0;
        },
        partial_message => {
            const preview: *Partial = @ptrFromInt(@as(usize, @bitCast(lparam)));
            clearPartial();
            if (busy == .scan) {
                partial = preview;
                invalidate();
            } else {
                preview.preview.close();
                heap.destroy(preview);
            }
            return 0;
        },
        c.WM_CLOSE => {
            if (busy != null and message(wide("Close eScan?"), "A scan or save is in progress. Close eScan?", c.MB_YESNO | c.MB_DEFBUTTON2 | c.MB_ICONQUESTION) != c.IDYES) return 0;
            _ = c.DestroyWindow(hwnd);
            return 0;
        },
        c.WM_DESTROY => {
            releaseBackBuffer();
            ui.deinit();
            c.PostQuitMessage(0);
            return 0;
        },
        else => {},
    }
    return c.DefWindowProcW(hwnd, msg, wparam, lparam);
}

pub fn main() void {
    _ = SetProcessDpiAwareness(2);
    _ = SetProcessDPIAware();
    image.startup() catch {
        _ = c.MessageBoxW(null, wide("Could not initialize Windows imaging."), wide("eScan"), c.MB_ICONERROR);
        return;
    };
    instance = c.GetModuleHandleW(null);
    const icc: c.INITCOMMONCONTROLSEX = .{ .dwSize = @sizeOf(c.INITCOMMONCONTROLSEX), .dwICC = c.ICC_PROGRESS_CLASS | c.ICC_STANDARD_CLASSES };
    _ = c.InitCommonControlsEx(@constCast(&icc));
    var ws: c.WSADATA = undefined;
    _ = c.WSAStartup(0x0202, &ws);
    dpi_scale = @as(f32, @floatFromInt(GetDpiForSystem())) / 96;
    var wc = std.mem.zeroes(c.WNDCLASSW);
    wc.lpfnWndProc = procedure;
    wc.hInstance = instance;
    wc.hCursor = c.LoadCursorW(null, @ptrFromInt(32512));
    wc.hIcon = c.LoadIconW(null, @ptrFromInt(32512));
    wc.lpszClassName = wide("eScanWindow");
    if (c.RegisterClassW(&wc) == 0) return;

    const style = c.WS_OVERLAPPEDWINDOW | c.WS_CLIPCHILDREN;
    var bounds = c.RECT{ .left = 0, .top = 0, .right = @intFromFloat(px(1080)), .bottom = @intFromFloat(px(720)) };
    _ = AdjustWindowRectExForDpi(&bounds, style, 0, 0, @intFromFloat(dpi_scale * 96));
    const hwnd = c.CreateWindowExW(0, wide("eScanWindow"), wide(app_title), style, c.CW_USEDEFAULT, c.CW_USEDEFAULT, bounds.right - bounds.left, bounds.bottom - bounds.top, null, null, instance, null) orelse return;
    _ = c.ShowWindow(hwnd, c.SW_SHOW);
    _ = c.UpdateWindow(hwnd);
    var msg: c.MSG = undefined;
    while (c.GetMessageW(&msg, null, 0, 0) > 0) {
        if (c.IsDialogMessageW(hwnd, &msg) != 0) continue;
        _ = c.TranslateMessage(&msg);
        _ = c.DispatchMessageW(&msg);
    }
}
