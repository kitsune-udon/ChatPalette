//! Pure-Zig Win32 FFI facade (zero `@cImport`) over `win_abi.zig` + `<shellapi.h>`,
//! `<commdlg.h>`, and `<commctrl.h>` ABI declarations; re-exports `win_ui.zig` helpers.
const std = @import("std");

pub const api = @import("win_abi.zig");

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

// Pure-Zig <commctrl.h> constants, structs, and comctl32 imports (Win64 ABI verified at comptime).
pub const ICC_LISTVIEW_CLASSES: api.DWORD = 0x0000_0001;
pub const CCM_SETUNICODEFORMAT: api.UINT = 0x2005;

pub const LVM_GETITEMCOUNT = api.LVM_GETITEMCOUNT;
pub const LVM_GETNEXTITEM: api.UINT = 0x100C;
pub const LVM_GETITEMRECT: api.UINT = 0x100E;
pub const LVM_ENSUREVISIBLE: api.UINT = 0x1013;
pub const LVM_SCROLL: api.UINT = 0x1014;
pub const LVM_REDRAWITEMS: api.UINT = 0x1015;
pub const LVM_SETCOLUMNWIDTH: api.UINT = 0x101E;
pub const LVM_GETTOPINDEX: api.UINT = 0x1027;
pub const LVM_GETCOUNTPERPAGE: api.UINT = 0x1028;
pub const LVM_SETITEMSTATE: api.UINT = 0x102B;
pub const LVM_SETITEMCOUNT: api.UINT = 0x102F;
pub const LVM_GETITEMSPACING: api.UINT = 0x1033;
pub const LVM_SETEXTENDEDLISTVIEWSTYLE: api.UINT = 0x1036;
pub const LVM_GETITEMW: api.UINT = 0x104B;
pub const LVM_FINDITEMW: api.UINT = 0x1053;
pub const LVM_INSERTCOLUMNW: api.UINT = 0x1061;
pub const LVM_GETITEMTEXTW: api.UINT = 0x1073;

pub const LVS_REPORT: api.DWORD = 0x0001;
pub const LVS_SINGLESEL: api.DWORD = 0x0004;
pub const LVS_SHOWSELALWAYS: api.DWORD = 0x0008;
pub const LVS_OWNERDATA: api.DWORD = 0x1000;
pub const LVS_NOCOLUMNHEADER: api.DWORD = 0x4000;
pub const LVS_NOSORTHEADER: api.DWORD = 0x8000;
pub const LVS_EX_FULLROWSELECT: api.LPARAM = 0x0000_0020;
pub const LVS_EX_DOUBLEBUFFER: api.LPARAM = 0x0001_0000;
pub const LVSICF_NOINVALIDATEALL: api.LPARAM = 0x0000_0001;
pub const LVSICF_NOSCROLL: api.LPARAM = 0x0000_0002;

pub const LVCF_WIDTH: api.UINT = 0x0002;
pub const LVCF_TEXT: api.UINT = 0x0004;
pub const LVIF_TEXT: api.UINT = 0x0001;
pub const LVIF_STATE: api.UINT = 0x0008;
pub const LVIS_FOCUSED: api.UINT = 0x0001;
pub const LVIS_SELECTED: api.UINT = 0x0002;
pub const LVNI_SELECTED: api.LPARAM = 0x0002;
pub const LVFI_PARAM: api.UINT = 0x0001;
pub const LVFI_STRING: api.UINT = 0x0002;
pub const LVFI_SUBSTRING: api.UINT = 0x0004;
pub const LVFI_PARTIAL: api.UINT = 0x0008;
pub const LVFI_WRAP: api.UINT = 0x0020;
pub const LVFI_NEARESTXY: api.UINT = 0x0040;
pub const LVIR_BOUNDS: api.LONG = 0;

pub const INITCOMMONCONTROLSEX = api.INITCOMMONCONTROLSEX;
pub const LVCOLUMNW = api.LVCOLUMNW;
pub const LVITEMW = api.LVITEMW;
pub const LVFINDINFOW = api.LVFINDINFOW;
pub const NMLISTVIEW = api.NMLISTVIEW;
pub const NMLVDISPINFOW = api.NMLVDISPINFOW;
pub const NMLVFINDITEMW = api.NMLVFINDITEMW;
pub const SUBCLASSPROC = api.SUBCLASSPROC;

pub const NOTIFYICONDATAW = api.NOTIFYICONDATAW;

pub const OPENFILENAMEW = api.OPENFILENAMEW;

pub const Shell_NotifyIconW = api.Shell_NotifyIconW;
pub const CommDlgExtendedError = api.CommDlgExtendedError;
pub const InitCommonControlsEx = api.InitCommonControlsEx;
pub const SetWindowSubclass = api.SetWindowSubclass;
pub const RemoveWindowSubclass = api.RemoveWindowSubclass;
pub const DefSubclassProc = api.DefSubclassProc;

pub fn enumChildWindows(hwnd: api.HWND, cb: api.WNDENUMPROC, param: api.LPARAM) api.BOOL {
    return api.EnumChildWindows(hwnd, cb, param);
}

pub fn enumThreadWindows(thread_id: api.DWORD, cb: api.WNDENUMPROC, param: api.LPARAM) api.BOOL {
    return api.EnumThreadWindows(thread_id, cb, param);
}

pub const ws_popup: api.DWORD = api.WS_POPUP;

/// Centralized registry of all WM_APP message IDs used in the desktop layer (sourced from `ui_contract`).
pub const app_msg = struct {
    const c = @import("ui_contract");
    pub const tray: api.UINT = c.wm_tray;
    pub const advance_reaction: api.UINT = c.wm_advance_reaction;
    pub const instance_recall: api.UINT = c.wm_instance_recall;
    pub const instance_present: api.UINT = c.wm_instance_present;
    pub const palette_manage: api.UINT = c.wm_palette_manage;
    pub const palette_support: api.UINT = c.wm_palette_support;
    pub const management_back: api.UINT = c.wm_management_back;
    pub const management_edit_allowed: api.UINT = c.wm_management_edit_allowed;
    pub const management_selection_sync: api.UINT = c.wm_management_selection_sync;
    pub const host_event: api.UINT = c.wm_host_event;
    pub const viewport_focus_changed: api.UINT = c.wm_viewport_focus_changed;
    pub const viewport_reflow: api.UINT = c.wm_viewport_reflow;

    comptime {
        if (c.wm_app_base != api.WM_APP) @compileError("ui_contract.wm_app_base mismatch with api.WM_APP");
        const all_ids = [_]api.UINT{
            tray,
            advance_reaction,
            instance_recall,
            instance_present,
            palette_manage,
            palette_support,
            management_back,
            management_edit_allowed,
            management_selection_sync,
            host_event,
            viewport_focus_changed,
            viewport_reflow,
        };
        if (all_ids.len != @typeInfo(@This()).@"struct".decls.len)
            @compileError("app_msg all_ids out of sync with pub decls");
        for (all_ids, 0..) |va, i| {
            for (all_ids[i + 1 ..]) |vb| {
                if (va == vb) @compileError("duplicate WM_APP message id");
            }
        }
    }
};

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

pub const heap = ui.heap;
pub const lvn_getdispinfo_w: i32 = -177;
pub const lvn_odfinditem_w: i32 = -179;
pub const lvn_itemchanged: i32 = -101;
pub const nm_click: i32 = -2;
pub const nm_dblclk: i32 = -3;

pub fn addListStringIndex(control: api.HWND, message: api.UINT, value: []const u8) !usize {
    var stack = std.heap.stackFallback(512, heap);
    const alloc = stack.get();
    const wide_text = try std.unicode.utf8ToUtf16LeAllocZ(alloc, value);
    defer alloc.free(wide_text);
    const added = api.SendMessageW(control, message, 0, @bitCast(@intFromPtr(wide_text.ptr)));
    if (added < 0) return error.UpdateDesktopList;
    return @intCast(added);
}

pub fn addListString(control: api.HWND, message: api.UINT, value: []const u8) !void {
    _ = try addListStringIndex(control, message, value);
}

pub const wide = ui.wide;

/// Formats into `buffer` without ever panicking or returning `NoSpaceLeft`,
/// truncating cleanly on a UTF-8 codepoint boundary when output exceeds `buffer.len`.
pub fn fmtTruncate(buffer: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    const TruncWriter = struct {
        buf: []u8,
        pos: usize = 0,

        fn writeAll(self: *@This(), bytes: []const u8) error{}!void {
            if (self.pos >= self.buf.len) return;
            const n = @min(bytes.len, self.buf.len - self.pos);
            @memcpy(self.buf[self.pos .. self.pos + n], bytes[0..n]);
            self.pos += n;
        }
    };
    var writer: TruncWriter = .{ .buf = buffer };
    const IoAdapter = struct {
        w: std.Io.Writer,
        target: *TruncWriter,

        fn drain(io_w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *@This() = @fieldParentPtr("w", io_w);
            const buffered = io_w.buffered();
            if (buffered.len > 0) {
                self.target.writeAll(buffered) catch {};
                io_w.end = 0;
            }
            var total: usize = 0;
            if (data.len > 0) {
                for (data[0 .. data.len - 1]) |chunk| {
                    self.target.writeAll(chunk) catch {};
                    total += chunk.len;
                }
                const last = data[data.len - 1];
                for (0..splat) |_| {
                    self.target.writeAll(last) catch {};
                    total += last.len;
                }
            }
            return total;
        }
    };
    const vtable: std.Io.Writer.VTable = .{ .drain = IoAdapter.drain };
    var adapter: IoAdapter = .{
        .w = .{ .vtable = &vtable, .buffer = &.{} },
        .target = &writer,
    };
    adapter.w.print(fmt, args) catch {};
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

pub fn copyWide(destination: []u16, source: []const u16) void {
    if (destination.len == 0) return;
    var pos: usize = 0;
    appendWide(destination, &pos, source);
    destination[pos] = 0;
}

pub fn quitExitCode(wparam: api.WPARAM) c_int {
    return @bitCast(@as(u32, @truncate(wparam)));
}

pub fn repostQuit(wparam: api.WPARAM) void {
    api.PostQuitMessage(quitExitCode(wparam));
}

pub const bringToForeground = ui.bringToForeground;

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

/// Enable Per-Monitor DPI v2 awareness, falling back to system DPI awareness.
pub fn enableSystemDpi() !void {
    const pmv2 = api.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2;
    if (api.AreDpiAwarenessContextsEqual(api.GetThreadDpiAwarenessContext(), pmv2) != 0) return;
    if (api.SetProcessDpiAwarenessContext(pmv2) != 0) return;
    const system_ctx = api.DPI_AWARENESS_CONTEXT_SYSTEM_AWARE;
    if (api.AreDpiAwarenessContextsEqual(api.GetThreadDpiAwarenessContext(), system_ctx) != 0) return;
    if (api.SetProcessDpiAwarenessContext(system_ctx) != 0) return;
    if (api.GetLastError() != api.ERROR_ACCESS_DENIED) return error.SetSystemDpiAwareness;
    switch (api.GetAwarenessFromDpiAwarenessContext(api.GetThreadDpiAwarenessContext())) {
        api.DPI_AWARENESS_UNAWARE, api.DPI_AWARENESS_SYSTEM_AWARE, api.DPI_AWARENESS_PER_MONITOR_AWARE => {},
        else => return error.SetSystemDpiAwareness,
    }
}

pub const surfaceBrush = ui.surfaceBrush;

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

pub fn filterDialogMessageVerified(
    hwnd: api.HWND,
    message: *api.MSG,
    reveal_ctx: *anyopaque,
    reveal_fn: *const fn (*anyopaque, api.HWND) bool,
    ctx: *anyopaque,
    on_escape: ?*const fn (*anyopaque) void,
    on_resize: ?*const fn (*anyopaque) void,
) bool {
    if (isEscapeKey(message)) {
        if (!shouldCloseOnEscape(message)) return false;
        if (on_escape) |escape_fn| {
            escape_fn(ctx);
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

pub fn filterDialogMessage(
    hwnd: api.HWND,
    message: *api.MSG,
    require_enabled: bool,
    reveal_ctx: *anyopaque,
    reveal_fn: *const fn (*anyopaque, api.HWND) bool,
    ctx: *anyopaque,
    on_escape: ?*const fn (*anyopaque) void,
    on_resize: ?*const fn (*anyopaque) void,
) bool {
    if (hwnd == null or api.IsWindowVisible(hwnd) == 0 or (require_enabled and api.IsWindowEnabled(hwnd) == 0) or
        (message.hwnd != hwnd and api.IsChild(hwnd, message.hwnd) == 0)) return false;
    return filterDialogMessageVerified(hwnd, message, reveal_ctx, reveal_fn, ctx, on_escape, on_resize);
}

pub fn createChildControlWide(parent: api.HWND, kind: [:0]const u16, caption: [:0]const u16, styles: api.DWORD, id: usize) api.HWND {
    return createChildControlWideOpt(parent, kind, caption, styles, id, true);
}

pub fn createChildControlWideHidden(parent: api.HWND, kind: [:0]const u16, caption: [:0]const u16, styles: api.DWORD, id: usize) api.HWND {
    return createChildControlWideOpt(parent, kind, caption, styles, id, false);
}

fn createChildControlWideOpt(parent: api.HWND, kind: [:0]const u16, caption: [:0]const u16, styles: api.DWORD, id: usize, visible: bool) api.HWND {
    const common: api.DWORD = @as(api.DWORD, api.WS_CHILD | api.WS_CLIPSIBLINGS) | (if (visible) @as(api.DWORD, api.WS_VISIBLE) else 0);
    return api.CreateWindowExW(
        0,
        kind,
        caption,
        common | styles,
        0,
        0,
        1,
        1,
        parent,
        if (id == 0) null else @ptrFromInt(id),
        api.GetModuleHandleW(null),
        null,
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
    const command: usize = @intCast(api.TrackPopupMenu(menu, @as(api.UINT, api.TPM_RETURNCMD | api.TPM_NONOTIFY) | extra_flags, at.x, at.y, 0, owner, null));
    if (owner != null) _ = api.PostMessageW(owner, api.WM_NULL, 0, 0);
    return command;
}

pub fn messageBoxW(owner: api.HWND, message: [:0]const u16, title: [:0]const u16, flags: api.UINT) c_int {
    return api.MessageBoxW(owner, message.ptr, title.ptr, flags);
}

pub fn selectFileDialog(params: *OPENFILENAMEW, save: bool) bool {
    return (if (save) api.GetSaveFileNameW(params) else api.GetOpenFileNameW(params)) != 0;
}

pub fn addComboChoice(box: api.HWND, value: []const u8) !void {
    try addListString(box, api.CB_ADDSTRING, value);
}

pub fn setComboChoice(box: api.HWND, index: usize) void {
    _ = api.SendMessageW(box, api.CB_SETCURSEL, index, 0);
}

pub fn getComboChoice(box: api.HWND) ?usize {
    const item = api.SendMessageW(box, api.CB_GETCURSEL, 0, 0);
    return if (item < 0) null else @intCast(item);
}

pub fn fillComboChoices(box: api.HWND, items: anytype, first: ?[]const u8) !void {
    _ = api.SendMessageW(box, api.WM_SETREDRAW, 0, 0);
    defer {
        _ = api.SendMessageW(box, api.WM_SETREDRAW, 1, 0);
        _ = api.InvalidateRect(box, null, 1);
    }
    _ = api.SendMessageW(box, api.CB_RESETCONTENT, 0, 0);
    if (first) |label| try addComboChoice(box, label);
    for (items) |entry| try addComboChoice(box, entry.name);
}

pub const setText = ui.setText;
pub const setTextChecked = ui.setTextChecked;

pub fn text(hwnd: api.HWND, allocator: std.mem.Allocator) ![]const u8 {
    const size: usize = @intCast(api.GetWindowTextLengthW(hwnd));
    var stack = std.heap.stackFallback(1024, allocator);
    const scratch = stack.get();
    const buffer = try scratch.alloc(u16, size + 1);
    defer scratch.free(buffer);
    const actual = api.GetWindowTextW(hwnd, buffer.ptr, @intCast(buffer.len));
    return std.unicode.utf16LeToUtf8Alloc(allocator, buffer[0..@intCast(actual)]);
}

pub fn currentExecutable(allocator: std.mem.Allocator) ![:0]u16 {
    var small: [1024]u16 = undefined;
    const count = api.GetModuleFileNameW(null, &small, small.len);
    if (count == 0) return error.ExecutablePath;
    if (count < small.len) return allocator.dupeZ(u16, small[0..count]);
    const large = try heap.alloc(u16, 32768);
    defer heap.free(large);
    const full = api.GetModuleFileNameW(null, large.ptr, @intCast(large.len));
    if (full == 0 or full >= large.len) return error.ExecutablePath;
    return allocator.dupeZ(u16, large[0..full]);
}

pub const number = ui.number;
pub const low = ui.low;
pub const high = ui.high;

// Re-export pure-Zig UI helpers from `win_ui.zig` with 100% API compatibility.
const ui = @import("win_ui.zig");
pub const ColorRoles = ui.ColorRoles;
pub const handleCtlColorRoles = ui.handleCtlColorRoles;
pub const handleSysColorChange = ui.handleSysColorChange;
pub const setSuppressFontRedraw = ui.setSuppressFontRedraw;
pub const handleDpiChanged = ui.handleDpiChanged;
pub const syncWindowDpiSize = ui.syncWindowDpiSize;
pub const Dpi = ui.Dpi;
pub const GuiFont = ui.GuiFont;
pub const ModalOwner = ui.ModalOwner;
pub const modal_dialog_property = ui.modal_dialog_property;
pub const CachedText = ui.CachedText;
pub const MonitorContext = ui.MonitorContext;
pub const monitorInfo = ui.monitorInfo;
pub const workArea = ui.workArea;
pub const workAreaForDpiChanged = ui.workAreaForDpiChanged;
pub const fitWindow = ui.fitWindow;

test "desktop DPI converts 96-unit layout and ten-point fonts at Windows scale factors" {
    const cases = [_]struct { dpi: u32, extent: i32, step: i32, font_height: i32 }{
        .{ .dpi = 96, .extent = 360, .step = 24, .font_height = -13 },
        .{ .dpi = 120, .extent = 450, .step = 30, .font_height = -17 },
        .{ .dpi = 144, .extent = 540, .step = 36, .font_height = -20 },
        .{ .dpi = 192, .extent = 720, .step = 48, .font_height = -27 },
    };
    for (cases) |record| {
        const dpi: Dpi = .{ .value = record.dpi };
        try std.testing.expectEqual(record.extent, dpi.pixels(360));
        try std.testing.expectEqual(@as(i32, 360), dpi.fittingUnits(record.extent));
        const edge = dpi.pixels(535);
        try std.testing.expectEqual(@as(i32, 535), dpi.fittingUnits(edge));
        try std.testing.expectEqual(@as(i32, 534), dpi.fittingUnits(edge - 1));
        try std.testing.expectEqual(record.step, dpi.pixels(24));
        try std.testing.expectEqual(record.font_height, dpi.fontHeight());
    }
    try std.testing.expectEqual(@as(u32, 144), Dpi.fromDpiChanged((@as(usize, 144) << 16) | 144).value);
    try std.testing.expectEqual(@as(c_int, -1), quitExitCode(std.math.maxInt(api.WPARAM)));
    try std.testing.expectEqual(@as(c_int, 0), quitExitCode(0));
    var fonts = try GuiFont.init(.{ .value = 96 });
    defer fonts.deinit();
    try std.testing.expect(fonts.handle != null);
    try std.testing.expect(fonts.heading != null);
    try std.testing.expect(fonts.caption != null);
    try std.testing.expect(fonts.line_height > 0);
    const old_height = fonts.line_height;
    var previous_fonts = try fonts.replace(.{ .value = 192 });
    previous_fonts.deinit();
    try std.testing.expect(fonts.line_height >= old_height);

    const dc = api.CreateCompatibleDC(null) orelse return error.CreateTestDc;
    defer _ = api.DeleteDC(dc);
    const muted_hwnd: api.HWND = @ptrFromInt(0x1000);
    const alert_hwnd: api.HWND = @ptrFromInt(0x1800);
    const field_hwnd: api.HWND = @ptrFromInt(0x1C00);
    const primary_hwnd: api.HWND = @ptrFromInt(0x2000);
    const roles: ColorRoles = .{ .muted = &.{muted_hwnd}, .alert = &.{alert_hwnd}, .field = &.{field_hwnd} };
    try std.testing.expect(handleCtlColorRoles(api.WM_CTLCOLORSTATIC, @intFromPtr(dc), @bitCast(@intFromPtr(muted_hwnd)), roles) != null);
    try std.testing.expectEqual(api.GetSysColor(api.COLOR_GRAYTEXT), api.GetTextColor(dc));
    try std.testing.expect(handleCtlColorRoles(api.WM_CTLCOLORSTATIC, @intFromPtr(dc), @bitCast(@intFromPtr(alert_hwnd)), roles) != null);
    try std.testing.expectEqual(ui.alertTextColor(), api.GetTextColor(dc));
    try std.testing.expect(handleCtlColorRoles(api.WM_CTLCOLORSTATIC, @intFromPtr(dc), @bitCast(@intFromPtr(field_hwnd)), roles) != null);
    try std.testing.expectEqual(api.GetSysColor(api.COLOR_WINDOW), api.GetBkColor(dc));
    try std.testing.expect(handleCtlColorRoles(api.WM_CTLCOLORSTATIC, @intFromPtr(dc), @bitCast(@intFromPtr(primary_hwnd)), roles) != null);
    try std.testing.expectEqual(api.GetSysColor(api.COLOR_WINDOWTEXT), api.GetTextColor(dc));
    try std.testing.expectEqual(@as(?api.LRESULT, null), handleCtlColorRoles(api.WM_PAINT, @intFromPtr(dc), 0, roles));

    // V26-10C: appendText safely decodes valid UTF-8 and replaces malformed bytes with U+FFFD without UB.
    var wide_buf: [16]u16 = undefined;
    copyText(&wide_buf, "A\xff\xfe😀B");
    try std.testing.expectEqual(@as(u16, 'A'), wide_buf[0]);
    try std.testing.expectEqual(@as(u16, 0xFFFD), wide_buf[1]);
    try std.testing.expectEqual(@as(u16, 0xFFFD), wide_buf[2]);
    try std.testing.expectEqual(@as(u16, 0xD83D), wide_buf[3]);
    try std.testing.expectEqual(@as(u16, 0xDE00), wide_buf[4]);
    try std.testing.expectEqual(@as(u16, 'B'), wide_buf[5]);
    try std.testing.expectEqual(@as(u16, 0), wide_buf[6]);

    // V28-12C: fmtTruncate never panics on short buffer and preserves valid UTF-8 boundaries.
    var small_utf8: [7]u8 = undefined;
    const truncated = fmtTruncate(&small_utf8, "A{s}", .{"日本語テスト"});
    try std.testing.expect(std.unicode.utf8ValidateSlice(truncated));
    try std.testing.expectEqualStrings("A日本", truncated);
    var tiny_utf8: [3]u8 = undefined;
    const emoji_trunc = fmtTruncate(&tiny_utf8, "{s}", .{"😀X"});
    try std.testing.expect(std.unicode.utf8ValidateSlice(emoji_trunc));
    try std.testing.expectEqualStrings("", emoji_trunc);
}

test "virtual row buffers terminate before splitting emoji surrogate pairs" {
    var small: [3]u16 = undefined;
    copyText(&small, "A👏B");
    try std.testing.expectEqual(@as(u16, 'A'), small[0]);
    try std.testing.expectEqual(@as(u16, 0), small[1]);
    var bigger: [5]u16 = undefined;
    copyText(&bigger, "A👏B");
    try std.testing.expectEqualSlices(u16, &.{ 'A', 0xd83d, 0xdc4f, 'B', 0 }, &bigger);
}

test {
    _ = api;
}
