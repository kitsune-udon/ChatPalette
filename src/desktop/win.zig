//! Pure-Zig Win32 FFI facade and UI helpers (zero `@cImport`) over `win_abi_core.ui` +
//! `<shellapi.h>`, `<commdlg.h>`, and `<commctrl.h>` ABI declarations:
//! `Dpi`, `GuiFont`, `ModalOwner`, hash-backed `CachedText`, virtual ListView, and window placement.
const std = @import("std");
const ui_contract = @import("ui_contract");

pub const core = @import("win_abi_core");
pub const api = core.ui;
pub const heap = std.heap.c_allocator;

// Pure-Zig Win32 declarations replacing <shellapi.h>, <commdlg.h>, and <commctrl.h>.
pub const NIM_ADD: api.DWORD = 0x0000_0000;
pub const NIM_MODIFY: api.DWORD = 0x0000_0001;
pub const NIM_DELETE: api.DWORD = 0x0000_0002;
pub const NIF_MESSAGE: api.UINT = 0x0000_0001;
pub const NIF_ICON: api.UINT = 0x0000_0002;
pub const NIF_TIP: api.UINT = 0x0000_0004;
pub const NIF_INFO: api.UINT = 0x0000_0010;

pub const OFN_NOCHANGEDIR: api.DWORD = 0x0000_0008;
pub const OFN_PATHMUSTEXIST: api.DWORD = 0x0000_0800;
pub const OFN_FILEMUSTEXIST: api.DWORD = 0x0000_1000;
pub const OFN_NOREADONLYRETURN: api.DWORD = 0x0000_8000;
pub const OFN_EXPLORER: api.DWORD = 0x0008_0000;

pub const foreground_handoff_wait_ms: u64 = 200;
const foreground_handoff_poll_ms: u64 = 10;

pub const lvn_itemchanged: i32 = -101;
pub const lvn_getdispinfow: i32 = -177;
pub const lvn_odfinditemw: i32 = -179;
pub const nm_click: i32 = -2;
pub const nm_dblclk: i32 = -3;
pub const nm_rclick: i32 = -5;

comptime {
    if (ui_contract.wm_app_base != api.WM_APP) @compileError("ui_contract.wm_app_base mismatch with api.WM_APP");
}

pub fn wide(comptime value: []const u8) [:0]const u16 {
    return std.unicode.utf8ToUtf16LeStringLiteral(value);
}

pub fn number(handle: anytype) usize {
    return if (handle) |ptr| @intFromPtr(ptr) else 0;
}

pub fn low(value: usize) u16 {
    return @truncate(value);
}

pub fn high(value: usize) u16 {
    return @truncate(value >> 16);
}

pub fn surfaceBrush() api.HBRUSH {
    return api.GetSysColorBrush(api.COLOR_3DFACE);
}

pub fn registerClass(name: [:0]const u16, proc: api.WNDPROC) bool {
    var wc = std.mem.zeroes(api.WNDCLASSW);
    wc.hInstance = api.GetModuleHandleW(null);
    wc.lpfnWndProc = proc;
    wc.lpszClassName = name;
    wc.hbrBackground = surfaceBrush();
    wc.hCursor = api.LoadCursorW(null, @ptrFromInt(32512));
    return api.RegisterClassW(&wc) != 0 or api.GetLastError() == api.ERROR_CLASS_ALREADY_EXISTS;
}

pub fn bindWindow(comptime T: type, hwnd: api.HWND, message: api.UINT, lparam: api.LPARAM) ?*T {
    if (message == api.WM_NCCREATE) {
        const parameters: *const api.CREATESTRUCTW = @ptrFromInt(@as(usize, @bitCast(lparam)));
        _ = api.SetWindowLongPtrW(hwnd, api.GWLP_USERDATA, @bitCast(@intFromPtr(parameters.lpCreateParams)));
    }
    const ptr: usize = @bitCast(api.GetWindowLongPtrW(hwnd, api.GWLP_USERDATA));
    return if (ptr == 0) null else @ptrFromInt(ptr);
}

pub fn defaultButtonResult(id: u16) api.LRESULT {
    return @intCast((@as(usize, api.DC_HASDEFID) << 16) | id);
}

/// Formats into `buffer` without ever panicking or returning `NoSpaceLeft`,
/// truncating cleanly on a UTF-8 codepoint boundary when output exceeds `buffer.len`.
pub fn fmtTruncate(buffer: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    const TruncWriter = struct {
        w: std.Io.Writer,
        buf: []u8,
        pos: usize = 0,

        fn copy(self: *@This(), bytes: []const u8) void {
            if (self.pos >= self.buf.len) return;
            const n = @min(bytes.len, self.buf.len - self.pos);
            @memcpy(self.buf[self.pos .. self.pos + n], bytes[0..n]);
            self.pos += n;
        }

        fn drain(io_w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *@This() = @fieldParentPtr("w", io_w);
            const buffered = io_w.buffered();
            if (buffered.len > 0) {
                self.copy(buffered);
                io_w.end = 0;
            }
            var total: usize = 0;
            if (data.len > 0) {
                for (data[0 .. data.len - 1]) |chunk| {
                    self.copy(chunk);
                    total += chunk.len;
                }
                const last = data[data.len - 1];
                for (0..splat) |_| {
                    self.copy(last);
                    total += last.len;
                }
            }
            return total;
        }
    };
    const vtable: std.Io.Writer.VTable = .{ .drain = TruncWriter.drain };
    var writer: TruncWriter = .{
        .w = .{ .vtable = &vtable, .buffer = &.{} },
        .buf = buffer,
    };
    writer.w.print(fmt, args) catch {};
    var len = writer.pos;
    if (len == buffer.len and len > 0) {
        // Trim any incomplete trailing UTF-8 sequence.
        var start = len;
        while (start > 0 and (buffer[start - 1] & 0xC0) == 0x80) start -= 1;
        if (start > 0) {
            const lead = buffer[start - 1];
            const expected = std.unicode.utf8ByteSequenceLength(lead) catch 1;
            if ((start - 1) + expected > len) len = start - 1;
        }
    }
    return buffer[0..len];
}

/// Safely decodes UTF-8 into a UTF-16LE buffer, replacing invalid byte sequences with U+FFFD
/// instead of triggering unchecked UTF-8 decoding UB.
pub fn appendText(destination: []u16, pos: *usize, source: []const u8) void {
    if (destination.len == 0 or pos.* + 1 >= destination.len) return;
    var length = pos.*;
    var i: usize = 0;
    while (i < source.len) {
        const b = source[i];
        var point: u21 = 0xFFFD;
        if (b < 0x80) {
            point = b;
            i += 1;
        } else if (std.unicode.utf8ByteSequenceLength(b)) |seq_len| {
            if (i + seq_len <= source.len) {
                if (std.unicode.utf8Decode(source[i .. i + seq_len])) |cp| {
                    point = cp;
                    i += seq_len;
                } else |_| {
                    i += 1;
                }
            } else {
                i += 1;
            }
        } else |_| {
            i += 1;
        }
        const needed: usize = if (point <= 0xffff) 1 else 2;
        if (length + needed >= destination.len) break;
        if (needed == 1) {
            destination[length] = @intCast(point);
        } else {
            const adjusted = point - 0x10000;
            destination[length] = @intCast(0xd800 + (adjusted >> 10));
            destination[length + 1] = @intCast(0xdc00 + (adjusted & 0x3ff));
        }
        length += needed;
    }
    pos.* = length;
}

pub fn appendWide(destination: []u16, pos: *usize, source: []const u16) void {
    if (destination.len == 0 or pos.* + 1 >= destination.len or source.len == 0) return;
    const avail = destination.len - 1 - pos.*;
    const n = @min(avail, source.len);
    @memcpy(destination[pos.* .. pos.* + n], source[0..n]);
    pos.* += n;
}

pub fn copyText(destination: []u16, source: []const u8) void {
    if (destination.len == 0) return;
    var pos: usize = 0;
    appendText(destination, &pos, source);
    destination[pos] = 0;
}

/// Grants another process (`pid`) permission to call `SetForegroundWindow`.
pub fn allowProcessForeground(pid: api.DWORD) void {
    if (pid != 0) _ = api.AllowSetForegroundWindow(pid);
}

/// Brings `hwnd` to the foreground (restoring if minimized, raising Z-order, and activating),
/// returning whether `hwnd` actually became the foreground window.
pub fn activateWindow(hwnd: api.HWND) bool {
    if (hwnd == null or api.IsWindow(hwnd) == 0) return false;
    if (api.IsIconic(hwnd) != 0) _ = api.ShowWindow(hwnd, api.SW_RESTORE);
    _ = api.BringWindowToTop(hwnd);
    _ = api.SetForegroundWindow(hwnd);
    return api.GetForegroundWindow() == hwnd;
}

/// Transfers foreground activation from an owned window (`from`) to `target`
/// BEFORE hiding it, preventing Windows from auto-assigning foreground to an unrelated Z-order
/// neighbor. Uses non-blocking `ShowWindowAsync` and `MsgWaitForMultipleObjectsEx` + `PM_NOREMOVE`
/// so `WH_KEYBOARD_LL` on the GUI thread is never stalled toward `LowLevelHooksTimeout`.
pub fn handoffForeground(
    from: api.HWND,
    target: api.HWND,
    max_wait_ms: u64,
    foreground_reader: *const fn () callconv(.winapi) api.HWND,
) bool {
    if (target == null or api.IsWindow(target) == 0) {
        if (from != null) _ = api.ShowWindow(from, api.SW_HIDE);
        return false;
    }
    const was_iconic = api.IsIconic(target) != 0;
    if (was_iconic) _ = api.ShowWindowAsync(target, api.SW_RESTORE);
    var target_pid: api.DWORD = 0;
    if (api.GetWindowThreadProcessId(target, &target_pid) != 0 and target_pid != 0) {
        allowProcessForeground(target_pid);
    }
    // Grant foreground to `target` WHILE owned window still holds foreground rights.
    _ = api.BringWindowToTop(target);
    _ = api.SetForegroundWindow(target);
    if (from != null) _ = api.ShowWindow(from, api.SW_HIDE);
    if (foreground_reader() == target) return true;
    if (max_wait_ms == 0) return false;
    const started = api.GetTickCount64();
    var retried = false;
    var restored_retried = !was_iconic;
    // Clear any pre-existing unread queue status from ShowWindow(SW_HIDE) so MsgWaitForMultipleObjectsEx
    // actually blocks up to `wait_step` instead of spinning at 100% CPU with MWMO_INPUTAVAILABLE + PM_NOREMOVE.
    var peeked: api.MSG = undefined;
    _ = api.PeekMessageW(&peeked, null, 0, 0, api.PM_NOREMOVE);
    while (true) {
        const elapsed = api.GetTickCount64() -| started;
        if (elapsed >= max_wait_ms) break;
        if (api.IsWindow(target) == 0) return false;
        const wait_step: api.DWORD = @intCast(@min(foreground_handoff_poll_ms, max_wait_ms - elapsed));
        _ = api.MsgWaitForMultipleObjectsEx(0, null, wait_step, api.QS_ALLINPUT, 0);
        // Service low-level hooks without re-entrantly dispatching arbitrary queued window messages.
        _ = api.PeekMessageW(&peeked, null, 0, 0, api.PM_NOREMOVE);
        if (foreground_reader() == target) return true;
        if (!restored_retried and api.IsIconic(target) == 0) {
            restored_retried = true;
            _ = api.BringWindowToTop(target);
            _ = api.SetForegroundWindow(target);
            if (foreground_reader() == target) return true;
        } else if (!retried and restored_retried) {
            retried = true;
            _ = api.SetForegroundWindow(target);
            if (foreground_reader() == target) return true;
        }
    }
    return foreground_reader() == target;
}

pub fn bringToForeground(hwnd: api.HWND) void {
    _ = activateWindow(hwnd);
}

pub fn recallOwnedWindow(window: api.HWND) void {
    recallOwnedWindowOpt(window, true);
}

pub fn recallModalOwner(owner: api.HWND, reveal_hidden: bool) void {
    recallOwnedWindowOpt(owner, reveal_hidden);
}

fn recallOwnedWindowOpt(window: api.HWND, reveal_hidden: bool) void {
    if (window == null or api.IsWindow(window) == 0) return;
    var target = window;
    while (api.IsWindowEnabled(target) == 0) {
        const popup = api.GetWindow(target, api.GW_ENABLEDPOPUP);
        if (popup == null or popup == target or api.GetWindow(popup, api.GW_OWNER) != target or api.IsWindowVisible(popup) == 0) return;
        target = popup;
    }
    if (api.IsIconic(target) != 0) {
        _ = api.ShowWindow(target, api.SW_RESTORE);
    } else if (api.IsWindowVisible(target) == 0) {
        if (!reveal_hidden) return;
        _ = api.ShowWindow(target, api.SW_SHOWNOACTIVATE);
    }
    bringToForeground(target);
}

/// Dynamic `wtsapi32.dll` session lock/unlock notification wrapper (zero extra static link dependency).
pub const SessionNotification = struct {
    const RegisterFn = *const fn (api.HWND, api.DWORD) callconv(.winapi) api.BOOL;
    const UnregisterFn = *const fn (api.HWND) callconv(.winapi) api.BOOL;

    module: api.HMODULE = null,
    unregister_fn: ?UnregisterFn = null,
    hwnd: api.HWND = null,

    pub fn register(self: *SessionNotification, hwnd: api.HWND) void {
        self.deinit();
        if (hwnd == null) return;
        const mod = api.LoadLibraryExW(wide("wtsapi32.dll"), null, core.LOAD_LIBRARY_SEARCH_SYSTEM32) orelse return;
        const reg_raw = core.GetProcAddress(mod, "WTSRegisterSessionNotification") orelse {
            _ = api.FreeLibrary(mod);
            return;
        };
        const unreg_raw = core.GetProcAddress(mod, "WTSUnRegisterSessionNotification") orelse {
            _ = api.FreeLibrary(mod);
            return;
        };
        const reg_fn: RegisterFn = @ptrCast(reg_raw);
        if (reg_fn(hwnd, api.NOTIFY_FOR_THIS_SESSION) == 0) {
            _ = api.FreeLibrary(mod);
            return;
        }
        self.module = mod;
        self.unregister_fn = @ptrCast(unreg_raw);
        self.hwnd = hwnd;
    }

    pub fn deinit(self: *SessionNotification) void {
        if (self.hwnd != null) {
            if (self.unregister_fn) |unreg| _ = unreg(self.hwnd);
            self.hwnd = null;
        }
        if (self.module) |mod| {
            _ = api.FreeLibrary(mod);
            self.module = null;
        }
        self.unregister_fn = null;
    }
};

pub const RedrawGuard = struct {
    hwnd: api.HWND,

    pub fn begin(hwnd: api.HWND) RedrawGuard {
        if (hwnd != null) _ = api.SendMessageW(hwnd, api.WM_SETREDRAW, 0, 0);
        return .{ .hwnd = hwnd };
    }

    pub fn end(self: RedrawGuard) void {
        if (self.hwnd != null) {
            _ = api.SendMessageW(self.hwnd, api.WM_SETREDRAW, 1, 0);
            _ = api.InvalidateRect(self.hwnd, null, 1);
        }
    }
};

/// Enable Per-Monitor DPI v2 awareness, falling back to system DPI awareness.
pub fn enableSystemDpi() !void {
    const pmv2 = api.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2;
    if (api.AreDpiAwarenessContextsEqual(api.GetThreadDpiAwarenessContext(), pmv2) != 0) return;
    if (api.SetProcessDpiAwarenessContext(pmv2) != 0) return;
    const system_ctx = api.DPI_AWARENESS_CONTEXT_SYSTEM_AWARE;
    if (api.AreDpiAwarenessContextsEqual(api.GetThreadDpiAwarenessContext(), system_ctx) != 0) return;
    if (api.SetProcessDpiAwarenessContext(system_ctx) != 0) return;
    if (api.GetLastError() != core.ERROR_ACCESS_DENIED) return error.SetSystemDpiAwareness;
    switch (api.GetAwarenessFromDpiAwarenessContext(api.GetThreadDpiAwarenessContext())) {
        api.DPI_AWARENESS_UNAWARE, api.DPI_AWARENESS_SYSTEM_AWARE, api.DPI_AWARENESS_PER_MONITOR_AWARE => {},
        else => return error.SetSystemDpiAwareness,
    }
}

fn isEscapeKey(message: *const api.MSG) bool {
    return message.message == api.WM_KEYDOWN and message.wParam == api.VK_ESCAPE;
}

fn isComboBoxClass(hwnd: api.HWND) bool {
    var name: [32]u16 = undefined;
    const len = api.GetClassNameW(hwnd, &name, name.len);
    return len == 8 and std.os.windows.eqlIgnoreCaseWTF16(name[0..8], wide("ComboBox"));
}

fn isComboDropdownOpen(hwnd: api.HWND) bool {
    var current: api.HWND = hwnd;
    var depth: usize = 0;
    while (current != null and depth < 2) : (depth += 1) {
        if (isComboBoxClass(current)) {
            return api.SendMessageW(current, api.CB_GETDROPPEDSTATE, 0, 0) != 0;
        }
        current = api.GetParent(current);
    }
    return false;
}

pub fn shouldCloseOnEscape(message: *const api.MSG) bool {
    if (!isEscapeKey(message)) return false;
    const target = api.GetFocus() orelse message.hwnd;
    if (target != null and isComboDropdownOpen(target)) return false;
    return true;
}

pub fn filterDialogMessageForRoot(
    hwnd: api.HWND,
    root: api.HWND,
    message: *api.MSG,
    require_enabled: bool,
    reveal_ctx: *anyopaque,
    reveal_fn: *const fn (*anyopaque, api.HWND) bool,
    ctx: *anyopaque,
    close_on_escape: bool,
    on_resize: ?*const fn (*anyopaque) void,
) bool {
    if (hwnd == null or hwnd != root or api.IsWindowVisible(hwnd) == 0 or (require_enabled and api.IsWindowEnabled(hwnd) == 0)) return false;
    if (isEscapeKey(message)) {
        if (!shouldCloseOnEscape(message)) return false;
        if (close_on_escape) {
            _ = api.SendMessageW(hwnd, api.WM_CLOSE, 0, 0);
            return true;
        }
    }
    const tab = message.message == api.WM_KEYDOWN and message.wParam == api.VK_TAB;
    if (api.IsDialogMessageW(hwnd, message) == 0) return false;
    if (tab and reveal_fn(reveal_ctx, hwnd)) {
        if (on_resize) |cb| cb(ctx);
    }
    return true;
}

fn createChildWindowRaw(
    parent: api.HWND,
    class_name: [:0]const u16,
    caption: [:0]const u16,
    style: api.DWORD,
    id: api.HMENU,
) api.HWND {
    return api.CreateWindowExW(
        0,
        class_name,
        caption,
        @as(api.DWORD, api.WS_CHILD | api.WS_CLIPSIBLINGS) | style,
        0,
        0,
        1,
        1,
        parent,
        id,
        api.GetModuleHandleW(null),
        null,
    );
}

pub fn createChildControlWide(parent: api.HWND, kind: [:0]const u16, caption: [:0]const u16, styles: api.DWORD, id: usize, visible: bool) api.HWND {
    const visibility: api.DWORD = if (visible) api.WS_VISIBLE else 0;
    return createChildWindowRaw(
        parent,
        kind,
        caption,
        visibility | styles,
        if (id == 0) null else @ptrFromInt(id),
    );
}

pub fn trackAnchoredPopupMenu(owner: api.HWND, anchor: api.HWND, menu: api.HMENU, extra_flags: api.UINT) usize {
    var at: api.POINT = undefined;
    if (anchor != null) {
        var rect: api.RECT = undefined;
        if (api.GetWindowRect(anchor, &rect) == 0) return 0;
        at = .{ .x = rect.left, .y = rect.bottom };
    } else if (api.GetCursorPos(&at) == 0) return 0;
    bringToForeground(owner);
    const raw_cmd = api.TrackPopupMenu(menu, @as(api.UINT, api.TPM_RETURNCMD | api.TPM_NONOTIFY) | extra_flags, at.x, at.y, 0, owner, null);
    const command: usize = if (raw_cmd <= 0) 0 else @intCast(raw_cmd);
    if (owner != null) _ = api.PostMessageW(owner, api.WM_NULL, 0, 0);
    return command;
}

pub fn messageBoxW(owner: api.HWND, message: [:0]const u16, title: [:0]const u16, flags: api.UINT) c_int {
    return api.MessageBoxW(owner, message.ptr, title.ptr, flags);
}

pub fn addComboChoice(box: api.HWND, value: []const u8) !void {
    var stack = std.heap.stackFallback(512, heap);
    const alloc = stack.get();
    const wide_text = try std.unicode.utf8ToUtf16LeAllocZ(alloc, value);
    defer alloc.free(wide_text);
    if (api.SendMessageW(box, api.CB_ADDSTRING, 0, @bitCast(@intFromPtr(wide_text.ptr))) < 0)
        return error.UpdateDesktopList;
}

pub fn addComboWide(box: api.HWND, value: [:0]const u16) bool {
    return api.SendMessageW(box, api.CB_ADDSTRING, 0, @bitCast(@intFromPtr(value.ptr))) >= 0;
}

pub fn setComboChoice(box: api.HWND, index: usize) void {
    _ = api.SendMessageW(box, api.CB_SETCURSEL, index, 0);
}

pub fn setComboChoiceIfChanged(box: api.HWND, index: usize) bool {
    if (getComboChoice(box) == index) return false;
    setComboChoice(box, index);
    return true;
}

pub fn getComboChoice(box: api.HWND) ?usize {
    const item = api.SendMessageW(box, api.CB_GETCURSEL, 0, 0);
    return if (item < 0) null else @intCast(item);
}

pub fn fillComboChoices(box: api.HWND, items: anytype, first: ?[]const u8) !void {
    const redraw = RedrawGuard.begin(box);
    defer redraw.end();
    _ = api.SendMessageW(box, api.CB_RESETCONTENT, 0, 0);
    errdefer _ = api.SendMessageW(box, api.CB_RESETCONTENT, 0, 0);
    const total: usize = items.len + @intFromBool(first != null);
    if (total > 16) {
        var bytes: usize = if (first) |label| (label.len + 1) * 2 else 0;
        for (items) |entry| bytes +|= (entry.name.len + 1) * 2;
        _ = api.SendMessageW(box, api.CB_INITSTORAGE, total, @intCast(@min(bytes, std.math.maxInt(api.LRESULT))));
    }
    if (first) |label| try addComboChoice(box, label);
    for (items) |entry| try addComboChoice(box, entry.name);
}

pub fn setText(hwnd: api.HWND, value: []const u8) void {
    var stack = std.heap.stackFallback(512, heap);
    const allocator = stack.get();
    const buffer = std.unicode.utf8ToUtf16LeAllocZ(allocator, value) catch return;
    defer allocator.free(buffer);
    _ = api.SetWindowTextW(hwnd, buffer);
}

pub fn setTextChecked(hwnd: api.HWND, value: []const u8) bool {
    var stack = std.heap.stackFallback(512, heap);
    const allocator = stack.get();
    const buffer = std.unicode.utf8ToUtf16LeAllocZ(allocator, value) catch return false;
    defer allocator.free(buffer);
    // These controls are owned by this thread. Use their acknowledgement of the text update.
    return api.SendMessageW(hwnd, api.WM_SETTEXT, 0, @bitCast(@intFromPtr(buffer.ptr))) > 0;
}

pub fn text(hwnd: api.HWND, allocator: std.mem.Allocator) ![]const u8 {
    const raw_size = api.GetWindowTextLengthW(hwnd);
    const size: usize = if (raw_size <= 0) 0 else @intCast(raw_size);
    var stack = std.heap.stackFallback(1024, allocator);
    const scratch = stack.get();
    const buffer = try scratch.alloc(u16, size + 1);
    defer scratch.free(buffer);
    const max_len: c_int = @intCast(@min(buffer.len, std.math.maxInt(c_int)));
    const raw_actual = api.GetWindowTextW(hwnd, buffer.ptr, max_len);
    const actual: usize = if (raw_actual <= 0) 0 else @min(@as(usize, @intCast(raw_actual)), buffer.len);
    return std.unicode.utf16LeToUtf8Alloc(allocator, buffer[0..actual]);
}

pub fn currentExecutable(allocator: std.mem.Allocator) ![:0]u16 {
    var small: [1024]u16 = undefined;
    const count = core.GetModuleFileNameW(null, &small, small.len);
    if (count == 0) return error.ExecutablePath;
    if (count < small.len) return allocator.dupeZ(u16, small[0..count]);
    const large = try heap.alloc(u16, 32768);
    defer heap.free(large);
    const full = core.GetModuleFileNameW(null, large.ptr, @intCast(large.len));
    if (full == 0 or full >= large.len) return error.ExecutablePath;
    return allocator.dupeZ(u16, large[0..full]);
}

pub fn rgb(r: u8, g: u8, b: u8) api.COLORREF {
    return @as(api.COLORREF, r) | (@as(api.COLORREF, g) << 8) | (@as(api.COLORREF, b) << 16);
}

threadlocal var cached_high_contrast: ?bool = null;

pub fn isHighContrast() bool {
    if (cached_high_contrast) |cached| return cached;
    var info = std.mem.zeroes(api.HIGHCONTRASTW);
    info.cbSize = @sizeOf(api.HIGHCONTRASTW);
    const active = api.SystemParametersInfoW(api.SPI_GETHIGHCONTRAST, info.cbSize, &info, 0) != 0 and
        (info.dwFlags & api.HCF_HIGHCONTRASTON) != 0;
    cached_high_contrast = active;
    return active;
}

pub fn invalidateSystemThemeCache() void {
    cached_high_contrast = null;
}

pub fn alertTextColor() api.COLORREF {
    // Fall back to system text color under High Contrast so legibility is preserved.
    if (isHighContrast()) return api.GetSysColor(api.COLOR_WINDOWTEXT);
    return rgb(0xB4, 0x23, 0x18);
}

fn forwardSysColorChange(child: api.HWND, _: api.LPARAM) callconv(.winapi) api.BOOL {
    _ = api.SendMessageW(child, api.WM_SYSCOLORCHANGE, 0, 0);
    return 1;
}

pub fn handleSysColorChange(hwnd: api.HWND, message: api.UINT) bool {
    if (message == api.WM_SETTINGCHANGE) {
        invalidateSystemThemeCache();
        return false;
    }
    if (message != api.WM_SYSCOLORCHANGE and message != api.WM_THEMECHANGED) return false;
    invalidateSystemThemeCache();
    if (message == api.WM_SYSCOLORCHANGE and hwnd != null) {
        _ = api.EnumChildWindows(hwnd, forwardSysColorChange, 0);
    }
    _ = api.RedrawWindow(hwnd, null, null, api.RDW_INVALIDATE | api.RDW_ERASE | api.RDW_ALLCHILDREN);
    return message == api.WM_SYSCOLORCHANGE;
}

pub fn syncWindowDpiSize(hwnd: api.HWND, initial_dpi: Dpi, width_dip: i32, height_dip: i32) Dpi {
    const actual = Dpi.forWindow(hwnd);
    if (hwnd != null and actual.value != initial_dpi.value) {
        _ = api.SetWindowPos(
            hwnd,
            null,
            0,
            0,
            actual.pixels(width_dip),
            actual.pixels(height_dip),
            api.SWP_NOMOVE | api.SWP_NOZORDER | api.SWP_NOACTIVATE,
        );
    }
    return actual;
}

const GetDpiForMonitorFn = *const fn (api.HMONITOR, c_int, *api.UINT, *api.UINT) callconv(.winapi) core.HRESULT;
var shcore_once = std.once(loadShcore);
var get_dpi_for_monitor_fn: ?GetDpiForMonitorFn = null;

fn loadShcore() void {
    const mod = api.GetModuleHandleW(wide("shcore.dll")) orelse
        api.LoadLibraryExW(wide("shcore.dll"), null, core.LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (mod) |handle| {
        if (core.GetProcAddress(handle, "GetDpiForMonitor")) |proc| {
            get_dpi_for_monitor_fn = @ptrCast(@alignCast(proc));
        }
    }
}

fn resolveGetDpiForMonitor() ?GetDpiForMonitorFn {
    shcore_once.call();
    return get_dpi_for_monitor_fn;
}

/// Exact integer equivalent of Win32 `MulDiv(a, b, denom)` for positive `b` and `denom` (half away from zero).
inline fn mulDivPos(a: i32, b: u32, comptime denom: i64) i32 {
    const product = @as(i64, a) * @as(i64, b);
    const half = @divTrunc(denom, 2);
    return @intCast(if (product >= 0) @divTrunc(product + half, denom) else @divTrunc(product - half, denom));
}

pub const Dpi = struct {
    value: u32 = 96,

    pub fn system() Dpi {
        const dpi = api.GetDpiForSystem();
        return if (dpi == 0) .{} else .{ .value = dpi };
    }

    pub fn forWindow(hwnd: api.HWND) Dpi {
        if (hwnd == null) return system();
        const dpi = api.GetDpiForWindow(hwnd);
        return if (dpi == 0) system() else .{ .value = dpi };
    }

    pub fn forMonitor(monitor: api.HMONITOR) ?Dpi {
        if (monitor == null) return null;
        const func = resolveGetDpiForMonitor() orelse return null;
        var x: api.UINT = 0;
        var y: api.UINT = 0;
        if (func(monitor, 0, &x, &y) >= 0 and x != 0) return .{ .value = x };
        return null;
    }

    pub fn fromDpiChanged(wparam: api.WPARAM) Dpi {
        const dpi: u32 = low(wparam);
        return if (dpi == 0) system() else .{ .value = dpi };
    }

    pub fn applySuggestedRect(hwnd: api.HWND, lparam: api.LPARAM) void {
        if (lparam == 0) return;
        const rect: *const api.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
        _ = api.SetWindowPos(
            hwnd,
            null,
            rect.left,
            rect.top,
            rect.right - rect.left,
            rect.bottom - rect.top,
            api.SWP_NOZORDER | api.SWP_NOACTIVATE,
        );
    }

    pub fn pixels(self: Dpi, units: i32) i32 {
        return mulDivPos(units, self.value, 96);
    }

    pub fn fittingUnits(self: Dpi, dimension: i32) i32 {
        // Invert the positive MulDiv rounding so the result still fits in the measured pixels.
        return @intCast(@divFloor(@as(i64, dimension) * 96 + 47, self.value));
    }

    pub const heading_pt: i32 = 11;
    pub const body_pt: i32 = 10;
    pub const caption_pt: i32 = 9;

    pub fn fontHeight(self: Dpi) i32 {
        return -mulDivPos(body_pt, self.value, 72);
    }

    fn headingHeight(self: Dpi) i32 {
        return -mulDivPos(heading_pt, self.value, 72);
    }

    fn captionHeight(self: Dpi) i32 {
        return -mulDivPos(caption_pt, self.value, 72);
    }
};

pub const GuiFont = struct {
    handle: api.HFONT = null,
    body_bold: api.HFONT = null,
    heading: api.HFONT = null,
    caption: api.HFONT = null,
    line_height: i32 = 16,
    shared: bool = false,

    const CacheEntry = struct {
        dpi: u32 = 0,
        font: GuiFont = .{},
    };

    const SharedCache = struct {
        mutex: core.sync.OrderedMutex(0) = .{},
        entries: [8]CacheEntry = [_]CacheEntry{.{}} ** 8,
        count: usize = 0,

        fn get(self: *SharedCache, dpi: Dpi) ?GuiFont {
            self.mutex.lock();
            defer self.mutex.unlock();
            for (self.entries[0..self.count]) |entry| {
                if (entry.dpi == dpi.value) return entry.font;
            }
            return null;
        }

        fn putOrGet(self: *SharedCache, dpi: Dpi, candidate: GuiFont) struct { font: GuiFont, inserted: bool } {
            self.mutex.lock();
            defer self.mutex.unlock();
            for (self.entries[0..self.count]) |entry| {
                if (entry.dpi == dpi.value) return .{ .font = entry.font, .inserted = false };
            }
            if (self.count < self.entries.len) {
                var stored = candidate;
                stored.shared = true;
                self.entries[self.count] = .{ .dpi = dpi.value, .font = stored };
                self.count += 1;
                return .{ .font = stored, .inserted = true };
            }
            return .{ .font = candidate, .inserted = false };
        }
        fn clear(self: *SharedCache) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            for (self.entries[0..self.count]) |*entry| {
                entry.font.shared = false;
                entry.font.deinit();
                entry.dpi = 0;
            }
            self.count = 0;
        }
    };

    var shared_cache: SharedCache = .{};

    /// Releases all cached shared `HFONT` GDI handles at process shutdown (only call after all top-level windows are destroyed).
    pub fn clearSharedCache() void {
        shared_cache.clear();
    }

    pub fn init(dpi: Dpi) !GuiFont {
        if (shared_cache.get(dpi)) |cached| return cached;
        const body = createFont(dpi.fontHeight(), api.FW_NORMAL) orelse return error.CreateDesktopFont;
        errdefer _ = api.DeleteObject(api.gdiObj(body));
        const body_bold = createFont(dpi.fontHeight(), api.FW_SEMIBOLD) orelse return error.CreateDesktopFont;
        errdefer _ = api.DeleteObject(api.gdiObj(body_bold));
        const heading = createFont(dpi.headingHeight(), api.FW_SEMIBOLD) orelse return error.CreateDesktopFont;
        errdefer _ = api.DeleteObject(api.gdiObj(heading));
        const caption = createFont(dpi.captionHeight(), api.FW_NORMAL) orelse return error.CreateDesktopFont;
        errdefer _ = api.DeleteObject(api.gdiObj(caption));
        var created: GuiFont = .{
            .handle = body,
            .body_bold = body_bold,
            .heading = heading,
            .caption = caption,
            .line_height = measureLineHeight(body, dpi.pixels(16)),
            .shared = false,
        };
        const result = shared_cache.putOrGet(dpi, created);
        if (!result.inserted and result.font.shared) {
            created.deinit();
        }
        return result.font;
    }

    pub fn replace(self: *GuiFont, dpi: Dpi) !GuiFont {
        const next = try GuiFont.init(dpi);
        const previous = self.*;
        self.* = next;
        return previous;
    }

    pub fn initOrReplace(self: *GuiFont, dpi: Dpi) !void {
        var previous = try self.replace(dpi);
        previous.deinit();
    }

    pub fn deinit(self: *GuiFont) void {
        if (!self.shared) {
            if (self.handle) |font| _ = api.DeleteObject(api.gdiObj(font));
            if (self.body_bold) |font| _ = api.DeleteObject(api.gdiObj(font));
            if (self.heading) |font| _ = api.DeleteObject(api.gdiObj(font));
            if (self.caption) |font| _ = api.DeleteObject(api.gdiObj(font));
        }
        self.* = .{};
    }

    const HierarchyApply = struct {
        body: api.HFONT,
        heading: api.HFONT,
        caption: api.HFONT,
        headings: []const api.HWND,
        captions: []const api.HWND,

        fn visit(child: api.HWND, param: api.LPARAM) callconv(.winapi) api.BOOL {
            const ctx: *const @This() = @ptrFromInt(@as(usize, @bitCast(param)));
            var selected = ctx.body;
            for (ctx.headings) |target| {
                if (target != null and target == child) {
                    selected = ctx.heading;
                    break;
                }
            } else {
                for (ctx.captions) |target| {
                    if (target != null and target == child) {
                        selected = ctx.caption;
                        break;
                    }
                }
            }
            _ = api.SendMessageW(child, api.WM_SETFONT, number(selected), 0);
            return 1;
        }
    };

    pub fn applyHierarchy(self: GuiFont, window: api.HWND, headings: []const api.HWND, captions: []const api.HWND, redraw: bool) void {
        if (window == null) return;
        const ctx: HierarchyApply = .{
            .body = self.handle,
            .heading = self.heading orelse self.handle,
            .caption = self.caption orelse self.handle,
            .headings = headings,
            .captions = captions,
        };
        _ = api.EnumChildWindows(window, HierarchyApply.visit, @bitCast(@intFromPtr(&ctx)));
        if (redraw and api.IsWindowVisible(window) != 0) {
            _ = api.RedrawWindow(window, null, null, api.RDW_INVALIDATE | api.RDW_ALLCHILDREN);
        }
    }

    fn createFont(height: i32, weight: c_int) api.HFONT {
        return api.CreateFontW(
            height,
            0,
            0,
            0,
            weight,
            0,
            0,
            0,
            api.DEFAULT_CHARSET,
            api.OUT_DEFAULT_PRECIS,
            api.CLIP_DEFAULT_PRECIS,
            api.CLEARTYPE_QUALITY,
            api.DEFAULT_PITCH,
            wide("Yu Gothic UI"),
        );
    }

    fn measureLineHeight(font: api.HFONT, fallback: i32) i32 {
        const dc = api.GetDC(null) orelse return fallback;
        defer _ = api.ReleaseDC(null, dc);
        const previous = api.SelectObject(dc, api.gdiObj(font));
        defer _ = api.SelectObject(dc, previous);
        var metrics = std.mem.zeroes(api.TEXTMETRICW);
        if (api.GetTextMetricsW(dc, &metrics) == 0) return fallback;
        return @max(1, metrics.tmHeight + metrics.tmExternalLeading);
    }
};

pub const modal_dialog_property = ui_contract.modal_dialog_property;
const non_modal_ex_styles: api.DWORD = api.WS_EX_NOACTIVATE | api.WS_EX_TRANSPARENT | api.WS_EX_TOOLWINDOW;

fn parentHasSuccessor(parent: api.HWND, current_dialog: api.HWND) bool {
    const popup = api.GetWindow(parent, api.GW_ENABLEDPOPUP);
    if (popup != null and popup != parent and popup != current_dialog and
        api.GetWindow(popup, api.GW_OWNER) == parent and api.IsWindowVisible(popup) != 0)
    {
        if (api.GetPropW(popup, modal_dialog_property) != null) return true;
        const ex_style: api.DWORD = @truncate(@as(usize, @bitCast(api.GetWindowLongPtrW(popup, api.GWL_EXSTYLE))));
        if ((ex_style & non_modal_ex_styles) == 0) return true;
    }
    return false;
}

/// Shared parent-window disable/restore helper for owned modal dialogs.
pub const ModalOwner = struct {
    parent: api.HWND = null,
    was_enabled: bool = false,

    /// Records `parent` and its prior enabled state in-place BEFORE invoking `EnableWindow(parent, 0)`
    /// so a reentrant `close()` / `unlock()` during synchronous `WM_ENABLE` restores `parent` and
    /// is never overwritten on return.
    pub fn lockInPlace(self: *ModalOwner, parent: api.HWND) void {
        self.* = .{};
        if (parent == null or api.IsWindow(parent) == 0) return;
        const enabled = api.IsWindowEnabled(parent) != 0;
        self.* = .{ .parent = parent, .was_enabled = enabled };
        if (enabled) _ = api.EnableWindow(parent, 0);
    }

    pub fn unlock(self: *ModalOwner, current_dialog: api.HWND) bool {
        const parent = self.parent;
        const should_enable = self.was_enabled;
        self.* = .{};
        if (!should_enable or parent == null or api.IsWindow(parent) == 0) return true;
        if (parentHasSuccessor(parent, current_dialog)) return true;
        if (api.IsWindowEnabled(parent) == 0) _ = api.EnableWindow(parent, 1);
        if (api.IsWindow(parent) == 0 or parentHasSuccessor(parent, current_dialog)) return true;
        if (api.IsWindowEnabled(parent) == 0) {
            self.* = .{ .parent = parent, .was_enabled = true };
            return false;
        }
        return true;
    }

    pub fn restoreFocus(current_dialog: api.HWND, parent: api.HWND, original_focus: api.HWND) void {
        if (parent == null or api.IsWindowVisible(parent) == 0 or api.IsWindowEnabled(parent) == 0) return;
        const current = api.GetForegroundWindow();
        if (current != current_dialog and current != parent) return;
        bringToForeground(parent);
        if (api.GetForegroundWindow() == parent and original_focus != null and api.IsChild(parent, original_focus) != 0 and
            api.IsWindowVisible(original_focus) != 0 and api.IsWindowEnabled(original_focus) != 0)
            _ = api.SetFocus(original_focus);
    }

    pub fn releaseAndRestoreFocus(self: *ModalOwner, current_dialog: api.HWND, original_focus: api.HWND) bool {
        const parent = self.parent orelse return true;
        if (api.IsWindow(parent) == 0 or api.GetWindow(current_dialog, api.GW_OWNER) != parent) {
            self.* = .{};
            return true;
        }
        const owned = api.GetForegroundWindow() == current_dialog;
        if (!self.unlock(current_dialog)) return false;
        if (owned) restoreFocus(current_dialog, parent, original_focus);
        return true;
    }
};

/// Buffer-free `(len, Wyhash)` text cache preventing redundant `SetWindowTextW` / `WM_SETTEXT` calls
/// for strings of any length without fixed caller-side buffers.
pub const CachedText = struct {
    len: usize = 0,
    hash: ?u64 = null,

    pub fn matches(self: CachedText, value: []const u8) bool {
        return self.hash != null and self.len == value.len and self.hash.? == std.hash.Wyhash.hash(0, value);
    }

    pub fn store(self: *CachedText, value: []const u8) void {
        self.len = value.len;
        self.hash = std.hash.Wyhash.hash(0, value);
    }

    pub fn reset(self: *CachedText) void {
        self.* = .{};
    }

    pub fn set(self: *CachedText, hwnd: api.HWND, value: []const u8) bool {
        if (self.matches(value)) return false;
        setText(hwnd, value);
        self.store(value);
        return true;
    }

    pub fn setChecked(self: *CachedText, hwnd: api.HWND, value: []const u8) ?bool {
        if (self.matches(value)) return false;
        if (!setTextChecked(hwnd, value)) return null;
        self.store(value);
        return true;
    }
};

pub const MonitorContext = struct {
    dpi: Dpi,
    work_area: ?api.RECT,
};

/// Fast work-area lookup without incurring `GetDpiForMonitor` (hot on `WM_GETMINMAXINFO`).
pub fn workArea(window: api.HWND) ?api.RECT {
    const monitor = api.MonitorFromWindow(window, api.MONITOR_DEFAULTTONEAREST);
    var info = std.mem.zeroes(api.MONITORINFO);
    info.cbSize = @sizeOf(api.MONITORINFO);
    return if (api.GetMonitorInfoW(monitor, &info) != 0) info.rcWork else null;
}

pub fn monitorInfo(window: api.HWND) MonitorContext {
    const monitor = api.MonitorFromWindow(window, api.MONITOR_DEFAULTTONEAREST);
    var info = std.mem.zeroes(api.MONITORINFO);
    info.cbSize = @sizeOf(api.MONITORINFO);
    const work_area = if (api.GetMonitorInfoW(monitor, &info) != 0) info.rcWork else null;
    const dpi = Dpi.forMonitor(monitor) orelse Dpi.forWindow(window);
    return .{ .dpi = dpi, .work_area = work_area };
}

pub fn workAreaForDpiChanged(window: api.HWND, lparam: api.LPARAM) ?api.RECT {
    if (lparam != 0) {
        const suggested: *const api.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
        const monitor = api.MonitorFromRect(suggested, api.MONITOR_DEFAULTTONEAREST);
        var info = std.mem.zeroes(api.MONITORINFO);
        info.cbSize = @sizeOf(api.MONITORINFO);
        if (api.GetMonitorInfoW(monitor, &info) != 0) return info.rcWork;
    }
    return workArea(window);
}

fn placeCenteredInArea(window: api.HWND, center_rect: ?api.RECT, area: api.RECT, own: api.RECT) struct { width: i32, height: i32 } {
    const area_w = @max(area.right - area.left, 0);
    const area_h = @max(area.bottom - area.top, 0);
    const own_w = @max(own.right - own.left, 0);
    const own_h = @max(own.bottom - own.top, 0);
    const width = @min(own_w, area_w);
    const height = @min(own_h, area_h);
    const left = if (center_rect) |ref| ref.left + @divTrunc(ref.right - ref.left - width, 2) else own.left;
    const top = if (center_rect) |ref| ref.top + @divTrunc(ref.bottom - ref.top - height, 2) else own.top;
    const max_x = @max(area.left, area.right - width);
    const max_y = @max(area.top, area.bottom - height);
    const x = std.math.clamp(left, area.left, max_x);
    const y = std.math.clamp(top, area.top, max_y);
    if (x != own.left or y != own.top or width != own_w or height != own_h) {
        _ = api.SetWindowPos(window, null, x, y, width, height, api.SWP_NOZORDER | api.SWP_NOACTIVATE);
    }
    return .{ .width = width, .height = height };
}

pub fn resizeTopLevelNoActivate(window: api.HWND, width: i32, height: i32) bool {
    return api.SetWindowPos(window, null, 0, 0, width, height, api.SWP_NOMOVE | api.SWP_NOZORDER | api.SWP_NOACTIVATE) != 0;
}

pub fn placeTopLevelNoActivate(window: api.HWND, x: i32, y: i32, width: i32, height: i32, move: bool, show_topmost: bool) bool {
    var flags: api.UINT = if (show_topmost)
        api.SWP_NOACTIVATE | api.SWP_SHOWWINDOW
    else
        api.SWP_NOZORDER | api.SWP_NOACTIVATE;
    if (!move) flags |= api.SWP_NOMOVE;
    return api.SetWindowPos(window, if (show_topmost) api.HWND_TOPMOST else null, x, y, width, height, flags) != 0;
}

pub fn fitWindow(window: api.HWND, owner: api.HWND) void {
    const visible_owner = if (owner != null and api.IsWindowVisible(owner) != 0) owner else null;
    const anchor = visible_owner orelse window;
    var own: api.RECT = undefined;
    if (api.GetWindowRect(window, &own) == 0) return;
    const area = workArea(anchor) orelse return;
    const center_rect: ?api.RECT = if (visible_owner) |parent| blk: {
        var parent_rect: api.RECT = undefined;
        if (api.GetWindowRect(parent, &parent_rect) != 0) break :blk parent_rect;
        break :blk area;
    } else if (owner != null) area else null;
    const placed = placeCenteredInArea(window, center_rect, area, own);
    // Moving across mixed-DPI monitors can trigger WM_DPICHANGED synchronously and resize the window;
    // re-center and re-clamp once using the post-DPI dimensions so the dialog never overflows the work area.
    var after: api.RECT = undefined;
    if (api.GetWindowRect(window, &after) != 0 and
        ((after.right - after.left) != placed.width or (after.bottom - after.top) != placed.height))
    {
        _ = placeCenteredInArea(window, center_rect, area, after);
    }
}

// ============================================================================
// Virtual SysListView32 (`LVS_OWNERDATA`) Helpers
// ============================================================================

pub const ColumnSpec = struct {
    title: ?[:0]const u16 = null,
    width_px: i32,
};

var listview_controls_ready = std.atomic.Value(bool).init(false);

pub fn ensureListViewControls() bool {
    if (listview_controls_ready.load(.acquire)) return true;
    var controls = api.INITCOMMONCONTROLSEX{ .dwSize = @sizeOf(api.INITCOMMONCONTROLSEX), .dwICC = api.ICC_LISTVIEW_CLASSES };
    if (api.InitCommonControlsEx(&controls) == 0) return false;
    listview_controls_ready.store(true, .release);
    return true;
}

/// Creates a virtual single-selection Report SysListView32 (`LVS_OWNERDATA`) with Unicode + double buffering.
pub fn createVirtualListView(parent: api.HWND, extra_style: api.DWORD, id: anytype, columns: []const ColumnSpec) !api.HWND {
    const style: api.DWORD = api.WS_VISIBLE | api.WS_TABSTOP | api.WS_BORDER |
        api.LVS_REPORT | api.LVS_SINGLESEL | api.LVS_SHOWSELALWAYS | api.LVS_OWNERDATA | extra_style;
    const control_id: api.HMENU = switch (@TypeOf(id)) {
        @TypeOf(null) => null,
        else => @ptrFromInt(@intFromEnum(id)),
    };
    const list = createChildWindowRaw(
        parent,
        wide("SysListView32"),
        wide(""),
        style,
        control_id,
    ) orelse return error.CreateDesktopControl;
    errdefer _ = api.DestroyWindow(list);
    _ = api.SendMessageW(list, api.CCM_SETUNICODEFORMAT, 1, 0);
    _ = api.SendMessageW(list, api.LVM_SETEXTENDEDLISTVIEWSTYLE, 0, api.LVS_EX_FULLROWSELECT | api.LVS_EX_DOUBLEBUFFER);
    for (columns, 0..) |col, idx| {
        var lv_col = std.mem.zeroes(api.LVCOLUMNW);
        lv_col.mask = api.LVCF_WIDTH | (if (col.title != null) api.LVCF_TEXT else @as(api.UINT, 0));
        lv_col.cx = col.width_px;
        if (col.title) |title| lv_col.pszText = @constCast(title.ptr);
        if (api.SendMessageW(list, api.LVM_INSERTCOLUMNW, idx, @bitCast(@intFromPtr(&lv_col))) < 0)
            return error.CreateListViewColumn;
    }
    return list;
}

pub fn setVirtualListCount(list: api.HWND, count: usize, flags: api.LPARAM) bool {
    return api.SendMessageW(list, api.LVM_SETITEMCOUNT, count, flags) != 0;
}

pub fn listSelectedIndex(list: api.HWND) ?usize {
    const index = api.SendMessageW(list, api.LVM_GETNEXTITEM, @bitCast(@as(isize, -1)), api.LVNI_SELECTED);
    return if (index < 0) null else @intCast(index);
}

pub fn listSetSingleSelectionFrom(list: api.HWND, current: ?usize, target: ?usize, ensure_visible: bool) void {
    if (current == target) {
        if (ensure_visible) {
            if (target) |idx| _ = api.SendMessageW(list, api.LVM_ENSUREVISIBLE, idx, 0);
        }
        return;
    }
    var state = std.mem.zeroes(api.LVITEMW);
    state.stateMask = api.LVIS_SELECTED | api.LVIS_FOCUSED;
    if (current) |prev| {
        state.state = 0;
        _ = api.SendMessageW(list, api.LVM_SETITEMSTATE, prev, @bitCast(@intFromPtr(&state)));
    }
    if (target) |idx| {
        state.state = api.LVIS_SELECTED | api.LVIS_FOCUSED;
        _ = api.SendMessageW(list, api.LVM_SETITEMSTATE, idx, @bitCast(@intFromPtr(&state)));
        if (ensure_visible) _ = api.SendMessageW(list, api.LVM_ENSUREVISIBLE, idx, 0);
    }
}

pub fn listSetSingleSelection(list: api.HWND, target: ?usize, ensure_visible: bool) void {
    listSetSingleSelectionFrom(list, listSelectedIndex(list), target, ensure_visible);
}

pub fn listHitTest(list: api.HWND, x: i32, y: i32) ?usize {
    if (list == null) return null;
    var info: api.LVHITTESTINFO = .{ .pt = .{ .x = x, .y = y } };
    const idx = api.SendMessageW(list, api.LVM_HITTEST, 0, @bitCast(@intFromPtr(&info)));
    return if (idx < 0) null else @intCast(idx);
}

pub fn listItemRect(list: api.HWND, index: usize) ?api.RECT {
    if (list == null) return null;
    var rect = std.mem.zeroes(api.RECT);
    rect.left = api.LVIR_BOUNDS;
    return if (api.SendMessageW(list, api.LVM_GETITEMRECT, index, @bitCast(@intFromPtr(&rect))) != 0) rect else null;
}

pub fn listRedrawItem(list: api.HWND, index: usize) void {
    if (list == null) return;
    _ = api.SendMessageW(list, api.LVM_REDRAWITEMS, index, @intCast(index));
}

/// Triggers `WM_MEASUREITEM` recalculation on an `LVS_OWNERDRAWFIXED` ListView (e.g. after DPI/font changes).
pub fn refreshOwnerDrawListMetrics(list: api.HWND) void {
    if (list == null) return;
    _ = api.SetWindowPos(list, null, 0, 0, 0, 0, api.SWP_NOZORDER | api.SWP_NOMOVE | api.SWP_NOSIZE | api.SWP_NOACTIVATE | api.SWP_FRAMECHANGED);
}

pub fn writeDispInfoWide(item: *api.LVITEMW, src: []const u16) void {
    if (item.pszText == null or item.cchTextMax <= 0) return;
    const cap: usize = @intCast(item.cchTextMax);
    var len = @min(src.len, cap - 1);
    // Never leave an unpaired UTF-16 high surrogate at the truncation boundary.
    if (len > 0 and len < src.len and (src[len - 1] & 0xFC00) == 0xD800) {
        len -= 1;
    }
    const dst = item.pszText[0..cap];
    @memcpy(dst[0..len], src[0..len]);
    dst[len] = 0;
}

/// Handles `LVN_ODFINDITEMW` for virtual ListViews so both `LVM_FINDITEMW` and `WM_CHAR`
/// incremental keyboard navigation work natively on `LVS_OWNERDATA`.
pub fn handleVirtualFindItem(
    find: *const api.NMLVFINDITEMW,
    count: usize,
    ctx: anytype,
    comptime formatRowWide: fn (@TypeOf(ctx), usize, []u16) []const u16,
) api.LRESULT {
    if (count == 0 or find.lvfi.psz == null) return -1;
    const flags = find.lvfi.flags;
    if ((flags & (api.LVFI_STRING | api.LVFI_PARTIAL | api.LVFI_SUBSTRING)) == 0) return -1;
    const needle_ptr = find.lvfi.psz;
    var needle_len: usize = 0;
    while (needle_ptr[needle_len] != 0) : (needle_len += 1) {}
    if (needle_len == 0) return -1;
    const partial = (flags & (api.LVFI_PARTIAL | api.LVFI_SUBSTRING)) != 0;
    const wrap = (flags & api.LVFI_WRAP) != 0;
    const start: usize = if (find.iStart < 0) 0 else @min(@as(usize, @intCast(find.iStart)), count);
    var row_buf: [512]u16 = undefined;
    var step: usize = 0;
    const limit: usize = if (wrap) count else count - start;
    while (step < limit) : (step += 1) {
        const idx = (start + step) % count;
        const row_text = formatRowWide(ctx, idx, &row_buf);
        const matched = if (partial)
            row_text.len >= needle_len and api.FindStringOrdinal(api.FIND_STARTSWITH, row_text.ptr, @intCast(row_text.len), needle_ptr, @intCast(needle_len), 1) >= 0
        else
            row_text.len == needle_len and api.FindStringOrdinal(api.FIND_STARTSWITH, row_text.ptr, @intCast(row_text.len), needle_ptr, @intCast(needle_len), 1) >= 0;
        if (matched) return @intCast(idx);
    }
    return -1;
}

test "writeDispInfoWide does not split UTF-16 surrogate pairs on truncation" {
    const t = std.testing;
    // "a" + "😀" (0xD83D, 0xDE00) + "b"
    const src = [_]u16{ 'a', 0xD83D, 0xDE00, 'b' };
    var buf: [3]u16 = .{ 0xFFFF, 0xFFFF, 0xFFFF };
    var item: api.LVITEMW = std.mem.zeroes(api.LVITEMW);
    item.pszText = &buf;
    item.cchTextMax = 3; // max 2 units -> would cut after 0xD83D without surrogate guard
    writeDispInfoWide(&item, &src);
    try t.expectEqualSlices(u16, &[_]u16{ 'a', 0 }, buf[0..2]);

    var buf4: [4]u16 = .{ 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF };
    item.pszText = &buf4;
    item.cchTextMax = 4; // fits full surrogate pair
    writeDispInfoWide(&item, &src);
    try t.expectEqualSlices(u16, &[_]u16{ 'a', 0xD83D, 0xDE00, 0 }, buf4[0..4]);
}
