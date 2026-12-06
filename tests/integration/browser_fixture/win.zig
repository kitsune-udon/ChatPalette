//! Pure-Zig Win32/WinHTTP/Toolhelp/IPHelper declarations and fixture process driver (zero `@cImport`).
const std = @import("std");
const support = @import("tool_support");
const files = support.files;
const process = support.process;
const harness = @import("../harness.zig");
pub const test_abi = @import("../test_win_abi.zig");
pub const desktop_win = @import("desktop_win");
pub const w = desktop_win.api;
pub const win_core = @import("win_abi_core");

pub const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const allocator = std.heap.c_allocator;

pub const Child = struct {
    managed: process.Child,
    pid: u32,
    path: []const u8,

    pub fn start(argv: []const []const u8, cwd: []const u8, visible: bool) !Child {
        const managed = try process.Child.start(allocator, argv, .{ .cwd = cwd, .visible = visible });
        return .{
            .managed = managed,
            .pid = managed.pid,
            .path = argv[0],
        };
    }

    pub fn deinit(self: Child) void {
        self.managed.stop() catch {};
        self.managed.close();
    }

    pub fn running(self: Child) bool {
        const handle: win_core.HANDLE = @ptrCast(self.managed.handle);
        return win_core.WaitForSingleObject(handle, 0) == win_core.WAIT_TIMEOUT and win_core.GetProcessId(handle) == self.pid;
    }

    pub fn owned(self: Child, hwnd: win_core.HWND, class: []const u16) bool {
        return self.running() and hwnd != null and windowPid(hwnd) == self.pid and classIs(hwnd, class);
    }

    pub fn foreground(self: Child, hwnd: win_core.HWND, class: []const u16) !void {
        if (!self.owned(hwnd, class)) return error.FixtureWindowOwnership;
        if (hwnd != win_core.GetForegroundWindow()) return error.FixtureForegroundChanged;
    }

    pub fn supervised(self: Child) harness.SupervisedProcess {
        const handle: win_core.HANDLE = @ptrCast(self.managed.handle);
        return harness.SupervisedProcess.init(self.pid, handle);
    }

    pub fn waitWindow(self: Child, class: []const u16, visible: bool, timeout: u32) !win_core.HWND {
        const Ctx = struct {
            child: Child,
            class: []const u16,
            visible: bool,
            fn probe(ctx: @This()) !?win_core.HWND {
                if (ctx.child.window(ctx.class, ctx.visible)) |found| return found;
                return null;
            }
        };
        return harness.pollUntil(
            win_core.HWND,
            timeout,
            harness.default_poll_ms,
            error.FixtureWindowMissing,
            self.supervised(),
            Ctx{ .child = self, .class = class, .visible = visible },
            Ctx.probe,
        ) catch |err| switch (err) {
            error.ProductExitedEarly => return error.FixtureWindowMissing,
            else => return err,
        };
    }

    pub fn window(self: Child, class: []const u16, visible: bool) win_core.HWND {
        if (!self.running()) return null;
        var search = WindowSearch{ .pid = self.pid, .class = class, .visible = visible };
        _ = test_abi.EnumWindows(findWindow, @bitCast(@intFromPtr(&search)));
        return if (search.multiple) null else search.match;
    }

    pub fn activate(self: Child, hwnd: win_core.HWND, class: []const u16) !void {
        if (!self.owned(hwnd, class) or win_core.IsWindowVisible(hwnd) == 0) return error.FixtureWindowOwnership;
        harness.activateOwnedWindow(@ptrCast(hwnd), self.pid, 500) catch |err| return switch (err) {
            error.ForeignProductProcess, error.WindowNotReady => error.FixtureWindowOwnership,
            error.WindowNotForeground => error.FixtureForegroundChanged,
            else => error.FixtureForegroundChanged,
        };
        try self.foreground(hwnd, class);
    }

    pub fn post(self: Child, hwnd: win_core.HWND, class: []const u16, message: u32, a: w.WPARAM, b: w.LPARAM) !void {
        if (!self.owned(hwnd, class)) return error.FixtureWindowOwnership;
        if (w.PostMessageW(hwnd, message, a, b) == 0) return error.FixtureWindowMessage;
    }

    pub fn waitForDispatch(self: Child, hwnd: win_core.HWND, class: []const u16) !void {
        if (!self.owned(hwnd, class)) return error.FixtureWindowOwnership;
        harness.synchronizeHost(@ptrCast(hwnd), self.pid) catch |err| return switch (err) {
            error.ForeignProductProcess => error.FixtureWindowOwnership,
            else => error.FixtureHostNotResponding,
        };
    }

    pub fn waitExit(self: Child, timeout_ms: u32) bool {
        return win_core.WaitForSingleObject(@ptrCast(self.managed.handle), timeout_ms) == win_core.WAIT_OBJECT_0;
    }

    pub fn closeGracefully(self: Child, class: []const u16) !u32 {
        const handle: win_core.HANDLE = @ptrCast(self.managed.handle);
        if (self.running()) {
            const hwnd = self.window(class, true) orelse self.window(class, false) orelse return error.FixtureWindowMissing;
            try self.post(hwnd, class, w.WM_CLOSE, 0, 0);
        }
        if (win_core.WaitForSingleObject(handle, 6000) != win_core.WAIT_OBJECT_0) return error.FixtureProcessDidNotExit;
        var code: u32 = undefined;
        if (win_core.GetExitCodeProcess(handle, &code) == 0) return error.FixtureProcessStatus;
        return code;
    }

    pub fn finishJob(self: Child) !void {
        self.managed.stop() catch |err| return switch (err) {
            error.TestJobDidNotExit => error.FixtureJobDidNotExit,
            error.CouldNotTerminateTestJob => error.FixtureJobTermination,
            else => error.FixtureJobStatus,
        };
    }
};

const WindowSearch = struct {
    pid: u32,
    class: []const u16,
    visible: bool,
    match: win_core.HWND = null,
    multiple: bool = false,
};

fn findWindow(hwnd: win_core.HWND, data: isize) callconv(.winapi) win_core.BOOL {
    const self: *WindowSearch = @ptrFromInt(@as(usize, @bitCast(data)));
    if (windowPid(hwnd) != self.pid or !classIs(hwnd, self.class) or (self.visible and win_core.IsWindowVisible(hwnd) == 0)) return 1;
    if (self.match != null) {
        self.multiple = true;
        return 0;
    }
    self.match = hwnd;
    return 1;
}

pub fn windowPid(hwnd: win_core.HWND) u32 {
    return if (hwnd != null) harness.windowPid(@ptrCast(hwnd)) else 0;
}

pub fn processName(alloc: std.mem.Allocator, pid: u32) ?[]const u8 {
    const handle = win_core.OpenProcess(win_core.PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) orelse return null;
    defer _ = win_core.CloseHandle(handle);
    const path = files.queryProcessImageW(allocator, @ptrCast(handle)) catch return null;
    defer allocator.free(path);
    const name = if (std.mem.lastIndexOfScalar(u16, path, '\\')) |separator| path[separator + 1 ..] else path;
    return std.unicode.utf16LeToUtf8Alloc(alloc, name) catch null;
}

fn classIs(hwnd: win_core.HWND, class: []const u16) bool {
    var buffer: [128]u16 = undefined;
    const n = w.GetClassNameW(hwnd, &buffer, buffer.len);
    return n > 0 and std.mem.eql(u16, class, buffer[0..@intCast(n)]);
}

pub fn number(hwnd: win_core.HWND) usize {
    return if (hwnd) |value| @intFromPtr(value) else 0;
}

pub fn ownsLocalListener(owner: Child, port: u16) !bool {
    if (!owner.running() or port == 0) return false;
    var needed: u32 = 0;
    const class = test_abi.TCP_TABLE_OWNER_PID_LISTENER;
    if (test_abi.GetExtendedTcpTable(null, &needed, 0, test_abi.AF_INET, class, 0) != win_core.ERROR_INSUFFICIENT_BUFFER or needed > 1024 * 1024)
        return error.FixtureListenerTable;
    for (0..4) |_| {
        const buffer = try allocator.alignedAlloc(u8, .of(test_abi.MIB_TCPTABLE_OWNER_PID), needed);
        defer allocator.free(buffer);
        const status = test_abi.GetExtendedTcpTable(buffer.ptr, &needed, 0, test_abi.AF_INET, class, 0);
        if (status == win_core.ERROR_INSUFFICIENT_BUFFER) {
            if (needed == 0 or needed > 1024 * 1024) return error.FixtureListenerTable;
            continue;
        }
        if (status != 0) return error.FixtureListenerTable;
        const table: *const test_abi.MIB_TCPTABLE_OWNER_PID = @ptrCast(buffer.ptr);
        const offset = @offsetOf(test_abi.MIB_TCPTABLE_OWNER_PID, "table");
        const used = @min(@as(usize, needed), buffer.len);
        if (used < offset or table.dwNumEntries > (used - offset) / @sizeOf(test_abi.MIB_TCPROW_OWNER_PID)) return error.FixtureListenerTable;
        const rows: [*]const test_abi.MIB_TCPROW_OWNER_PID = @ptrCast(&table.table);
        for (rows[0..table.dwNumEntries]) |row| {
            if (row.dwLocalAddr == 0x0100007f and @byteSwap(@as(u16, @truncate(row.dwLocalPort))) == port)
                return row.dwOwningPid == owner.pid and owner.running();
        }
        return false;
    }
    return error.FixtureListenerTable;
}

pub const clearModifiers = harness.clearModifiers;

pub const Keyboard = struct {
    held: [256]bool = @splat(false),

    pub fn send(self: *Keyboard, owner: Child, hwnd: win_core.HWND, class: []const u16, keys: []const i16) !void {
        if (keys.len == 0 or keys.len > 64) return error.BadFixtureKey;
        var events: [64]win_core.INPUT = undefined;
        for (keys, events[0..keys.len]) |key, *event| event.* = try keyboardEvent(key);
        try owner.foreground(hwnd, class);
        const written = win_core.SendInput(@intCast(keys.len), &events, @sizeOf(win_core.INPUT));
        for (keys[0..written]) |key| self.held[@abs(key)] = key > 0;
        if (written != keys.len) return error.FixtureKeyboardIncomplete;
    }

    pub fn release(self: *Keyboard, owner: Child, hwnd: win_core.HWND, class: []const u16) !void {
        var keys: [64]i16 = undefined;
        var n: usize = 0;
        for ([_]bool{ false, true }) |modifiers| {
            for (self.held, 0..) |held, key| {
                if (held and modifiers == (key == win_core.VK_LCONTROL or key == win_core.VK_LMENU or key == win_core.VK_LSHIFT)) {
                    if (n == keys.len) return error.FixtureKeyboardIncomplete;
                    keys[n] = -@as(i16, @intCast(key));
                    n += 1;
                }
            }
        }
        if (n == 0) return;
        try owner.activate(hwnd, class);
        try self.send(owner, hwnd, class, keys[0..n]);
    }
};

fn keyboardEvent(key: i16) !win_core.INPUT {
    if (key == 0 or @abs(key) > 255) return error.BadFixtureKey;
    return harness.keyboardInput(@abs(key), 0, if (key < 0) win_core.KEYEVENTF_KEYUP else 0);
}

pub fn supportMenuTracked(owner: Child, hwnd: win_core.HWND, class: []const u16) bool {
    if (owner.foreground(hwnd, class)) |_| {} else |_| return false;
    const thread = win_core.GetWindowThreadProcessId(hwnd, null);
    var info = std.mem.zeroes(test_abi.GUITHREADINFO);
    info.cbSize = @sizeOf(test_abi.GUITHREADINFO);
    return test_abi.GetGUIThreadInfo(thread, &info) != 0 and info.hwndMenuOwner == hwnd and info.flags & test_abi.GUI_INMENUMODE != 0;
}

pub fn text(alloc: std.mem.Allocator, owner: Child, control: win_core.HWND) ![]const u8 {
    if (control == null or !owner.running() or windowPid(control) != owner.pid) return error.FixtureWindowOwnership;
    const content = try alloc.alloc(u16, 8192);
    defer alloc.free(content);
    var written: w.DWORD_PTR = 0;
    if (w.SendMessageTimeoutW(control, w.WM_GETTEXT, content.len, @bitCast(@intFromPtr(content.ptr)), w.SMTO_ABORTIFHUNG, 1500, &written) == 0 or written >= content.len)
        return error.FixtureWindowText;
    return std.unicode.utf16LeToUtf8Alloc(alloc, content[0..written]);
}

pub fn placePointer(owner: Child, hwnd: win_core.HWND, class: []const u16, point: win_core.POINT) !void {
    try owner.foreground(hwnd, class);
    if (w.GetAncestor(test_abi.WindowFromPhysicalPoint(point), w.GA_ROOT) != hwnd) return error.FixturePointerTarget;
    if (win_core.SetPhysicalCursorPos(point.x, point.y) == 0) return error.FixturePointerTarget;
}

pub const MouseProof = struct {
    button: usize = 0,
    before: ?win_core.POINT = null,
    target: ?win_core.POINT = null,
    observed: ?win_core.POINT = null,
    hit: usize = 0,
    foreground_capture: usize = 0,
    button_thread_capture: usize = 0,
    events_sent: u32 = 0,
};

pub fn clickStop(browser: Child, browser_window: win_core.HWND, browser_class: []const u16, app: Child, overlay: win_core.HWND, overlay_class: []const u16, stop_id: c_int, proof: *MouseProof) !void {
    try browser.foreground(browser_window, browser_class);
    if (!app.owned(overlay, overlay_class) or win_core.IsWindowVisible(overlay) == 0) return error.FixtureWindowOwnership;
    const button = w.GetDlgItem(overlay, stop_id);
    proof.button = number(button);
    const dpi = test_abi.SetThreadDpiAwarenessContext(w.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) orelse return error.FixtureDpiContext;
    defer _ = test_abi.SetThreadDpiAwarenessContext(dpi);
    var bounds: win_core.RECT = undefined;
    if (windowPid(button) != app.pid or w.GetAncestor(button, w.GA_ROOT) != overlay or
        !classIs(button, wide("Button")) or w.IsWindowEnabled(button) == 0 or win_core.IsWindowVisible(button) == 0 or w.GetWindowRect(button, &bounds) == 0)
        return error.FixtureStopButton;
    const center: win_core.POINT = .{ .x = @divTrunc(bounds.left + bounds.right, 2), .y = @divTrunc(bounds.top + bounds.bottom, 2) };
    proof.target = center;
    var actual: win_core.POINT = undefined;
    if (w.GetPhysicalCursorPos(&actual) == 0) return error.FixtureCursorPosition;
    proof.before = actual;
    if (test_abi.WindowFromPhysicalPoint(center) != button or win_core.SetPhysicalCursorPos(center.x, center.y) == 0) return error.FixturePointerTarget;
    win_core.Sleep(35);
    try browser.foreground(browser_window, browser_class);
    if (!app.owned(overlay, overlay_class) or windowPid(button) != app.pid or w.IsWindowEnabled(button) == 0) return error.FixturePointerTarget;
    proof.foreground_capture = number(try captureWindow(0));
    proof.button_thread_capture = number(try captureWindow(win_core.GetWindowThreadProcessId(button, null)));
    if ((proof.foreground_capture != 0 and proof.foreground_capture != proof.button) or
        (proof.button_thread_capture != 0 and proof.button_thread_capture != proof.button) or win_core.GetAsyncKeyState(w.VK_LBUTTON) < 0)
        return error.FixtureMouseCaptured;
    if (w.GetPhysicalCursorPos(&actual) == 0) return error.FixtureCursorPosition;
    proof.observed = actual;
    proof.hit = number(test_abi.WindowFromPhysicalPoint(actual));
    if (actual.x != center.x or actual.y != center.y or proof.hit != proof.button) return error.FixturePointerTarget;
    const normalized = win_core.POINT{
        .x = try absoluteCoordinate(actual.x, test_abi.GetSystemMetrics(test_abi.SM_XVIRTUALSCREEN), test_abi.GetSystemMetrics(test_abi.SM_CXVIRTUALSCREEN)),
        .y = try absoluteCoordinate(actual.y, test_abi.GetSystemMetrics(test_abi.SM_YVIRTUALSCREEN), test_abi.GetSystemMetrics(test_abi.SM_CYVIRTUALSCREEN)),
    };
    var events = [_]win_core.INPUT{
        mouseEvent(normalized, test_abi.MOUSEEVENTF_MOVE | test_abi.MOUSEEVENTF_ABSOLUTE | test_abi.MOUSEEVENTF_VIRTUALDESK),
        mouseEvent(.{ .x = 0, .y = 0 }, w.MOUSEEVENTF_LEFTDOWN),
        mouseEvent(.{ .x = 0, .y = 0 }, w.MOUSEEVENTF_LEFTUP),
    };
    try browser.foreground(browser_window, browser_class);
    const written = win_core.SendInput(events.len, &events, @sizeOf(win_core.INPUT));
    proof.events_sent = written;
    if (written == 2 and app.owned(overlay, overlay_class) and win_core.GetForegroundWindow() == browser_window)
        _ = win_core.SendInput(1, &events[2], @sizeOf(win_core.INPUT));
    if (written != events.len) return error.FixtureMouseIncomplete;
}

fn captureWindow(thread: u32) !win_core.HWND {
    var info = std.mem.zeroes(test_abi.GUITHREADINFO);
    info.cbSize = @sizeOf(test_abi.GUITHREADINFO);
    if (test_abi.GetGUIThreadInfo(thread, &info) == 0) return error.FixtureMouseCaptureCheck;
    return info.hwndCapture;
}

fn absoluteCoordinate(pixel: i32, origin: i32, size: i32) !i32 {
    const relative = @as(i64, pixel) - origin;
    if (size <= 0 or size > 65536 or relative < 0 or relative >= size) return error.FixtureVirtualDesktop;
    return @intCast(@divTrunc((relative * 2 + 1) * 65536, @as(i64, size) * 2));
}

fn mouseEvent(point: win_core.POINT, flags: u32) win_core.INPUT {
    var event = std.mem.zeroes(win_core.INPUT);
    event.type = w.INPUT_MOUSE;
    event.u.mi.dx = point.x;
    event.u.mi.dy = point.y;
    event.u.mi.dwFlags = flags;
    return event;
}

test "fixture keyboard rejects invalid keys and encodes only the requested release" {
    try std.testing.expectError(error.BadFixtureKey, keyboardEvent(0));
    try std.testing.expectError(error.BadFixtureKey, keyboardEvent(256));
    try std.testing.expectError(error.BadFixtureKey, keyboardEvent(std.math.minInt(i16)));
    const release_event = try keyboardEvent(-27);
    try std.testing.expectEqual(@as(u16, 27), release_event.u.ki.wVk);
    try std.testing.expectEqual(@as(u32, win_core.KEYEVENTF_KEYUP), release_event.u.ki.dwFlags);
}

test "absolute mouse moves preserve pixels on a virtual desktop with a negative origin" {
    const origin = -1600;
    const width = 4160;
    for ([_]i32{ origin, -1, 0, 20, 2559 }) |pixel| {
        const normalized = try absoluteCoordinate(pixel, origin, width);
        try std.testing.expectEqual(pixel, origin + @divTrunc(normalized * width, 65536));
    }
    try std.testing.expectError(error.FixtureVirtualDesktop, absoluteCoordinate(-1601, origin, width));
    try std.testing.expectError(error.FixtureVirtualDesktop, absoluteCoordinate(2560, origin, width));
}

test "a missing HWND or a different process identity blocks input and debugging access" {
    const h = test_abi.GetCurrentProcess().?;
    const pid = win_core.GetCurrentProcessId();
    const owner = Child{
        .managed = process.Child.fromHandleForTest(@ptrCast(h), pid),
        .pid = pid,
        .path = "",
    };
    var keyboard: Keyboard = .{};
    try std.testing.expectError(error.FixtureWindowOwnership, keyboard.send(owner, null, wide("Chrome_WidgetWin_1"), &.{27}));
    try std.testing.expect(!keyboard.held[27]);
    try std.testing.expect(!try ownsLocalListener(owner, 0));
    var server = try (try std.net.Address.parseIp4("127.0.0.1", 0)).listen(.{});
    defer server.deinit();
    const port = server.listen_address.getPort();
    try std.testing.expect(try ownsLocalListener(owner, port));
    var other = owner;
    other.pid +%= 1;
    try std.testing.expect(!try ownsLocalListener(other, port));
}
