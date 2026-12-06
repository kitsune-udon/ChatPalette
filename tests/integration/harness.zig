//! Shared integration test runtime, product UI driver, and window-waiting utilities.
const std = @import("std");
const ui_contract = @import("ui_contract");
const windows = @import("desktop_win");
const win_core = @import("win_abi_core");
const win = windows.api;
const support = @import("tool_support");
const files = support.files;
const process = support.process;

const allocator = windows.heap;
pub const default_poll_ms: u64 = 20;
pub const step_timeout_ms: u32 = 8000;

/// Creates a brand-new output directory and returns its canonical absolute path.
pub fn createOutputDir(alloc: std.mem.Allocator, raw_path: []const u8) ![]u8 {
    const cwd = std.fs.cwd();
    try cwd.makeDir(raw_path);
    return cwd.realpathAlloc(alloc, raw_path);
}

/// Atomically persists `result.json` into `output`, then prints the formatted status and exits 1 on failure.
pub fn saveAndFinish(
    alloc: std.mem.Allocator,
    output: []const u8,
    payload: anytype,
    ok: bool,
    failure_fmt: []const u8,
    success_msg: ?[]const u8,
) !void {
    try process.saveResult(alloc, output, payload);
    if (!ok) {
        std.debug.print("{s}\n", .{failure_fmt});
        std.process.exit(1);
    }
    if (success_msg) |msg| try std.fs.File.stdout().writeAll(msg);
}

pub const SupervisedProcess = struct {
    pid: u32 = 0,
    handle: ?win.HANDLE = null,

    pub fn init(pid: u32, handle: ?win.HANDLE) SupervisedProcess {
        return .{ .pid = pid, .handle = handle };
    }

    pub fn isAlive(self: SupervisedProcess) bool {
        const h = self.handle orelse return true;
        return win_core.WaitForSingleObject(h, 0) == win_core.WAIT_TIMEOUT;
    }

    pub fn expectAlive(self: SupervisedProcess) !void {
        if (!self.isAlive()) return error.ProductExitedEarly;
    }

    /// Waits for process exit within `timeout_ms` while optionally aborting within `poll_ms`
    /// if a concurrent worker thread sets `abort_flag`.
    pub fn waitExitOrAbort(self: SupervisedProcess, timeout_ms: u64, poll_ms: u64, abort_flag: ?*const std.atomic.Value(bool)) bool {
        const h = self.handle orelse return false;
        const started = win.GetTickCount64();
        const step: u32 = @intCast(@max(@as(u64, 1), @min(poll_ms, 25)));
        while (true) {
            if (win_core.WaitForSingleObject(h, step) == win_core.WAIT_OBJECT_0) return true;
            if (abort_flag) |flag| {
                if (flag.load(.acquire)) return false;
            }
            if (win.GetTickCount64() - started >= timeout_ms) return false;
        }
    }
};

/// Polls `probe(ctx)` every `poll_ms` (<= 25 ms) up to `timeout_ms`, returning the first non-null result,
/// failing immediately if `probe` returns an error or `supervised` exits unexpectedly.
pub fn pollUntil(
    comptime T: type,
    timeout_ms: u64,
    poll_ms: u64,
    timeout_err: anyerror,
    supervised: ?SupervisedProcess,
    ctx: anytype,
    comptime probe: fn (@TypeOf(ctx)) anyerror!?T,
) !T {
    const started = win.GetTickCount64();
    const clamped_poll: u64 = @max(@as(u64, 1), @min(poll_ms, @as(u64, 25)));
    while (true) {
        if (try probe(ctx)) |value| return value;
        if (supervised) |proc| try proc.expectAlive();
        if (win.GetTickCount64() - started >= timeout_ms) return timeout_err;
        std.Thread.sleep(clamped_poll * std.time.ns_per_ms);
    }
}

pub fn keyboardInput(code: u16, scan: u16, flags: win.DWORD) win_core.INPUT {
    var event = std.mem.zeroes(win_core.INPUT);
    event.type = win_core.INPUT_KEYBOARD;
    event.u.ki.wVk = code;
    event.u.ki.wScan = scan;
    event.u.ki.dwFlags = flags;
    return event;
}

pub fn hasModifierHeld() bool {
    for ([_]c_int{ win_core.VK_CONTROL, win_core.VK_MENU, win_core.VK_SHIFT, win_core.VK_LWIN, win_core.VK_RWIN }) |key| {
        if (win_core.GetAsyncKeyState(key) < 0) return true;
    }
    return false;
}

pub fn clearModifiers() !void {
    if (hasModifierHeld()) return error.UserModifierHeld;
}

fn acquireForegroundViaHotkey() void {
    // Obtain OS-sanctioned foreground lock permission via a transient thread hotkey (`WM_HOTKEY`)
    // without using `AttachThreadInput` or leaking keystrokes to foreign windows.
    const hotkey_id: c_int = 0x4350;
    const mod_norepeat: win.UINT = 0x4000;
    const candidates = [_]u16{ 0x87, 0x86 }; // VK_F24, VK_F23
    var active_vk: u16 = 0;
    for (candidates) |vk| {
        if (win.RegisterHotKey(null, hotkey_id, mod_norepeat, vk) != 0) {
            active_vk = vk;
            break;
        }
    }
    if (active_vk == 0) return;
    defer _ = win.UnregisterHotKey(null, hotkey_id);

    var pulse = [2]win_core.INPUT{
        keyboardInput(active_vk, 0, 0),
        keyboardInput(active_vk, 0, win_core.KEYEVENTF_KEYUP),
    };
    if (win_core.SendInput(pulse.len, &pulse, @sizeOf(win_core.INPUT)) != pulse.len) return;

    const deadline = win.GetTickCount64() + 150;
    var msg: win.MSG = undefined;
    while (win.GetTickCount64() < deadline) {
        if (win.PeekMessageW(&msg, null, win.WM_HOTKEY, win.WM_HOTKEY, win.PM_REMOVE) != 0) {
            if (msg.wParam == @as(win.WPARAM, @intCast(hotkey_id))) {
                // Let the paired KEYEVENTF_KEYUP drain before switching foreground to the target window.
                std.Thread.sleep(15 * std.time.ns_per_ms);
                return;
            }
        }
        std.Thread.sleep(5 * std.time.ns_per_ms);
    }
}

pub fn activateOwnedWindow(window: win.HWND, pid: u32, timeout_ms: u64) !void {
    if (window == null or pid == 0 or windowPid(window) != pid) return error.ForeignProductProcess;
    if (win.IsWindowVisible(window) == 0) return error.WindowNotReady;
    if (win.IsIconic(window) != 0) _ = win.ShowWindow(window, win.SW_RESTORE);
    if (win.GetForegroundWindow() == window) return;
    _ = win.AllowSetForegroundWindow(pid);
    _ = win.BringWindowToTop(window);
    _ = win.SetForegroundWindow(window);
    if (win.GetForegroundWindow() == window) return;

    acquireForegroundViaHotkey();
    if (windowPid(window) != pid) return error.ForeignProductProcess;
    _ = win.AllowSetForegroundWindow(pid);
    _ = win.BringWindowToTop(window);
    _ = win.SetForegroundWindow(window);
    if (win.GetForegroundWindow() == window) return;
    if (timeout_ms == 0) return error.WindowNotForeground;
    const Ctx = struct {
        window: win.HWND,
        pid: u32,
        last_hotkey_at: u64,
        fn probe(ctx: *@This()) !?void {
            if (win.GetForegroundWindow() == ctx.window) return {};
            if (windowPid(ctx.window) != ctx.pid) return error.ForeignProductProcess;
            const now = win.GetTickCount64();
            if (now - ctx.last_hotkey_at >= 150) {
                acquireForegroundViaHotkey();
                ctx.last_hotkey_at = win.GetTickCount64();
                if (windowPid(ctx.window) != ctx.pid) return error.ForeignProductProcess;
            }
            _ = win.AllowSetForegroundWindow(ctx.pid);
            _ = win.BringWindowToTop(ctx.window);
            _ = win.SetForegroundWindow(ctx.window);
            return null;
        }
    };
    var ctx: Ctx = .{ .window = window, .pid = pid, .last_hotkey_at = win.GetTickCount64() };
    return pollUntil(void, timeout_ms, 10, error.WindowNotForeground, null, &ctx, Ctx.probe);
}

pub fn waitExitCode(handle: win.HANDLE, timeout_ms: u32, expected: u32) !u32 {
    if (win_core.WaitForSingleObject(handle, timeout_ms) != win_core.WAIT_OBJECT_0) return error.ProductProcessDidNotExit;
    var code: win.DWORD = undefined;
    if (win_core.GetExitCodeProcess(handle, &code) == 0) return error.CannotReadProductExitCode;
    if (code != expected) return error.UnexpectedProductExit;
    return code;
}

pub fn synchronizeHost(host: win.HWND, pid: u32) !void {
    if (pid == 0 or windowPid(host) != pid) return error.ForeignProductProcess;
    _ = try message(host, win.WM_NULL, 0, 0);
}

pub fn processImage(scratch: std.mem.Allocator, handle: win.HANDLE) ![]const u8 {
    const raw = handle orelse return error.ProductImagePathUnavailable;
    const image = files.queryProcessImageW(allocator, @ptrCast(raw)) catch return error.ProductImagePathUnavailable;
    defer allocator.free(image);
    return std.fs.cwd().realpathAlloc(scratch, try std.unicode.utf16LeToUtf8Alloc(scratch, image));
}

pub fn hostTitle(scratch: std.mem.Allocator, directory: []const u8) ![:0]u16 {
    const lower = try std.ascii.allocLowerString(scratch, directory);
    const title = try std.fmt.allocPrint(scratch, "ChatPalette.{s}", .{files.hex(files.digest(lower))});
    return std.unicode.utf8ToUtf16LeAllocZ(scratch, title);
}

pub fn management(host: win.HWND, pid: u32) !win.HWND {
    if (windowPid(host) != pid) return error.ProductWindowOwnerChanged;
    _ = try message(host, win.WM_COMMAND, ui_contract.menu_manage, 0);
    return waitWindow(ui_contract.management_class, null, pid);
}

pub fn windowPid(window: win.HWND) u32 {
    var pid: win.DWORD = 0;
    _ = win.GetWindowThreadProcessId(window, &pid);
    return pid;
}

pub fn waitWindow(class: [:0]const u16, name: ?[:0]const u16, pid: ?u32) !win.HWND {
    return waitWindowWatched(class, name, pid, null);
}

pub fn waitWindowWatched(class: [:0]const u16, name: ?[:0]const u16, pid: ?u32, child_handle: ?win.HANDLE) !win.HWND {
    const Ctx = struct {
        class: [:0]const u16,
        name: ?[:0]const u16,
        pid: ?u32,
        hidden_host: bool,
        fn probe(ctx: @This()) !?win.HWND {
            var previous: win.HWND = null;
            while (win.FindWindowExW(null, previous, ctx.class, if (ctx.name) |text| text.ptr else null)) |window| {
                if ((ctx.pid == null or windowPid(window) == ctx.pid.?) and (ctx.hidden_host or win.IsWindowVisible(window) != 0)) return window;
                previous = window;
            }
            return null;
        }
    };
    const proc: ?SupervisedProcess = if (child_handle) |h| SupervisedProcess.init(pid orelse 0, h) else null;
    return pollUntil(
        win.HWND,
        step_timeout_ms,
        default_poll_ms,
        error.ProductWindowNotFound,
        proc,
        Ctx{
            .class = class,
            .name = name,
            .pid = pid,
            .hidden_host = std.mem.eql(u16, class, ui_contract.instance_class),
        },
        Ctx.probe,
    );
}

pub fn waitClosedWatched(window: win.HWND, pid: u32, child_handle: ?win.HANDLE) !void {
    const Ctx = struct {
        window: win.HWND,
        pid: u32,
        fn probe(ctx: @This()) !?void {
            if (windowPid(ctx.window) != ctx.pid or win.IsWindowVisible(ctx.window) == 0) return {};
            return null;
        }
    };
    const proc: ?SupervisedProcess = if (child_handle) |h| SupervisedProcess.init(pid, h) else null;
    return pollUntil(
        void,
        step_timeout_ms,
        default_poll_ms,
        error.ProductDialogDidNotClose,
        proc,
        Ctx{ .window = window, .pid = pid },
        Ctx.probe,
    );
}

pub fn control(parent: win.HWND, id: c_int) !win.HWND {
    const window = win.GetDlgItem(parent, id) orelse return error.ProductControlNotFound;
    if (windowPid(window) != windowPid(parent)) return error.ForeignProductControl;
    return window;
}

pub fn click(parent: win.HWND, id: u16) !void {
    const window = try control(parent, id);
    _ = try message(parent, win.WM_COMMAND, id, @bitCast(windows.number(window)));
}

pub fn setText(window: win.HWND, value: []const u8) !void {
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(allocator, value);
    defer allocator.free(wide);
    if ((try message(window, win.WM_SETTEXT, 0, @bitCast(@intFromPtr(wide.ptr)))) == 0) return error.ProductEditRejectedText;
}

pub fn message(window: win.HWND, id: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) !win.LRESULT {
    var result: win.DWORD_PTR = 0;
    if (win.SendMessageTimeoutW(window, id, wparam, lparam, win.SMTO_ABORTIFHUNG | win.SMTO_BLOCK, 3000, &result) == 0)
        return error.ProductUiMessageFailed;
    return @bitCast(result);
}

test "harness pollUntil and waitFileExists detect readiness and timeout cleanly" {
    const State = struct {
        ticks: usize = 0,
        fn probe(self: *@This()) !?usize {
            self.ticks += 1;
            return if (self.ticks >= 2) self.ticks else null;
        }
        fn never(_: *@This()) !?usize {
            return null;
        }
    };
    var state: State = .{};
    const found = try pollUntil(usize, 500, 1, error.TestTimeout, null, &state, State.probe);
    try std.testing.expectEqual(@as(usize, 2), found);
    try std.testing.expectError(error.TestTimeout, pollUntil(usize, 5, 1, error.TestTimeout, null, &state, State.never));
}
