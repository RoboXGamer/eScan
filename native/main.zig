const std = @import("std");
const win = @import("windows.zig");
const escl = @import("escl.zig");
const image = @import("image.zig");
const pdf = @import("pdf.zig");
const discovery = @import("discovery.zig");
const c = win.c;
const heap = win.heap;
const wide = win.wide;
const A = std.mem.Allocator;

const Id = enum(u16) {
    scanner = 100,
    address,
    add,
    refresh,
    info,
    details,
    retry,
    area,
    color,
    dpi,
    scan,
    add_page,
    save,
    previous,
    next,
};
const Job = enum { capabilities, scan, save };
const Output = enum { pdf, png, jpeg };
const complete_message = c.WM_APP + 3;
const progress_message = c.WM_APP + 4;
const partial_message = c.WM_APP + 5;
// For child windows the hMenu argument carries an integer control ID.
extern "user32" fn CreateWindowExW(u32, [*:0]const u16, [*:0]const u16, u32, i32, i32, i32, i32, c.HWND, usize, c.HINSTANCE, ?*anyopaque) callconv(.winapi) c.HWND;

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
var controls: [@backingInt(Id.next) - @backingInt(Id.scanner) + 1]c.HWND = @splat(null);
var heading: c.HWND = null;
var settings_label: c.HWND = null;
var status_label: c.HWND = null;
var page_label: c.HWND = null;
var bar: c.HWND = null;
var canvas: c.RECT = std.mem.zeroes(c.RECT);
var scanners: std.ArrayList(Scanner) = .empty;
var selected: ?usize = null;
var areas: [5]escl.Area = undefined;
var modes: [3]escl.Mode = undefined;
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
var font: c.HFONT = null;
var title_font: c.HFONT = null;
var selected_dpi: u32 = 300;

fn ctrl(id: Id) c.HWND {
    return controls[@backingInt(id) - @backingInt(Id.scanner)];
}

fn addControl(class: [:0]const u16, caption: [:0]const u16, style: u32, id: ?Id) c.HWND {
    const control = CreateWindowExW(0, class.ptr, caption.ptr, @as(u32, c.WS_CHILD | c.WS_VISIBLE) | style, 0, 0, 0, 0, window, if (id) |key| @backingInt(key) else 0, instance, null);
    if (id) |key| controls[@backingInt(key) - @backingInt(Id.scanner)] = control;
    _ = c.SendMessageW(control, c.WM_SETFONT, @intFromPtr(font), 0);
    return control;
}

fn createControls() void {
    font = c.CreateFontW(-16, 0, 0, 0, c.FW_NORMAL, 0, 0, 0, c.DEFAULT_CHARSET, 0, 0, c.CLEARTYPE_QUALITY, 0, wide("Segoe UI"));
    title_font = c.CreateFontW(-25, 0, 0, 0, c.FW_SEMIBOLD, 0, 0, 0, c.DEFAULT_CHARSET, 0, 0, c.CLEARTYPE_QUALITY, 0, wide("Segoe UI"));
    heading = addControl(wide("STATIC"), wide("eScan"), 0, null);
    _ = c.SendMessageW(heading, c.WM_SETFONT, @intFromPtr(title_font), 0);
    const dropdown = c.CBS_DROPDOWNLIST | c.WS_TABSTOP | c.WS_VSCROLL;
    _ = addControl(wide("COMBOBOX"), wide(""), dropdown, .scanner);
    const address = addControl(wide("EDIT"), wide(""), c.WS_BORDER | c.WS_TABSTOP | c.ES_AUTOHSCROLL, .address);
    _ = c.SendMessageW(address, c.EM_SETCUEBANNER, 1, @bitCast(@intFromPtr(wide("Scanner IP address or URL"))));
    _ = c.SendMessageW(address, c.EM_LIMITTEXT, 2048, 0);
    const buttons = .{
        .{ Id.add, "Add" },   .{ Id.refresh, "Refresh" },     .{ Id.info, "Info" }, .{ Id.details, "Details" }, .{ Id.retry, "Retry settings" },
        .{ Id.scan, "Scan" }, .{ Id.add_page, "+ Add page" }, .{ Id.save, "Save" }, .{ Id.previous, "<" },      .{ Id.next, ">" },
    };
    inline for (buttons) |button| {
        _ = addControl(wide("BUTTON"), wide(button[1]), c.WS_TABSTOP | c.BS_PUSHBUTTON, button[0]);
    }
    settings_label = addControl(wide("STATIC"), wide("Scan area, output and resolution"), 0, null);
    for ([_]Id{ .area, .color, .dpi }) |id| _ = addControl(wide("COMBOBOX"), wide(""), dropdown, id);
    status_label = addControl(wide("STATIC"), wide("Looking for scanners..."), c.SS_ENDELLIPSIS, null);
    page_label = addControl(wide("STATIC"), wide(""), c.SS_CENTER, null);
    bar = addControl(wide("msctls_progress32"), wide(""), c.PBS_MARQUEE, null);
    sync();
}

fn move(control: c.HWND, x: i32, y: i32, width: i32, height: i32) void {
    _ = c.MoveWindow(control, x, y, width, height, 1);
}

fn layout(width: i32, height: i32) void {
    const panel = @min(300, @divTrunc(width * 2, 5));
    const left: i32 = 18;
    const inside = panel - 2 * left;
    const canvas_x = panel + 8;
    move(heading, left, 14, inside, 36);
    move(ctrl(.scanner), left, 62, inside, 270);
    move(ctrl(.address), left, 102, inside - 62, 28);
    move(ctrl(.add), left + inside - 56, 102, 56, 28);
    const action = @divTrunc(inside - 12, 3);
    move(ctrl(.refresh), left, 138, action, 28);
    move(ctrl(.info), left + action + 6, 138, action, 28);
    move(ctrl(.details), left + 2 * (action + 6), 138, inside - 2 * (action + 6), 28);
    move(ctrl(.retry), left, 172, inside, 25);
    move(settings_label, left, 222, inside, 24);
    move(ctrl(.area), left, 248, inside, 220);
    move(ctrl(.color), left, 286, @divTrunc(inside * 3, 5), 200);
    move(ctrl(.dpi), left + @divTrunc(inside * 3, 5) + 6, 286, inside - @divTrunc(inside * 3, 5) - 6, 200);
    move(ctrl(.scan), left, 338, inside, 34);
    move(ctrl(.add_page), left, 380, @divTrunc(inside, 2) - 3, 34);
    move(ctrl(.save), left + @divTrunc(inside, 2) + 3, 380, inside - @divTrunc(inside, 2) - 3, 34);
    move(status_label, canvas_x, 20, @max(0, width - canvas_x - left), 25);
    move(bar, canvas_x, height - 44, @max(0, width - canvas_x - left), 5);
    const center = @divTrunc(canvas_x + width - left, 2);
    move(ctrl(.previous), center - 80, height - 34, 35, 25);
    move(page_label, center - 40, height - 31, 80, 23);
    move(ctrl(.next), center + 45, height - 34, 35, 25);
    canvas = .{ .left = canvas_x, .top = 54, .right = @max(canvas_x, width - left), .bottom = @max(54, height - 48) };
    _ = c.InvalidateRect(window, null, 1);
}

fn enable(id: Id, enabled: bool) void {
    _ = c.EnableWindow(ctrl(id), @intFromBool(enabled));
}

fn text(control: c.HWND, value: []const u8) void {
    const value_wide = win.utf16(heap, value) catch return;
    defer heap.free(value_wide);
    _ = c.SetWindowTextW(control, value_wide.ptr);
}

fn status(value: []const u8) void {
    text(status_label, value);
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

fn sync() void {
    const ready = busy == null and !loading;
    const have_document = pages.items.len != 0;
    const can_scan = ready and caps_task != null and choice(.dpi) != null;
    enable(.scanner, ready);
    enable(.add, ready);
    enable(.address, ready);
    enable(.refresh, busy == null);
    enable(.retry, ready and selected != null);
    enable(.info, caps_task != null);
    for ([_]Id{ .area, .color, .dpi, .scan }) |id| enable(id, can_scan);
    enable(.add_page, can_scan and have_document);
    enable(.save, busy == null and have_document);
    enable(.previous, busy == null and page_index > 0);
    enable(.next, busy == null and page_index + 1 < pages.items.len);
    for ([_]c.HWND{ ctrl(.previous), page_label, ctrl(.next) }) |control| _ = c.ShowWindow(control, if (pages.items.len > 1) c.SW_SHOW else c.SW_HIDE);
    _ = c.SetWindowTextW(ctrl(.scan), if (have_document) wide("New scan") else wide("Scan"));
    _ = c.ShowWindow(bar, if (busy != null or loading) c.SW_SHOW else c.SW_HIDE);
    _ = c.SendMessageW(bar, c.PBM_SETMARQUEE, @intFromBool(busy != null or loading), 35);
    var label: [64]u8 = undefined;
    text(page_label, std.fmt.bufPrint(&label, "{d} / {d}", .{ page_index + 1, pages.items.len }) catch "");
    _ = c.InvalidateRect(window, &canvas, 0);
}

fn comboAdd(id: Id, name: [:0]const u16) void {
    _ = c.SendMessageW(ctrl(id), c.CB_ADDSTRING, 0, @bitCast(@intFromPtr(name.ptr)));
}

fn comboClear(id: Id) void {
    _ = c.SendMessageW(ctrl(id), c.CB_RESETCONTENT, 0, 0);
}

fn comboSelect(id: Id, index: usize) void {
    _ = c.SendMessageW(ctrl(id), c.CB_SETCURSEL, index, 0);
}

fn choice(id: Id) ?usize {
    const value = c.SendMessageW(ctrl(id), c.CB_GETCURSEL, 0, 0);
    return if (value < 0) null else @intCast(value);
}

fn resolutions(preferred: u32) void {
    comboClear(.dpi);
    const caps = caps_task orelse return;
    const mode = modes[choice(.color) orelse return];
    const dpis = caps.caps.resolutions[@backingInt(mode)].items;
    var index: usize = 0;
    for (dpis, 0..) |dpi, i| {
        var caption: [26]u8 = undefined;
        const label = std.fmt.bufPrint(&caption, "{d} dpi", .{dpi}) catch continue;
        const name = win.utf16(heap, label) catch continue;
        defer heap.free(name);
        comboAdd(.dpi, name);
        if (dpi == preferred or (dpi == 300 and dpis[index] != preferred)) index = i;
    }
    if (dpis.len > 0) {
        comboSelect(.dpi, index);
        selected_dpi = dpis[index];
    }
}

fn settings(caps: escl.Capabilities) void {
    comboClear(.area);
    comboClear(.color);
    areas[0] = caps.area;
    comboAdd(.area, wide("Entire scan area"));
    var index: usize = 1;
    const presets = .{
        .{ 2550, 3300, "Letter (8.5 x 11 in)" },  .{ 2481, 3508, "A4 (210 x 297 mm)" },
        .{ 1200, 1800, "4 x 6 in (10 x 15 cm)" }, .{ 1500, 2100, "5 x 7 in (13 x 18 cm)" },
    };
    inline for (presets) |preset| {
        if (preset[0] <= caps.area.width and preset[1] <= caps.area.height) {
            areas[index] = .{ .width = preset[0], .height = preset[1] };
            comboAdd(.area, wide(preset[2]));
            index += 1;
        }
    }
    comboSelect(.area, 0);
    index = 0;
    for (std.meta.tags(escl.Mode)) |mode| {
        if (caps.resolutions[@backingInt(mode)].items.len == 0) continue;
        modes[index] = mode;
        index += 1;
        comboAdd(.color, mode.label());
    }
    comboSelect(.color, 0);
    resolutions(300);
}

fn launch(task: *Task) !void {
    const thread = c.CreateThread(null, 0, worker, task, 0, null) orelse return error.CannotStartWorker;
    _ = c.CloseHandle(thread);
}

fn loadCaps(index: usize) !void {
    const task = try Task.create(.capabilities);
    errdefer task.destroy();
    const a = task.arena.allocator();
    task.name = try a.dupe(u8, scanners.items[index].name);
    task.url = try escl.Url.parseUrl(a, scanners.items[index].address);
    capability_generation += 1;
    task.generation = capability_generation;
    try launch(task);
    selected = index;
    comboSelect(.scanner, index);
    loading = true;
    status("Loading scanner settings...");
    sync();
}

fn updateScannerList() void {
    comboClear(.scanner);
    for (scanners.items) |scanner| {
        const name = win.utf16(heap, scanner.name) catch continue;
        defer heap.free(name);
        comboAdd(.scanner, name);
    }
    if (selected) |index| comboSelect(.scanner, index);
}

fn addScanner(name: []const u8, address: []const u8, manual: bool) !void {
    var arena = std.heap.ArenaAllocator.init(heap);
    defer arena.deinit();
    const url = try escl.Url.parseUrl(arena.allocator(), address);
    for (scanners.items, 0..) |*scanner, index| {
        const same_host = std.ascii.eqlIgnoreCase(scanner.host, url.host);
        if (!same_host and !win.eql(u8, scanner.name, name)) continue;
        if (manual) {
            try loadCaps(index);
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
    updateScannerList();
    record(address);
    if (manual or selected == null) loadCaps(scanners.items.len - 1) catch |err| {
        record(@errorName(err));
        status("Could not load scanner settings");
    };
}

fn addManual() !void {
    var buffer: [2050]u16 = undefined;
    _ = c.GetWindowTextW(ctrl(.address), &buffer, buffer.len);
    const entered = try win.utf8(heap, @ptrCast(&buffer));
    defer heap.free(entered);
    const address = std.mem.trim(u8, entered, " \t\r\n");
    if (address.len == 0) return;
    var arena = std.heap.ArenaAllocator.init(heap);
    defer arena.deinit();
    const a = arena.allocator();
    const url = try escl.Url.parseUrl(a, address);
    try addScanner(try std.fmt.allocPrint(a, "Manual - {s}", .{url.host}), address, true);
    text(ctrl(.address), "");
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
    updateScannerList();
    for ([_]Id{ .color, .area, .dpi }) |id| comboClear(id);
    discovery.start(window);
    status("Looking for scanners...");
    sync();
}

fn scan(append: bool) !void {
    if (busy != null or loading) return;
    const caps = caps_task orelse return;
    const color = modes[choice(.color) orelse return];
    const index = choice(.dpi) orelse return;
    const area = areas[choice(.area) orelse return];
    if (!append and !saved and message(wide("Start a new document?"), "The current document has not been saved. Replace it after the new scan succeeds?", c.MB_YESNO | c.MB_DEFBUTTON2 | c.MB_ICONQUESTION) != c.IDYES) return;
    const task = try Task.create(.scan);
    errdefer task.destroy();
    task.url = caps.url;
    task.area = area;
    task.mode = color;
    task.dpi = caps.caps.resolutions[@backingInt(color)].items[index];
    task.append = append;
    task.xml = try escl.settings(task.arena.allocator(), area, task.dpi, color, caps.caps);
    try launch(task);
    scan_area = area;
    busy = .scan;
    _ = c.SetTimer(window, 1, 45, null);
    status("Starting scan...");
    sync();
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
    status("Saving document...");
    sync();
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
    const a = task.arena.allocator();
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
            const path = try candidate.endpoint(a, "ScannerCapabilities");
            const reply = escl.request(a, candidate, path, null, 8000, null, null) catch |err| {
                last = err;
                continue;
            };
            if (reply.status == 200) {
                task.xml = reply.data;
                task.caps = try escl.parse(a, reply.data);
                task.url = candidate;
                return;
            }
            last = error.ScannerCapabilitiesHttpError;
            task.detail = try std.fmt.allocPrint(a, "Scanner settings returned HTTP {d}", .{reply.status});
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
    const a = task.arena.allocator();
    const path = try task.url.endpoint(a, "ScanJobs");
    var created: escl.Response = undefined;
    for (0..10) |attempt| {
        created = try escl.request(a, task.url, path, task.xml, 30000, null, null);
        if (created.status == 200 or created.status == 201) break;
        if (attempt == 9 or (created.status != 409 and created.status != 503)) {
            task.detail = try std.fmt.allocPrint(a, "Scanner rejected the scan (HTTP {d}).", .{created.status});
            return error.ScanRejected;
        }
        c.Sleep(3000);
    }
    const path_next = try escl.documentPath(a, created.location, path);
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
                task.detail = try std.fmt.allocPrint(a, "Scanner returned HTTP {d} while retrieving the page.", .{next.status});
                return error.ScanTransferRejected;
            },
        }
    }
    return error.ScanTimedOut;
}

fn prepare(task: *Task, bytes: []const u8) !Page {
    const a = task.arena.allocator();
    var source = bytes;
    const is_pdf = image.isPdf(bytes);
    if (is_pdf) {
        const doc = try pdf.Document.open(bytes);
        defer doc.close();
        source = (try doc.render(a, 0, if (task.mode == .RGB24) 150 else task.dpi)).bytes;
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
            task.detail = try std.fmt.allocPrint(a, "Scanner returned {d} x {d} pixels. Expected approximately {d:.0} x {d:.0}.", .{ decoded.width, decoded.height, desired_w, desired_h });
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
    if (needs_conversion) source = try decoded.png(a, task.mode, task.dpi);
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

fn outputPath(a: A, task: *Task, index: usize, count: usize) ![:0]u16 {
    const stem = pathStem(task.filename);
    const extension = task.filename[stem.len..];
    const ext = if (std.ascii.eqlIgnoreCase(extension, suffix(task.output)) or
        (task.output == .jpeg and std.ascii.eqlIgnoreCase(extension, ".jpeg"))) extension else suffix(task.output);
    const target = if (count > 1)
        try std.fmt.allocPrint(a, "{s}-{d:0>3}{s}", .{ stem, index + 1, ext })
    else
        try std.fmt.allocPrint(a, "{s}{s}", .{ stem, ext });
    return win.utf16(a, target);
}

const Target = struct { path: [:0]const u16, replace: bool, temp: ?[:0]const u16 = null };

fn stage(a: A, target: *Target, bytes: []const u8) !void {
    const name = try win.utf8(a, target.path.ptr);
    const split = (std.mem.lastIndexOfAny(u8, name, "\\/") orelse return error.InvalidOutputPath) + 1;
    const dir = try win.utf16(a, name[0..split]);
    var filename: [260]u16 = undefined;
    if (c.GetTempFileNameW(dir.ptr, wide("esc"), 0, &filename) == 0) return error.CannotCreateTemporaryOutput;
    const temp = std.mem.span(@as([*:0]const u16, @ptrCast(&filename)));
    errdefer _ = c.DeleteFileW(temp.ptr);
    const path = try a.dupeSentinel(u16, temp, 0);
    try win.writeFile(path, bytes);
    target.temp = path;
}

fn exportDocument(task: *Task) !void {
    const a = task.arena.allocator();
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
    const targets = try a.alloc(Target, page_count);
    var replacements: usize = 0;
    for (targets, 0..) |*target, index| {
        const path = try outputPath(a, task, index, page_count);
        const replace = c.GetFileAttributesW(path.ptr) != c.INVALID_FILE_ATTRIBUTES;
        target.* = .{ .path = path, .replace = replace };
        if (replace) replacements += 1;
    }
    defer for (targets) |target| {
        if (target.temp) |temp| _ = c.DeleteFileW(temp.ptr);
    };
    if (replacements > 0) {
        const prompt = try std.fmt.allocPrint(a, "{d} output file(s) already exist. Replace them?", .{replacements});
        if (message(wide("Replace files?"), prompt, c.MB_YESNO | c.MB_DEFBUTTON2 | c.MB_ICONQUESTION) != c.IDYES) return error.SaveCancelled;
    }
    if (task.output == .pdf) {
        if (task.pages.len == 1 and image.isPdf(task.pages[0].data)) {
            try stage(a, &targets[0], task.pages[0].data);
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
            try stage(a, &targets[0], try writer.finish());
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
                    try stage(a, &targets[index], try exportImage(local, rendered.bytes, task.output, page.mode, 300, false));
                    index += 1;
                }
            } else {
                var scratch = std.heap.ArenaAllocator.init(heap);
                defer scratch.deinit();
                try stage(a, &targets[index], try exportImage(scratch.allocator(), page.data, task.output, page.mode, page.dpi, true));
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
        try std.fmt.allocPrint(a, "Saved to {s}", .{try win.utf8(a, targets[0].path.ptr)})
    else
        try std.fmt.allocPrint(a, "Saved {d} images", .{page_count});
}

fn appendPdfPage(writer: *pdf.Writer, a: A, bytes: []const u8, width: f32, height: f32, dpi: u32) !void {
    const decoded = try image.Image.open(bytes);
    defer decoded.close();
    const jpeg = image.jpegInfo(bytes);
    const data = if (pdf.pdfPng(bytes) or (jpeg != null and (jpeg.?.components == 1 or jpeg.?.components == 3)))
        bytes
    else
        try decoded.png(a, .RGB24, dpi);
    try writer.page(data, decoded.width, decoded.height, width, height);
}

fn exportImage(a: A, bytes: []const u8, output: Output, mode: escl.Mode, dpi: u32, allow_original: bool) ![]const u8 {
    if (allow_original and ((output == .jpeg and image.isJpeg(bytes)) or
        (output == .png and std.mem.startsWith(u8, bytes, image.png_signature)))) return bytes;
    const decoded = try image.Image.open(bytes);
    defer decoded.close();
    return switch (output) {
        .jpeg => decoded.jpeg(a, dpi),
        .png => decoded.png(a, mode, dpi),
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
            status("Scanner settings unavailable. Using A4 / 300 dpi defaults.");
            record(if (task.detail.len > 0) task.detail else @errorName(err));
        } else {
            status("Scanner ready");
            record("Scanner settings loaded");
        }
        sync();
        return;
    }
    defer task.destroy();
    if (task.job == .scan) _ = c.KillTimer(window, 1);
    busy = null;
    clearPartial();
    if (task.failure) |err| {
        if (err == error.SaveCancelled) {
            status("Save cancelled");
        } else {
            const title = if (task.job == .scan) wide("Scan failed") else wide("Save failed");
            status(if (task.job == .scan) "Scan failed" else "Save failed");
            const explanation = if (task.detail.len > 0) task.detail else @errorName(err);
            record(explanation);
            sync();
            _ = message(title, explanation, c.MB_ICONWARNING);
        }
    } else if (task.page) |page| {
        pages.ensureUnusedCapacity(heap, 1) catch {
            status("Not enough memory to store the scan");
            sync();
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
        var buffer: [90]u8 = undefined;
        const caption = std.fmt.bufPrint(&buffer, "Page {d} ready. Save or add another page.", .{pages.items.len}) catch "Page ready";
        status(caption);
        record(caption);
    } else {
        saved = true;
        status(task.detail);
        record(task.detail);
    }
    if (pending_reload) {
        pending_reload = false;
        if (selected) |index| loadCaps(index) catch |err| record(@errorName(err));
    }
    sync();
}

fn paint() void {
    var context: c.PAINTSTRUCT = undefined;
    const dc = c.BeginPaint(window, &context);
    defer _ = c.EndPaint(window, &context);
    _ = c.FillRect(dc, &context.rcPaint, c.GetSysColorBrush(c.COLOR_BTNFACE));
    _ = c.FillRect(dc, &canvas, c.GetSysColorBrush(c.COLOR_WINDOW));
    _ = c.FrameRect(dc, &canvas, c.GetSysColorBrush(c.COLOR_3DLIGHT));
    const preview = if (busy == .scan) (if (partial) |p| p.preview else null) else if (pages.items.len > 0) pages.items[page_index].preview else null;
    const w = canvas.right - canvas.left - 28;
    const h = canvas.bottom - canvas.top - 28;
    if (w <= 0 or h <= 0) return;
    if (preview != null or busy == .scan) {
        const width_f: f64 = @floatFromInt(if (preview) |p| p.width else scan_area.width);
        const height_f: f64 = @floatFromInt(if (preview) |p| p.height else scan_area.height);
        const scale = @min(@as(f64, @floatFromInt(w)) / width_f, @as(f64, @floatFromInt(h)) / height_f);
        const width: i32 = @intFromFloat(@round(width_f * scale));
        const height: i32 = @intFromFloat(@round(height_f * scale));
        const x = canvas.left + @divTrunc(canvas.right - canvas.left - width, 2);
        const y = canvas.top + @divTrunc(canvas.bottom - canvas.top - height, 2);
        const edge = if (busy == .scan and partial != null) partial.?.edge else @as(f32, 1);
        if (preview) |p| p.draw(dc, x, y, width, height, edge);
        if (busy == .scan) {
            var outline: c.RECT = .{ .left = x - 1, .top = y - 1, .right = x + width + 1, .bottom = y + height + 1 };
            _ = c.FrameRect(dc, &outline, c.GetSysColorBrush(c.COLOR_3DSHADOW));
            const line_y = if (partial != null)
                y + @as(i32, @intFromFloat(@as(f32, @floatFromInt(height)) * edge))
            else
                y + @as(i32, @intCast((c.GetTickCount64() / 16) % @as(u64, @intCast(@max(1, height)))));
            outline = .{ .left = x, .top = line_y, .right = x + width, .bottom = line_y + 2 };
            _ = c.FillRect(dc, &outline, c.GetSysColorBrush(c.COLOR_HIGHLIGHT));
        }
    } else {
        _ = c.SelectObject(dc, @ptrCast(font));
        _ = c.SetBkMode(dc, c.TRANSPARENT);
        var bounds = canvas;
        const caption = if (caps_task != null and !loading) wide("Ready to scan") else wide("Select a scanner or enter its address");
        _ = c.DrawTextW(dc, caption.ptr, @intCast(caption.len), &bounds, c.DT_CENTER | c.DT_VCENTER | c.DT_SINGLELINE);
    }
}

fn detailsProc(hwnd: c.HWND, msg: u32, wparam: c.WPARAM, lparam: c.LPARAM) callconv(.winapi) c.LRESULT {
    switch (msg) {
        c.WM_CREATE => {
            const args: *const c.CREATESTRUCTW = @ptrFromInt(@as(usize, @bitCast(lparam)));
            const child = CreateWindowExW(c.WS_EX_CLIENTEDGE, wide("EDIT"), @ptrCast(@alignCast(args.lpCreateParams)), c.WS_CHILD | c.WS_VISIBLE | c.ES_MULTILINE | c.ES_READONLY | c.ES_AUTOVSCROLL | c.WS_VSCROLL, 0, 0, 0, 0, hwnd, 1, instance, null);
            _ = c.SendMessageW(child, c.WM_SETFONT, @intFromPtr(font), 0);
            _ = c.SendMessageW(child, c.EM_SETSEL, 0, 0);
            return 0;
        },
        c.WM_SIZE => {
            const size: usize = @bitCast(lparam);
            move(c.GetDlgItem(hwnd, 1), 0, 0, @intCast(size & 0xffff), @intCast((size >> 16) & 0xffff));
            return 0;
        },
        else => return c.DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

fn showDetails(title: [:0]const u16, content: []const u8) void {
    const value = win.utf16(heap, content) catch return;
    defer heap.free(value);
    if (c.CreateWindowExW(c.WS_EX_TOOLWINDOW, wide("eScanDetails"), title.ptr, c.WS_OVERLAPPEDWINDOW | c.WS_VISIBLE, c.CW_USEDEFAULT, c.CW_USEDEFAULT, 720, 520, window, null, instance, value.ptr) == null) return;
}

fn command(id: Id, notification: usize) !void {
    switch (id) {
        .scanner => if (notification == c.CBN_SELCHANGE) {
            if (choice(.scanner)) |index| try loadCaps(index);
        },
        .address, .area => {},
        .dpi => if (notification == c.CBN_SELCHANGE) {
            if (caps_task) |caps| {
                const mode = modes[choice(.color) orelse return];
                selected_dpi = caps.caps.resolutions[@backingInt(mode)].items[choice(.dpi) orelse return];
            }
        },
        .color => if (notification == c.CBN_SELCHANGE) resolutions(selected_dpi),
        .add => try addManual(),
        .refresh => if (busy == null) refresh(),
        .retry => if (selected) |index| try loadCaps(index),
        .info => if (caps_task) |task| showDetails(wide("Scanner info"), if (task.xml.len > 0) task.xml else "Scanner capabilities unavailable."),
        .details => showDetails(wide("Details"), log.items),
        .scan => try scan(false),
        .add_page => try scan(pages.items.len > 0),
        .save => try save(),
        .previous => if (page_index > 0 and busy == null) {
            page_index -= 1;
            sync();
        },
        .next => if (page_index + 1 < pages.items.len and busy == null) {
            page_index += 1;
            sync();
        },
    }
}

fn procedure(hwnd: c.HWND, msg: u32, wparam: c.WPARAM, lparam: c.LPARAM) callconv(.winapi) c.LRESULT {
    if (discovery.handle(msg, wparam, lparam)) return 0;
    switch (msg) {
        c.WM_CREATE => {
            window = hwnd;
            createControls();
            discovery.start(hwnd);
            return 0;
        },
        c.WM_GETMINMAXINFO => {
            const limits: *c.MINMAXINFO = @ptrFromInt(@as(usize, @bitCast(lparam)));
            limits.ptMinTrackSize = .{ .x = 655, .y = 500 };
            return 0;
        },
        c.WM_SIZE => {
            const size: usize = @bitCast(lparam);
            if (wparam != c.SIZE_MINIMIZED) layout(@intCast(size & 0xffff), @intCast((size >> 16) & 0xffff));
            return 0;
        },
        c.WM_PAINT => {
            paint();
            return 0;
        },
        c.WM_ERASEBKGND => return 1,
        c.WM_TIMER => {
            if (busy == .scan and partial == null) _ = c.InvalidateRect(hwnd, &canvas, 0);
            return 0;
        },
        c.WM_COMMAND => {
            const value: u16 = @truncate(wparam);
            if (value >= @backingInt(Id.scanner) and value <= @backingInt(Id.next)) {
                command(@fromBackingInt(@intCast(value)), (wparam >> 16) & 0xffff) catch |err| {
                    record(@errorName(err));
                    _ = message(wide("eScan"), @errorName(err), c.MB_ICONWARNING);
                };
                return 0;
            }
        },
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
                status(bytes[0..wparam]);
                record(bytes[0..wparam]);
            }
            return 0;
        },
        partial_message => {
            const preview: *Partial = @ptrFromInt(@as(usize, @bitCast(lparam)));
            clearPartial();
            if (busy == .scan) {
                partial = preview;
                _ = c.InvalidateRect(hwnd, &canvas, 0);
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
            c.PostQuitMessage(0);
            return 0;
        },
        else => {},
    }
    return c.DefWindowProcW(hwnd, msg, wparam, lparam);
}

pub fn main() void {
    image.startup() catch {
        _ = c.MessageBoxW(null, wide("Could not initialize Windows imaging."), wide("eScan"), c.MB_ICONERROR);
        return;
    };
    instance = c.GetModuleHandleW(null);
    const icc: c.INITCOMMONCONTROLSEX = .{ .dwSize = @sizeOf(c.INITCOMMONCONTROLSEX), .dwICC = c.ICC_PROGRESS_CLASS | c.ICC_STANDARD_CLASSES };
    _ = c.InitCommonControlsEx(@constCast(&icc));
    var ws: c.WSADATA = undefined;
    _ = c.WSAStartup(0x0202, &ws);
    var wc = std.mem.zeroes(c.WNDCLASSW);
    wc.lpfnWndProc = procedure;
    wc.hInstance = instance;
    wc.hCursor = c.LoadCursorW(null, @ptrFromInt(32512));
    wc.hIcon = c.LoadIconW(null, @ptrFromInt(32512));
    wc.lpszClassName = wide("eScanWindow");
    if (c.RegisterClassW(&wc) == 0) return;
    wc.lpfnWndProc = detailsProc;
    wc.lpszClassName = wide("eScanDetails");
    _ = c.RegisterClassW(&wc);
    const hwnd = c.CreateWindowExW(0, wide("eScanWindow"), wide("eScan"), c.WS_OVERLAPPEDWINDOW | c.WS_CLIPCHILDREN, c.CW_USEDEFAULT, c.CW_USEDEFAULT, 975, 730, null, null, instance, null) orelse return;
    _ = c.ShowWindow(hwnd, c.SW_SHOW);
    _ = c.UpdateWindow(hwnd);
    var msg: c.MSG = undefined;
    while (c.GetMessageW(&msg, null, 0, 0) > 0) {
        if (msg.message == c.WM_KEYDOWN and (msg.hwnd == hwnd or c.IsChild(hwnd, msg.hwnd) != 0)) {
            const control = c.GetKeyState(c.VK_CONTROL) < 0;
            const key = msg.wParam;
            if (control and (key == c.VK_RETURN or key == 'S')) {
                const action: Id = if (key == 'S') .save else if (pages.items.len == 0) .scan else .add_page;
                _ = c.SendMessageW(hwnd, c.WM_COMMAND, @backingInt(action), 0);
                continue;
            }
            if (!control and key == c.VK_RETURN and msg.hwnd == ctrl(.address)) {
                _ = c.SendMessageW(hwnd, c.WM_COMMAND, @backingInt(Id.add), 0);
                continue;
            }
        }
        if (c.IsDialogMessageW(hwnd, &msg) != 0) continue;
        _ = c.TranslateMessage(&msg);
        _ = c.DispatchMessageW(&msg);
    }
}
