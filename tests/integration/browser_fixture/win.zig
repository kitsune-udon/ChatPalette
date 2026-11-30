//! Pure-Zig Win32/WinHTTP/Toolhelp/IPHelper declarations and fixture process driver (zero `@cImport`).
const std = @import("std");
const support = @import("tool_support");
const files = support.files;
const process = support.process;
const harness = @import("../harness.zig");
const desktop_win = @import("desktop_win");

pub const sdk = struct {
    const w = desktop_win.api;

    // Shared core Win32 types & constants from zero-@cImport `desktop_win.api`.
    pub const BOOL = w.BOOL;
    pub const DWORD = w.DWORD;
    pub const UINT = w.UINT;
    pub const WPARAM = w.WPARAM;
    pub const LPARAM = w.LPARAM;
    pub const LRESULT = w.LRESULT;
    pub const DWORD_PTR = w.DWORD_PTR;
    pub const HANDLE = w.HANDLE;
    pub const HWND = w.HWND;
    pub const HGLOBAL = ?*anyopaque;
    pub const HINTERNET = ?*anyopaque;
    pub const POINT = w.POINT;
    pub const RECT = w.RECT;
    pub const INPUT = w.INPUT;
    pub const GUITHREADINFO = w.GUITHREADINFO;

    pub const WAIT_OBJECT_0 = w.WAIT_OBJECT_0;
    pub const WAIT_TIMEOUT = w.WAIT_TIMEOUT;
    pub const PROCESS_QUERY_LIMITED_INFORMATION = w.PROCESS_QUERY_LIMITED_INFORMATION;
    pub const SYNCHRONIZE = w.SYNCHRONIZE;
    pub const GA_ROOT = w.GA_ROOT;
    pub const GA_ROOTOWNER: UINT = 3;
    pub const GW_OWNER = w.GW_OWNER;
    pub const GUI_INMENUMODE: DWORD = 0x00000004;
    pub const SMTO_ABORTIFHUNG = w.SMTO_ABORTIFHUNG;
    pub const DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = w.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2;
    pub const INPUT_MOUSE = w.INPUT_MOUSE;
    pub const INPUT_KEYBOARD = w.INPUT_KEYBOARD;
    pub const KEYEVENTF_KEYUP = w.KEYEVENTF_KEYUP;
    pub const MOUSEEVENTF_MOVE: DWORD = 0x0001;
    pub const MOUSEEVENTF_LEFTDOWN = w.MOUSEEVENTF_LEFTDOWN;
    pub const MOUSEEVENTF_LEFTUP = w.MOUSEEVENTF_LEFTUP;
    pub const MOUSEEVENTF_ABSOLUTE: DWORD = 0x8000;
    pub const MOUSEEVENTF_VIRTUALDESK: DWORD = 0x4000;
    pub const SM_XVIRTUALSCREEN: c_int = 76;
    pub const SM_YVIRTUALSCREEN: c_int = 77;
    pub const SM_CXVIRTUALSCREEN: c_int = 78;
    pub const SM_CYVIRTUALSCREEN: c_int = 79;
    pub const MK_LBUTTON = w.MK_LBUTTON;
    pub const WM_CLOSE = w.WM_CLOSE;
    pub const WM_COMMAND = w.WM_COMMAND;
    pub const WM_GETTEXT = w.WM_GETTEXT;
    pub const WM_LBUTTONUP = w.WM_LBUTTONUP;
    pub const WM_LBUTTONDBLCLK = w.WM_LBUTTONDBLCLK;
    pub const CB_SETCURSEL = w.CB_SETCURSEL;
    pub const VK_LBUTTON = w.VK_LBUTTON;
    pub const VK_RETURN = w.VK_RETURN;
    pub const VK_SHIFT = w.VK_SHIFT;
    pub const VK_CONTROL = w.VK_CONTROL;
    pub const VK_MENU = w.VK_MENU;
    pub const VK_ESCAPE = w.VK_ESCAPE;
    pub const VK_HOME = w.VK_HOME;
    pub const VK_DOWN = 0x28;
    pub const VK_LWIN = w.VK_LWIN;
    pub const VK_RWIN = w.VK_RWIN;
    pub const VK_LSHIFT = w.VK_LSHIFT;
    pub const VK_LCONTROL = w.VK_LCONTROL;
    pub const VK_LMENU: c_int = w.VK_LMENU;

    pub const BM_CLICK: UINT = 0x00F5;
    pub const VK_IME_ON: c_int = 0x16;
    pub const VK_IME_OFF: c_int = w.VK_IME_OFF;
    pub const CF_UNICODETEXT: UINT = 13;
    pub const CSTR_EQUAL: c_int = 2;
    pub const AF_INET: DWORD = 2;
    pub const ERROR_INSUFFICIENT_BUFFER: DWORD = w.ERROR_INSUFFICIENT_BUFFER;
    pub const TCP_TABLE_OWNER_PID_LISTENER: DWORD = 3;
    pub const TH32CS_SNAPPROCESS: DWORD = 0x00000002;
    pub const TH32CS_SNAPTHREAD: DWORD = 0x00000004;
    pub const THREAD_SUSPEND_RESUME: DWORD = 0x0002;
    pub const THREAD_QUERY_LIMITED_INFORMATION: DWORD = 0x0800;

    // UIA constants referenced by browser_fixture scenarios
    pub const TreeScope_Descendants: c_int = 4;
    pub const UIA_NamePropertyId: c_int = 30005;

    // WinHTTP constants & WebSocket buffer types
    pub const WINHTTP_ACCESS_TYPE_NO_PROXY: DWORD = 1;
    pub const WINHTTP_OPTION_REDIRECT_POLICY: DWORD = 88;
    pub const WINHTTP_OPTION_REDIRECT_POLICY_NEVER: DWORD = 0;
    pub const WINHTTP_OPTION_UPGRADE_TO_WEB_SOCKET: DWORD = 114;
    pub const WINHTTP_QUERY_STATUS_CODE: DWORD = 19;
    pub const WINHTTP_QUERY_FLAG_NUMBER: DWORD = 0x20000000;
    pub const WINHTTP_WEB_SOCKET_BUFFER_TYPE = c_int;
    pub const WINHTTP_WEB_SOCKET_UTF8_MESSAGE_BUFFER_TYPE: WINHTTP_WEB_SOCKET_BUFFER_TYPE = 2;
    pub const WINHTTP_WEB_SOCKET_UTF8_FRAGMENT_BUFFER_TYPE: WINHTTP_WEB_SOCKET_BUFFER_TYPE = 3;

    pub const MIB_TCPROW_OWNER_PID = extern struct {
        dwState: DWORD = 0,
        dwLocalAddr: DWORD = 0,
        dwLocalPort: DWORD = 0,
        dwRemoteAddr: DWORD = 0,
        dwRemotePort: DWORD = 0,
        dwOwningPid: DWORD = 0,
    };

    pub const MIB_TCPTABLE_OWNER_PID = extern struct {
        dwNumEntries: DWORD = 0,
        table: [1]MIB_TCPROW_OWNER_PID = .{.{}},
    };

    pub const THREADENTRY32 = extern struct {
        dwSize: DWORD = 0,
        cntUsage: DWORD = 0,
        th32ThreadID: DWORD = 0,
        th32OwnerProcessID: DWORD = 0,
        tpBasePri: i32 = 0,
        tpDeltaPri: i32 = 0,
        dwFlags: DWORD = 0,
    };

    pub const PROCESSENTRY32W = extern struct {
        dwSize: DWORD = 0,
        cntUsage: DWORD = 0,
        th32ProcessID: DWORD = 0,
        th32DefaultHeapID: usize = 0,
        th32ModuleID: DWORD = 0,
        cntThreads: DWORD = 0,
        th32ParentProcessID: DWORD = 0,
        pcPriClassBase: i32 = 0,
        dwFlags: DWORD = 0,
        szExeFile: [260]u16 = @splat(0),
    };

    comptime {
        if (@sizeOf(MIB_TCPROW_OWNER_PID) != 24) @compileError("MIB_TCPROW_OWNER_PID size mismatch");
        if (@sizeOf(MIB_TCPTABLE_OWNER_PID) != 28 or @offsetOf(MIB_TCPTABLE_OWNER_PID, "table") != 4) @compileError("MIB_TCPTABLE_OWNER_PID layout mismatch");
        if (@sizeOf(THREADENTRY32) != 28 or @offsetOf(THREADENTRY32, "th32OwnerProcessID") != 12) @compileError("THREADENTRY32 layout mismatch");
        if (@sizeOf(PROCESSENTRY32W) != 568 or @offsetOf(PROCESSENTRY32W, "th32ParentProcessID") != 32 or @offsetOf(PROCESSENTRY32W, "szExeFile") != 44) @compileError("PROCESSENTRY32W layout mismatch");
    }

    // Shared Win32 functions re-exported from `desktop_win.api`.
    pub const WaitForSingleObject = w.WaitForSingleObject;
    pub const GetProcessId = w.GetProcessId;
    pub const GetForegroundWindow = w.GetForegroundWindow;
    pub const GetTickCount64 = w.GetTickCount64;
    pub const Sleep = w.Sleep;
    pub const IsWindowVisible = w.IsWindowVisible;
    pub const IsWindowEnabled = w.IsWindowEnabled;
    pub const PostMessageW = w.PostMessageW;
    pub const GetExitCodeProcess = w.GetExitCodeProcess;
    pub const OpenProcess = w.OpenProcess;
    pub const CloseHandle = w.CloseHandle;
    pub const GetClassNameW = w.GetClassNameW;
    pub const GetAsyncKeyState = w.GetAsyncKeyState;
    pub const SendInput = w.SendInput;
    pub const GetWindowThreadProcessId = w.GetWindowThreadProcessId;
    pub const GetGUIThreadInfo = w.GetGUIThreadInfo;
    pub const SendMessageTimeoutW = w.SendMessageTimeoutW;
    pub const GetAncestor = w.GetAncestor;
    pub const GetDlgItem = w.GetDlgItem;
    pub const GetParent = w.GetParent;
    pub const GetWindow = w.GetWindow;
    pub const GetWindowRect = w.GetWindowRect;
    pub const GetCursorPos = w.GetCursorPos;
    pub extern "user32" fn SetCursorPos(c_int, c_int) callconv(.winapi) BOOL;
    pub const GetKeyboardLayout = w.GetKeyboardLayout;
    pub extern "user32" fn GetSystemMetrics(c_int) callconv(.winapi) c_int;
    pub const SetThreadDpiAwarenessContext = w.SetThreadDpiAwarenessContext;
    pub const IsProcessInJob = w.IsProcessInJob;
    pub const FindWindowExW = w.FindWindowExW;
    pub const GetCurrentProcess = w.GetCurrentProcess;
    pub const GetCurrentProcessId = w.GetCurrentProcessId;
    pub const SetPhysicalCursorPos = w.SetPhysicalCursorPos;
    pub const ResumeThread = w.ResumeThread;

    // Fixture-only Win32 / Toolhelp32 / IPHelper / WinHTTP externs.
    pub extern "user32" fn WindowFromPhysicalPoint(POINT) callconv(.winapi) HWND;
    pub extern "user32" fn GetPhysicalCursorPos(*POINT) callconv(.winapi) BOOL;
    pub extern "user32" fn OpenClipboard(HWND) callconv(.winapi) BOOL;
    pub extern "user32" fn CloseClipboard() callconv(.winapi) BOOL;
    pub extern "user32" fn GetClipboardData(UINT) callconv(.winapi) HGLOBAL;
    pub extern "user32" fn GetClipboardSequenceNumber() callconv(.winapi) DWORD;

    pub extern "kernel32" fn GlobalLock(HGLOBAL) callconv(.winapi) ?*anyopaque;
    pub extern "kernel32" fn GlobalUnlock(HGLOBAL) callconv(.winapi) BOOL;
    pub extern "kernel32" fn CreateToolhelp32Snapshot(DWORD, DWORD) callconv(.winapi) HANDLE;
    pub extern "kernel32" fn Thread32First(HANDLE, *THREADENTRY32) callconv(.winapi) BOOL;
    pub extern "kernel32" fn Thread32Next(HANDLE, *THREADENTRY32) callconv(.winapi) BOOL;
    pub extern "kernel32" fn Process32FirstW(HANDLE, *PROCESSENTRY32W) callconv(.winapi) BOOL;
    pub extern "kernel32" fn Process32NextW(HANDLE, *PROCESSENTRY32W) callconv(.winapi) BOOL;
    pub extern "kernel32" fn OpenThread(DWORD, BOOL, DWORD) callconv(.winapi) HANDLE;
    pub extern "kernel32" fn GetProcessIdOfThread(HANDLE) callconv(.winapi) DWORD;
    pub extern "kernel32" fn SuspendThread(HANDLE) callconv(.winapi) DWORD;
    pub extern "kernel32" fn CompareStringOrdinal([*]const u16, c_int, [*]const u16, c_int, BOOL) callconv(.winapi) c_int;

    pub extern "iphlpapi" fn GetExtendedTcpTable(?*anyopaque, *DWORD, BOOL, DWORD, DWORD, DWORD) callconv(.winapi) DWORD;

    pub extern "winhttp" fn WinHttpOpen([*:0]const u16, DWORD, ?[*:0]const u16, ?[*:0]const u16, DWORD) callconv(.winapi) HINTERNET;
    pub extern "winhttp" fn WinHttpSetTimeouts(HINTERNET, c_int, c_int, c_int, c_int) callconv(.winapi) BOOL;
    pub extern "winhttp" fn WinHttpConnect(HINTERNET, [*:0]const u16, u16, DWORD) callconv(.winapi) HINTERNET;
    pub extern "winhttp" fn WinHttpOpenRequest(HINTERNET, [*:0]const u16, [*:0]const u16, ?[*:0]const u16, ?[*:0]const u16, ?*const ?[*:0]const u16, DWORD) callconv(.winapi) HINTERNET;
    pub extern "winhttp" fn WinHttpSetOption(HINTERNET, DWORD, ?*const anyopaque, DWORD) callconv(.winapi) BOOL;
    pub extern "winhttp" fn WinHttpSendRequest(HINTERNET, ?[*:0]const u16, DWORD, ?*anyopaque, DWORD, DWORD, usize) callconv(.winapi) BOOL;
    pub extern "winhttp" fn WinHttpReceiveResponse(HINTERNET, ?*anyopaque) callconv(.winapi) BOOL;
    pub extern "winhttp" fn WinHttpQueryHeaders(HINTERNET, DWORD, ?[*:0]const u16, ?*anyopaque, *DWORD, ?*DWORD) callconv(.winapi) BOOL;
    pub extern "winhttp" fn WinHttpReadData(HINTERNET, *anyopaque, DWORD, *DWORD) callconv(.winapi) BOOL;
    pub extern "winhttp" fn WinHttpCloseHandle(HINTERNET) callconv(.winapi) BOOL;
    pub extern "winhttp" fn WinHttpWebSocketCompleteUpgrade(HINTERNET, usize) callconv(.winapi) HINTERNET;
    pub extern "winhttp" fn WinHttpWebSocketSend(HINTERNET, WINHTTP_WEB_SOCKET_BUFFER_TYPE, ?*anyopaque, DWORD) callconv(.winapi) DWORD;
    pub extern "winhttp" fn WinHttpWebSocketReceive(HINTERNET, *anyopaque, DWORD, *DWORD, *WINHTTP_WEB_SOCKET_BUFFER_TYPE) callconv(.winapi) DWORD;
};

const win32 = support.win32;
pub const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const invalid = std.os.windows.INVALID_HANDLE_VALUE;
const allocator = std.heap.c_allocator;

pub const Child = struct {
    managed: process.ManagedChild,
    pid: u32,
    path: []const u8,

    pub fn start(argv: []const []const u8, cwd: []const u8, visible: bool) !Child {
        const managed = try process.ManagedChild.start(allocator, argv, cwd, .{ .visible = visible });
        return .{
            .managed = managed,
            .pid = managed.pid,
            .path = argv[0],
        };
    }

    pub fn deinit(self: Child) void {
        self.managed.finishJob() catch {};
        self.managed.close();
    }

    pub fn running(self: Child) bool {
        const handle: sdk.HANDLE = @ptrCast(self.managed.handle);
        return sdk.WaitForSingleObject(handle, 0) == sdk.WAIT_TIMEOUT and sdk.GetProcessId(handle) == self.pid;
    }

    pub fn owned(self: Child, hwnd: sdk.HWND, class: []const u16) bool {
        return self.running() and hwnd != null and windowPid(hwnd) == self.pid and classIs(hwnd, class);
    }

    pub fn foreground(self: Child, hwnd: sdk.HWND, class: []const u16) !void {
        if (!self.owned(hwnd, class)) return error.FixtureWindowOwnership;
        if (hwnd != sdk.GetForegroundWindow()) return error.FixtureForegroundChanged;
    }

    pub fn waitWindow(self: Child, class: []const u16, visible: bool, timeout: u32) !sdk.HWND {
        const until = sdk.GetTickCount64() + timeout;
        while (self.running() and sdk.GetTickCount64() < until) {
            if (self.window(class, visible)) |found| return found;
            sdk.Sleep(25);
        }
        return error.FixtureWindowMissing;
    }

    pub fn window(self: Child, class: []const u16, visible: bool) sdk.HWND {
        if (!self.running()) return null;
        var search = WindowSearch{ .pid = self.pid, .class = class, .visible = visible };
        _ = win32.EnumWindows(findWindow, @bitCast(@intFromPtr(&search)));
        return if (search.multiple) null else search.match;
    }

    pub fn activate(self: Child, hwnd: sdk.HWND, class: []const u16) !void {
        if (!self.owned(hwnd, class) or sdk.IsWindowVisible(hwnd) == 0) return error.FixtureWindowOwnership;
        harness.activateOwnedWindow(@ptrCast(hwnd), self.pid, 500) catch |err| return switch (err) {
            error.ForeignProductProcess, error.WindowNotReady => error.FixtureWindowOwnership,
            error.WindowNotForeground => error.FixtureForegroundChanged,
        };
        try self.foreground(hwnd, class);
    }

    pub fn post(self: Child, hwnd: sdk.HWND, class: []const u16, message: u32, a: sdk.WPARAM, b: sdk.LPARAM) !void {
        if (!self.owned(hwnd, class)) return error.FixtureWindowOwnership;
        if (sdk.PostMessageW(hwnd, message, a, b) == 0) return error.FixtureWindowMessage;
    }

    pub fn waitForDispatch(self: Child, hwnd: sdk.HWND, class: []const u16) !void {
        if (!self.owned(hwnd, class)) return error.FixtureWindowOwnership;
        harness.synchronizeHost(@ptrCast(hwnd), self.pid) catch |err| return switch (err) {
            error.ForeignProductProcess => error.FixtureWindowOwnership,
            else => error.FixtureHostNotResponding,
        };
    }

    pub fn waitExit(self: Child, timeout_ms: u32) bool {
        return sdk.WaitForSingleObject(@ptrCast(self.managed.handle), timeout_ms) == sdk.WAIT_OBJECT_0;
    }

    pub fn closeGracefully(self: Child, class: []const u16) !u32 {
        const handle: sdk.HANDLE = @ptrCast(self.managed.handle);
        if (self.running()) {
            const hwnd = self.window(class, true) orelse self.window(class, false) orelse return error.FixtureWindowMissing;
            try self.post(hwnd, class, sdk.WM_CLOSE, 0, 0);
        }
        if (sdk.WaitForSingleObject(handle, 6000) != sdk.WAIT_OBJECT_0) return error.FixtureProcessDidNotExit;
        var code: u32 = undefined;
        if (sdk.GetExitCodeProcess(handle, &code) == 0) return error.FixtureProcessStatus;
        return code;
    }

    pub fn finishJob(self: Child) !void {
        self.managed.finishJob() catch |err| return switch (err) {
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
    match: sdk.HWND = null,
    multiple: bool = false,
};

fn findWindow(raw: ?std.os.windows.HANDLE, data: isize) callconv(.winapi) std.os.windows.BOOL {
    const hwnd: sdk.HWND = if (raw) |h| @ptrCast(h) else null;
    const self: *WindowSearch = @ptrFromInt(@as(usize, @bitCast(data)));
    if (windowPid(hwnd) != self.pid or !classIs(hwnd, self.class) or (self.visible and sdk.IsWindowVisible(hwnd) == 0)) return 1;
    if (self.match != null) {
        self.multiple = true;
        return 0;
    }
    self.match = hwnd;
    return 1;
}

pub fn windowPid(hwnd: sdk.HWND) u32 {
    return if (hwnd != null) harness.windowPid(@ptrCast(hwnd)) else 0;
}

pub fn processName(alloc: std.mem.Allocator, pid: u32) ?[]const u8 {
    const handle = sdk.OpenProcess(sdk.PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) orelse return null;
    defer _ = sdk.CloseHandle(handle);
    const path = files.queryProcessImageW(allocator, @ptrCast(handle)) catch return null;
    defer allocator.free(path);
    const name = if (std.mem.lastIndexOfScalar(u16, path, '\\')) |separator| path[separator + 1 ..] else path;
    return std.unicode.utf16LeToUtf8Alloc(alloc, name) catch null;
}

fn classIs(hwnd: sdk.HWND, class: []const u16) bool {
    var buffer: [128]u16 = undefined;
    const n = sdk.GetClassNameW(hwnd, &buffer, buffer.len);
    return n > 0 and std.mem.eql(u16, class, buffer[0..@intCast(n)]);
}

pub fn number(hwnd: sdk.HWND) usize {
    return if (hwnd) |value| @intFromPtr(value) else 0;
}

pub fn ownsLocalListener(owner: Child, port: u16) !bool {
    if (!owner.running() or port == 0) return false;
    var needed: u32 = 0;
    const class = sdk.TCP_TABLE_OWNER_PID_LISTENER;
    if (sdk.GetExtendedTcpTable(null, &needed, 0, sdk.AF_INET, class, 0) != sdk.ERROR_INSUFFICIENT_BUFFER or needed > 1024 * 1024)
        return error.FixtureListenerTable;
    for (0..4) |_| {
        const buffer = try allocator.alignedAlloc(u8, .of(sdk.MIB_TCPTABLE_OWNER_PID), needed);
        defer allocator.free(buffer);
        const status = sdk.GetExtendedTcpTable(buffer.ptr, &needed, 0, sdk.AF_INET, class, 0);
        if (status == sdk.ERROR_INSUFFICIENT_BUFFER) {
            if (needed == 0 or needed > 1024 * 1024) return error.FixtureListenerTable;
            continue;
        }
        if (status != 0) return error.FixtureListenerTable;
        const table: *const sdk.MIB_TCPTABLE_OWNER_PID = @ptrCast(buffer.ptr);
        const offset = @offsetOf(sdk.MIB_TCPTABLE_OWNER_PID, "table");
        const used = @min(@as(usize, needed), buffer.len);
        if (used < offset or table.dwNumEntries > (used - offset) / @sizeOf(sdk.MIB_TCPROW_OWNER_PID)) return error.FixtureListenerTable;
        const rows: [*]const sdk.MIB_TCPROW_OWNER_PID = @ptrCast(&table.table);
        for (rows[0..table.dwNumEntries]) |row| {
            if (row.dwLocalAddr == 0x0100007f and @byteSwap(@as(u16, @truncate(row.dwLocalPort))) == port)
                return row.dwOwningPid == owner.pid and owner.running();
        }
        return false;
    }
    return error.FixtureListenerTable;
}

pub fn clearModifiers() !void {
    for ([_]c_int{ sdk.VK_CONTROL, sdk.VK_MENU, sdk.VK_SHIFT, sdk.VK_LWIN, sdk.VK_RWIN }) |key|
        if (sdk.GetAsyncKeyState(key) < 0) return error.UserModifierHeld;
}

pub const Keyboard = struct {
    held: [256]bool = @splat(false),

    pub fn send(self: *Keyboard, owner: Child, hwnd: sdk.HWND, class: []const u16, keys: []const i16) !void {
        if (keys.len == 0 or keys.len > 64) return error.BadFixtureKey;
        var events: [64]sdk.INPUT = undefined;
        for (keys, events[0..keys.len]) |key, *event| event.* = try keyboardEvent(key);
        try owner.foreground(hwnd, class);
        const written = sdk.SendInput(@intCast(keys.len), &events, @sizeOf(sdk.INPUT));
        for (keys[0..written]) |key| self.held[@abs(key)] = key > 0;
        if (written != keys.len) return error.FixtureKeyboardIncomplete;
    }

    pub fn release(self: *Keyboard, owner: Child, hwnd: sdk.HWND, class: []const u16) !void {
        var keys: [64]i16 = undefined;
        var n: usize = 0;
        for ([_]bool{ false, true }) |modifiers| {
            for (self.held, 0..) |held, key| {
                if (held and modifiers == (key == sdk.VK_LCONTROL or key == sdk.VK_LMENU or key == sdk.VK_LSHIFT)) {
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

fn keyboardEvent(key: i16) !sdk.INPUT {
    if (key == 0 or @abs(key) > 255) return error.BadFixtureKey;
    var event = std.mem.zeroes(sdk.INPUT);
    event.type = sdk.INPUT_KEYBOARD;
    event.u.ki.wVk = @abs(key);
    event.u.ki.dwFlags = if (key < 0) sdk.KEYEVENTF_KEYUP else 0;
    return event;
}

pub fn supportMenuTracked(owner: Child, hwnd: sdk.HWND, class: []const u16) bool {
    if (owner.foreground(hwnd, class)) |_| {} else |_| return false;
    const thread = sdk.GetWindowThreadProcessId(hwnd, null);
    var info = std.mem.zeroes(sdk.GUITHREADINFO);
    info.cbSize = @sizeOf(sdk.GUITHREADINFO);
    return sdk.GetGUIThreadInfo(thread, &info) != 0 and info.hwndMenuOwner == hwnd and info.flags & sdk.GUI_INMENUMODE != 0;
}

pub fn text(alloc: std.mem.Allocator, owner: Child, control: sdk.HWND) ![]const u8 {
    if (control == null or !owner.running() or windowPid(control) != owner.pid) return error.FixtureWindowOwnership;
    const content = try alloc.alloc(u16, 8192);
    defer alloc.free(content);
    var written: sdk.DWORD_PTR = 0;
    if (sdk.SendMessageTimeoutW(control, sdk.WM_GETTEXT, content.len, @bitCast(@intFromPtr(content.ptr)), sdk.SMTO_ABORTIFHUNG, 1500, &written) == 0 or written >= content.len)
        return error.FixtureWindowText;
    return std.unicode.utf16LeToUtf8Alloc(alloc, content[0..written]);
}

pub fn placePointer(owner: Child, hwnd: sdk.HWND, class: []const u16, point: sdk.POINT) !void {
    try owner.foreground(hwnd, class);
    if (sdk.GetAncestor(sdk.WindowFromPhysicalPoint(point), sdk.GA_ROOT) != hwnd) return error.FixturePointerTarget;
    if (sdk.SetPhysicalCursorPos(point.x, point.y) == 0) return error.FixturePointerTarget;
}

pub const MouseProof = struct {
    button: usize = 0,
    before: ?sdk.POINT = null,
    target: ?sdk.POINT = null,
    observed: ?sdk.POINT = null,
    hit: usize = 0,
    foreground_capture: usize = 0,
    button_thread_capture: usize = 0,
    events_sent: u32 = 0,
};

pub fn clickStop(browser: Child, browser_window: sdk.HWND, browser_class: []const u16, app: Child, overlay: sdk.HWND, overlay_class: []const u16, stop_id: c_int, proof: *MouseProof) !void {
    try browser.foreground(browser_window, browser_class);
    if (!app.owned(overlay, overlay_class) or sdk.IsWindowVisible(overlay) == 0) return error.FixtureWindowOwnership;
    const button = sdk.GetDlgItem(overlay, stop_id);
    proof.button = number(button);
    const dpi = sdk.SetThreadDpiAwarenessContext(sdk.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) orelse return error.FixtureDpiContext;
    defer _ = sdk.SetThreadDpiAwarenessContext(dpi);
    var bounds: sdk.RECT = undefined;
    if (windowPid(button) != app.pid or sdk.GetAncestor(button, sdk.GA_ROOT) != overlay or
        !classIs(button, wide("Button")) or sdk.IsWindowEnabled(button) == 0 or sdk.IsWindowVisible(button) == 0 or sdk.GetWindowRect(button, &bounds) == 0)
        return error.FixtureStopButton;
    const center: sdk.POINT = .{ .x = @divTrunc(bounds.left + bounds.right, 2), .y = @divTrunc(bounds.top + bounds.bottom, 2) };
    proof.target = center;
    var actual: sdk.POINT = undefined;
    if (sdk.GetPhysicalCursorPos(&actual) == 0) return error.FixtureCursorPosition;
    proof.before = actual;
    if (sdk.WindowFromPhysicalPoint(center) != button or sdk.SetPhysicalCursorPos(center.x, center.y) == 0) return error.FixturePointerTarget;
    sdk.Sleep(35);
    try browser.foreground(browser_window, browser_class);
    if (!app.owned(overlay, overlay_class) or windowPid(button) != app.pid or sdk.IsWindowEnabled(button) == 0) return error.FixturePointerTarget;
    proof.foreground_capture = number(try captureWindow(0));
    proof.button_thread_capture = number(try captureWindow(sdk.GetWindowThreadProcessId(button, null)));
    if ((proof.foreground_capture != 0 and proof.foreground_capture != proof.button) or
        (proof.button_thread_capture != 0 and proof.button_thread_capture != proof.button) or sdk.GetAsyncKeyState(sdk.VK_LBUTTON) < 0)
        return error.FixtureMouseCaptured;
    if (sdk.GetPhysicalCursorPos(&actual) == 0) return error.FixtureCursorPosition;
    proof.observed = actual;
    proof.hit = number(sdk.WindowFromPhysicalPoint(actual));
    if (actual.x != center.x or actual.y != center.y or proof.hit != proof.button) return error.FixturePointerTarget;
    const normalized = sdk.POINT{
        .x = try absoluteCoordinate(actual.x, sdk.GetSystemMetrics(sdk.SM_XVIRTUALSCREEN), sdk.GetSystemMetrics(sdk.SM_CXVIRTUALSCREEN)),
        .y = try absoluteCoordinate(actual.y, sdk.GetSystemMetrics(sdk.SM_YVIRTUALSCREEN), sdk.GetSystemMetrics(sdk.SM_CYVIRTUALSCREEN)),
    };
    var events = [_]sdk.INPUT{
        mouseEvent(normalized, sdk.MOUSEEVENTF_MOVE | sdk.MOUSEEVENTF_ABSOLUTE | sdk.MOUSEEVENTF_VIRTUALDESK),
        mouseEvent(.{ .x = 0, .y = 0 }, sdk.MOUSEEVENTF_LEFTDOWN),
        mouseEvent(.{ .x = 0, .y = 0 }, sdk.MOUSEEVENTF_LEFTUP),
    };
    try browser.foreground(browser_window, browser_class);
    const written = sdk.SendInput(events.len, &events, @sizeOf(sdk.INPUT));
    proof.events_sent = written;
    if (written == 2 and app.owned(overlay, overlay_class) and sdk.GetForegroundWindow() == browser_window)
        _ = sdk.SendInput(1, &events[2], @sizeOf(sdk.INPUT));
    if (written != events.len) return error.FixtureMouseIncomplete;
}

fn captureWindow(thread: u32) !sdk.HWND {
    var info = std.mem.zeroes(sdk.GUITHREADINFO);
    info.cbSize = @sizeOf(sdk.GUITHREADINFO);
    if (sdk.GetGUIThreadInfo(thread, &info) == 0) return error.FixtureMouseCaptureCheck;
    return info.hwndCapture;
}

fn absoluteCoordinate(pixel: i32, origin: i32, size: i32) !i32 {
    const relative = @as(i64, pixel) - origin;
    if (size <= 0 or size > 65536 or relative < 0 or relative >= size) return error.FixtureVirtualDesktop;
    return @intCast(@divTrunc((relative * 2 + 1) * 65536, @as(i64, size) * 2));
}

fn mouseEvent(point: sdk.POINT, flags: u32) sdk.INPUT {
    var event = std.mem.zeroes(sdk.INPUT);
    event.type = sdk.INPUT_MOUSE;
    event.u.mi.dx = point.x;
    event.u.mi.dy = point.y;
    event.u.mi.dwFlags = flags;
    return event;
}

pub const Paused = struct {
    handles: std.ArrayList(sdk.HANDLE) = .empty,
    pid: u32,

    pub fn init(owner: Child) !Paused {
        const worker = try ownedWorker(owner);
        defer _ = sdk.CloseHandle(worker.handle);
        var paused = Paused{ .pid = worker.pid };
        errdefer paused.unpause();
        const snapshot = sdk.CreateToolhelp32Snapshot(sdk.TH32CS_SNAPTHREAD, 0);
        if (snapshot == invalid or snapshot == null) return error.FixtureThreadSnapshot;
        defer _ = sdk.CloseHandle(snapshot);
        var entry = std.mem.zeroes(sdk.THREADENTRY32);
        entry.dwSize = @sizeOf(sdk.THREADENTRY32);
        var more = sdk.Thread32First(snapshot, &entry);
        while (more != 0) : (more = sdk.Thread32Next(snapshot, &entry)) {
            if (entry.th32OwnerProcessID != worker.pid) continue;
            const handle = sdk.OpenThread(sdk.THREAD_SUSPEND_RESUME | sdk.THREAD_QUERY_LIMITED_INFORMATION, 0, entry.th32ThreadID) orelse return error.FixtureWorkerThread;
            paused.handles.append(allocator, handle) catch |failure| {
                _ = sdk.CloseHandle(handle);
                return failure;
            };
            if (sdk.GetProcessIdOfThread(handle) != worker.pid or sdk.WaitForSingleObject(worker.handle, 0) != sdk.WAIT_TIMEOUT or sdk.SuspendThread(handle) == std.math.maxInt(u32)) {
                _ = sdk.CloseHandle(paused.handles.pop().?);
                return error.FixtureWorkerThread;
            }
        }
        if (paused.handles.items.len == 0) return error.FixtureWorkerThread;
        return paused;
    }

    pub fn unpause(self: *Paused) void {
        for (self.handles.items) |handle| {
            _ = sdk.ResumeThread(handle);
            _ = sdk.CloseHandle(handle);
        }
        self.handles.deinit(allocator);
        self.handles = .empty;
    }
};

const Worker = struct { pid: u32, handle: sdk.HANDLE };

pub fn ownedWorker(owner: Child) !Worker {
    if (!owner.running()) return error.FixtureAppExited;
    const snapshot = sdk.CreateToolhelp32Snapshot(sdk.TH32CS_SNAPPROCESS, 0);
    if (snapshot == invalid or snapshot == null) return error.FixtureProcessSnapshot;
    defer _ = sdk.CloseHandle(snapshot);
    var entry = std.mem.zeroes(sdk.PROCESSENTRY32W);
    entry.dwSize = @sizeOf(sdk.PROCESSENTRY32W);
    var match: ?Worker = null;
    errdefer if (match) |item| {
        _ = sdk.CloseHandle(item.handle);
    };
    const path = try std.unicode.utf8ToUtf16LeAllocZ(allocator, owner.path);
    defer allocator.free(path);
    var more = sdk.Process32FirstW(snapshot, &entry);
    while (more != 0) : (more = sdk.Process32NextW(snapshot, &entry)) {
        if (entry.th32ParentProcessID != owner.pid) continue;
        const handle = sdk.OpenProcess(sdk.PROCESS_QUERY_LIMITED_INFORMATION | sdk.SYNCHRONIZE, 0, entry.th32ProcessID) orelse continue;
        var keep = false;
        defer if (!keep) {
            _ = sdk.CloseHandle(handle);
        };
        var in_job: sdk.BOOL = 0;
        if (sdk.IsProcessInJob(handle, @ptrCast(owner.managed.job), &in_job) == 0 or in_job == 0) continue;
        const actual = files.queryProcessImageW(allocator, @ptrCast(handle)) catch continue;
        defer allocator.free(actual);
        if (sdk.CompareStringOrdinal(path.ptr, @intCast(path.len), actual.ptr, @intCast(actual.len), 1) != sdk.CSTR_EQUAL)
            continue;
        if (match != null) return error.FixtureWorkerAmbiguous;
        keep = true;
        match = .{ .pid = entry.th32ProcessID, .handle = handle };
    }
    return match orelse error.FixtureWorkerMissing;
}

test "fixture keyboard rejects invalid keys and encodes only the requested release" {
    try std.testing.expectError(error.BadFixtureKey, keyboardEvent(0));
    try std.testing.expectError(error.BadFixtureKey, keyboardEvent(256));
    try std.testing.expectError(error.BadFixtureKey, keyboardEvent(std.math.minInt(i16)));
    const release_event = try keyboardEvent(-27);
    try std.testing.expectEqual(@as(u16, 27), release_event.u.ki.wVk);
    try std.testing.expectEqual(@as(u32, sdk.KEYEVENTF_KEYUP), release_event.u.ki.dwFlags);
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
    const owner = Child{
        .managed = .{ .handle = @ptrCast(sdk.GetCurrentProcess().?), .pid = sdk.GetCurrentProcessId(), .job = undefined },
        .pid = sdk.GetCurrentProcessId(),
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
