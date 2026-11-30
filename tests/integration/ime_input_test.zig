const std = @import("std");
const windows = @import("desktop_win");
const win_core = @import("win_abi_core");
const keyboard = @import("worker_keyboard");
const process = @import("tool_support").process;
const reports = @import("tool_support").reports;
const harness = @import("harness.zig");
const ime_profile = @import("ime_profile.zig");
const win = windows.api;

/// Pure-Zig TSF/IMM COM ABI (zero `@cImport`; Win64 layouts verified at comptime against MinGW msctf.h/imm.h).
const tsf = struct {
    pub const BOOL = win_core.BOOL;
    pub const DWORD = win_core.DWORD;
    pub const HRESULT = win_core.HRESULT;
    pub const GUID = win_core.GUID;
    pub const LANGID = u16;
    pub const HKL = ?*anyopaque;
    pub const HIMC = ?*anyopaque;
    pub const TfClientId = u32;

    pub const S_OK = win_core.S_OK;
    pub const COINIT_APARTMENTTHREADED = win_core.COINIT_APARTMENTTHREADED;
    pub const TF_PROFILETYPE_INPUTPROCESSOR: DWORD = 0x1;
    pub const TF_PROFILETYPE_KEYBOARDLAYOUT: DWORD = 0x2;
    pub const IMN_SETOPENSTATUS: usize = 0x8;

    pub const TF_INPUTPROCESSORPROFILE = extern struct {
        dwProfileType: DWORD = 0,
        langid: LANGID = 0,
        clsid: GUID = .{ .Data1 = 0, .Data2 = 0, .Data3 = 0, .Data4 = @splat(0) },
        guidProfile: GUID = .{ .Data1 = 0, .Data2 = 0, .Data3 = 0, .Data4 = @splat(0) },
        catid: GUID = .{ .Data1 = 0, .Data2 = 0, .Data3 = 0, .Data4 = @splat(0) },
        hklSubstitute: HKL = null,
        dwCaps: DWORD = 0,
        hkl: HKL = null,
        dwFlags: DWORD = 0,
    };

    pub const ITfInputProcessorProfilesVtbl = extern struct {
        QueryInterface: ?*const fn (*ITfInputProcessorProfiles, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT = null,
        AddRef: ?*const anyopaque = null,
        Release: ?*const fn (*ITfInputProcessorProfiles) callconv(.winapi) u32 = null,
        _pad3: [15]?*const anyopaque = @splat(null),
        IsEnabledLanguageProfile: ?*const fn (*ITfInputProcessorProfiles, *const GUID, LANGID, *const GUID, *BOOL) callconv(.winapi) HRESULT = null,
        _pad19: [2]?*const anyopaque = @splat(null),
    };

    pub const ITfInputProcessorProfiles = extern struct {
        lpVtbl: *const ITfInputProcessorProfilesVtbl,
    };

    pub const ITfInputProcessorProfileMgrVtbl = extern struct {
        QueryInterface: ?*const anyopaque = null,
        AddRef: ?*const anyopaque = null,
        Release: ?*const fn (*ITfInputProcessorProfileMgr) callconv(.winapi) u32 = null,
        ActivateProfile: ?*const fn (*ITfInputProcessorProfileMgr, DWORD, LANGID, *const GUID, *const GUID, HKL, DWORD) callconv(.winapi) HRESULT = null,
        _pad4: [6]?*const anyopaque = @splat(null),
        GetActiveProfile: ?*const fn (*ITfInputProcessorProfileMgr, *const GUID, *TF_INPUTPROCESSORPROFILE) callconv(.winapi) HRESULT = null,
    };

    pub const ITfInputProcessorProfileMgr = extern struct {
        lpVtbl: *const ITfInputProcessorProfileMgrVtbl,
    };

    pub const ITfThreadMgrVtbl = extern struct {
        QueryInterface: ?*const anyopaque = null,
        AddRef: ?*const anyopaque = null,
        Release: ?*const fn (*ITfThreadMgr) callconv(.winapi) u32 = null,
        Activate: ?*const fn (*ITfThreadMgr, *TfClientId) callconv(.winapi) HRESULT = null,
        Deactivate: ?*const fn (*ITfThreadMgr) callconv(.winapi) HRESULT = null,
        _pad5: [9]?*const anyopaque = @splat(null),
    };

    pub const ITfThreadMgr = extern struct {
        lpVtbl: *const ITfThreadMgrVtbl,
    };

    comptime {
        std.debug.assert(@sizeOf(TF_INPUTPROCESSORPROFILE) == 88);
        std.debug.assert(@offsetOf(TF_INPUTPROCESSORPROFILE, "dwProfileType") == 0);
        std.debug.assert(@offsetOf(TF_INPUTPROCESSORPROFILE, "langid") == 4);
        std.debug.assert(@offsetOf(TF_INPUTPROCESSORPROFILE, "clsid") == 8);
        std.debug.assert(@offsetOf(TF_INPUTPROCESSORPROFILE, "guidProfile") == 24);
        std.debug.assert(@offsetOf(TF_INPUTPROCESSORPROFILE, "catid") == 40);
        std.debug.assert(@offsetOf(TF_INPUTPROCESSORPROFILE, "hklSubstitute") == 56);
        std.debug.assert(@offsetOf(TF_INPUTPROCESSORPROFILE, "dwCaps") == 64);
        std.debug.assert(@offsetOf(TF_INPUTPROCESSORPROFILE, "hkl") == 72);
        std.debug.assert(@offsetOf(TF_INPUTPROCESSORPROFILE, "dwFlags") == 80);

        std.debug.assert(@sizeOf(ITfInputProcessorProfilesVtbl) == 168);
        std.debug.assert(@offsetOf(ITfInputProcessorProfilesVtbl, "QueryInterface") == 0);
        std.debug.assert(@offsetOf(ITfInputProcessorProfilesVtbl, "Release") == 16);
        std.debug.assert(@offsetOf(ITfInputProcessorProfilesVtbl, "IsEnabledLanguageProfile") == 144);

        std.debug.assert(@sizeOf(ITfInputProcessorProfileMgrVtbl) == 88);
        std.debug.assert(@offsetOf(ITfInputProcessorProfileMgrVtbl, "Release") == 16);
        std.debug.assert(@offsetOf(ITfInputProcessorProfileMgrVtbl, "ActivateProfile") == 24);
        std.debug.assert(@offsetOf(ITfInputProcessorProfileMgrVtbl, "GetActiveProfile") == 80);

        std.debug.assert(@sizeOf(ITfThreadMgrVtbl) == 112);
        std.debug.assert(@offsetOf(ITfThreadMgrVtbl, "Release") == 16);
        std.debug.assert(@offsetOf(ITfThreadMgrVtbl, "Activate") == 24);
        std.debug.assert(@offsetOf(ITfThreadMgrVtbl, "Deactivate") == 32);
    }

    pub const CoInitializeEx = win_core.CoInitializeEx;
    pub const CoUninitialize = win_core.CoUninitialize;
    pub extern "msctf" fn TF_CreateInputProcessorProfiles(*?*ITfInputProcessorProfiles) callconv(.winapi) HRESULT;
    pub extern "msctf" fn TF_CreateThreadMgr(*?*ITfThreadMgr) callconv(.winapi) HRESULT;
    pub extern "imm32" fn ImmGetContext(win.HWND) callconv(.winapi) HIMC;
    pub extern "imm32" fn ImmReleaseContext(win.HWND, HIMC) callconv(.winapi) BOOL;
    pub extern "imm32" fn ImmSetOpenStatus(HIMC, BOOL) callconv(.winapi) BOOL;
    pub extern "imm32" fn ImmGetOpenStatus(HIMC) callconv(.winapi) BOOL;
};

const alloc = windows.heap;
const class = windows.wide("ChatPalette.ImeFixture");
const literal = "日本語あ👏𠮷";
const expected = windows.wide(literal);
const ja = ime_profile.ja;
// Windows SDK msctf.h values not exported by the MinGW header.
const profile_for_process = ime_profile.profile_for_process;
const profile_manager_iid = toTsfGuid(ime_profile.profile_manager_iid);
const keyboard_category = toTsfGuid(ime_profile.keyboard_category);
// Microsoft IME for Japanese, listed in the Windows default input profiles.
const microsoft_ime = toTsfGuid(ime_profile.microsoft_ime);
const japanese_profile = toTsfGuid(ime_profile.japanese_profile);

fn toTsfGuid(value: ime_profile.Guid) tsf.GUID {
    return .{ .Data1 = value.Data1, .Data2 = value.Data2, .Data3 = value.Data3, .Data4 = value.Data4 };
}

fn fromTsfGuid(value: tsf.GUID) ime_profile.Guid {
    return .{ .Data1 = value.Data1, .Data2 = value.Data2, .Data3 = value.Data3, .Data4 = value.Data4 };
}

fn call(comptime method: []const u8, object: anytype, args: anytype) tsf.HRESULT {
    return @call(.auto, @field(object.lpVtbl.*, method).?, .{object} ++ args);
}

fn release(object: anytype) void {
    _ = object.lpVtbl.*.Release.?(object);
}

fn knownIme(value: tsf.TF_INPUTPROCESSORPROFILE) bool {
    return ime_profile.matchesMicrosoftJapaneseIme(value.dwProfileType, value.langid, fromTsfGuid(value.clsid), fromTsfGuid(value.guidProfile));
}

const Profiles = struct {
    base: *tsf.ITfInputProcessorProfiles,
    manager: *tsf.ITfInputProcessorProfileMgr,

    fn open() !Profiles {
        if (tsf.CoInitializeEx(null, tsf.COINIT_APARTMENTTHREADED) < 0) return error.ImeComUnavailable;
        errdefer tsf.CoUninitialize();
        var raw_base: ?*tsf.ITfInputProcessorProfiles = null;
        if (tsf.TF_CreateInputProcessorProfiles(&raw_base) != tsf.S_OK or raw_base == null) return error.ImeProfilesUnavailable;
        const base: *tsf.ITfInputProcessorProfiles = raw_base.?;
        errdefer release(base);
        var manager: ?*anyopaque = null;
        if (call("QueryInterface", base, .{ &profile_manager_iid, &manager }) != tsf.S_OK or manager == null)
            return error.ImeProfileManagerUnavailable;
        return .{ .base = base, .manager = @ptrCast(@alignCast(manager.?)) };
    }

    fn close(self: Profiles) void {
        release(self.manager);
        release(self.base);
        tsf.CoUninitialize();
    }

    fn active(self: Profiles) !tsf.TF_INPUTPROCESSORPROFILE {
        var value = std.mem.zeroes(tsf.TF_INPUTPROCESSORPROFILE);
        if (call("GetActiveProfile", self.manager, .{ &keyboard_category, &value }) != tsf.S_OK)
            return error.ActiveImeProfileUnavailable;
        return value;
    }

    fn stockEnabled(self: Profiles) !bool {
        var enabled: tsf.BOOL = 0;
        if (call("IsEnabledLanguageProfile", self.base, .{ &microsoft_ime, @as(tsf.LANGID, ja), &japanese_profile, &enabled }) != tsf.S_OK)
            return error.MicrosoftImeProfileUnavailable;
        return enabled != 0;
    }

    fn selectStock(self: Profiles) tsf.HRESULT {
        return call("ActivateProfile", self.manager, .{
            @as(tsf.DWORD, tsf.TF_PROFILETYPE_INPUTPROCESSOR), @as(tsf.LANGID, ja), &microsoft_ime, &japanese_profile, @as(tsf.HKL, null), @as(tsf.DWORD, profile_for_process),
        });
    }

    fn selectPrevious(self: Profiles, value: tsf.TF_INPUTPROCESSORPROFILE) tsf.HRESULT {
        return call("ActivateProfile", self.manager, .{
            value.dwProfileType,                                                               value.langid,                        &value.clsid, &value.guidProfile,
            if (value.dwProfileType == tsf.TF_PROFILETYPE_KEYBOARDLAYOUT) value.hkl else null, @as(tsf.DWORD, profile_for_process),
        });
    }
};

const State = reports.ImeState;
const Counts = reports.ImeCounts;
const Report = reports.ImeReport;

pub fn main() !void {
    const args = try std.process.argsAlloc(alloc);
    defer std.process.argsFree(alloc, args);
    const probe = args.len == 3 and equal(args[2], "--probe");
    if (args.len != 2 and !probe) {
        std.debug.print("chatpalette-ime-input-test <新規結果フォルダー> [--probe]\n", .{});
        std.process.exit(2);
    }
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const owned = arena.allocator();
    try std.fs.cwd().makeDir(args[1]);
    const path = try std.fs.cwd().realpathAlloc(owned, args[1]);
    var report: Report = .{ .probe = probe, .expected_text = literal };
    verify(owned, &report) catch |failure| {
        report.failure = @errorName(failure);
    };
    report.passed = !probe and report.failure == null and report.restore_failure == null;
    try process.saveResult(owned, path, report);
    if (report.failure != null or report.restore_failure != null) {
        std.debug.print("IME入力試験 {s} {s}\n", .{ report.failure orelse "", report.restore_failure orelse "" });
        std.process.exit(1);
    }
}

const Fixture = struct {
    host: win.HWND,
    edit: win.HWND,
    pid: u32,
    thread: u32,

    fn open(counts: *Counts) !Fixture {
        var wc = std.mem.zeroes(win.WNDCLASSW);
        wc.hInstance = win.GetModuleHandleW(null);
        wc.lpfnWndProc = hostProc;
        wc.lpszClassName = class;
        wc.hbrBackground = win.GetSysColorBrush(win.COLOR_WINDOW);
        if (win.RegisterClassW(&wc) == 0) return error.RegisterImeFixtureWindow;
        const host = win.CreateWindowExW(win.WS_EX_TOOLWINDOW, class, windows.wide("ChatPalette IME 検証"), win.WS_OVERLAPPEDWINDOW, win.CW_USEDEFAULT, win.CW_USEDEFAULT, 500, 192, null, null, wc.hInstance, null) orelse return error.CreateImeFixtureWindow;
        errdefer _ = win.DestroyWindow(host);
        const edit = win.CreateWindowExW(win.WS_EX_CLIENTEDGE, windows.wide("EDIT"), windows.wide(""), win.WS_CHILD | win.WS_VISIBLE | win.ES_MULTILINE, 20, 20, 432, 90, host, null, wc.hInstance, null) orelse return error.CreateImeFixtureEdit;
        if (windows.SetWindowSubclass(edit, editProc, 1, @intFromPtr(counts)) == 0) return error.ObserveImeFixtureEdit;
        return .{ .host = host, .edit = edit, .pid = win.GetCurrentProcessId(), .thread = win.GetCurrentThreadId() };
    }

    fn close(self: Fixture) void {
        if (self.ownsBoth()) _ = win.DestroyWindow(self.host);
    }

    fn ownsBoth(self: Fixture) bool {
        var host_pid: u32 = 0;
        var edit_pid: u32 = 0;
        return win.GetWindowThreadProcessId(self.host, &host_pid) == self.thread and host_pid == self.pid and
            win.GetWindowThreadProcessId(self.edit, &edit_pid) == self.thread and edit_pid == self.pid and
            win.GetAncestor(self.edit, win.GA_ROOT) == self.host;
    }

    fn front(self: Fixture) !void {
        if (!self.ownsBoth()) return error.ImeFixtureWindowNotOwned;
        if (win.GetForegroundWindow() != self.host or win.GetFocus() != self.edit) return error.ImeFixtureFocusChanged;
    }

    fn show(self: Fixture) !void {
        if (!self.ownsBoth()) return error.ImeFixtureWindowNotOwned;
        _ = win.ShowWindow(self.host, win.SW_SHOWNORMAL);
        harness.activateOwnedWindow(self.host, self.pid, harness.step_timeout_ms) catch return error.ImeFixtureFocusChanged;
        if (!self.ownsBoth()) return error.ImeFixtureWindowNotOwned;
        _ = win.SetFocus(self.edit);
        try self.front();
    }

    fn context(self: Fixture) !tsf.HIMC {
        if (!self.ownsBoth()) return error.ImeFixtureWindowNotOwned;
        return tsf.ImmGetContext(@ptrCast(self.edit)) orelse error.ImeContextUnavailable;
    }

    fn setOpen(self: Fixture, enabled: bool) !void {
        const ctx = try self.context();
        defer _ = tsf.ImmReleaseContext(@ptrCast(self.edit), ctx);
        if (tsf.ImmSetOpenStatus(ctx, @intFromBool(enabled)) == 0) return error.ImeOpenStateCouldNotBeSet;
    }

    fn readOpen(self: Fixture) !bool {
        const ctx = try self.context();
        defer _ = tsf.ImmReleaseContext(@ptrCast(self.edit), ctx);
        return tsf.ImmGetOpenStatus(ctx) != 0;
    }

    fn snapshot(self: Fixture, profiles: Profiles) !State {
        try self.front();
        return .{
            .foreground = windows.number(win.GetForegroundWindow()),
            .focus = windows.number(win.GetFocus()),
            .layout = if (win.GetKeyboardLayout(self.thread)) |handle| @intFromPtr(handle) else 0,
            .microsoft_ime = knownIme(try profiles.active()),
            .open = try self.readOpen(),
        };
    }

    fn text(self: Fixture, buffer: []u16) ![]const u16 {
        const length = win.GetWindowTextLengthW(self.edit);
        if (length < 0 or length >= buffer.len) return error.ImeFixtureTextTooLong;
        const copied = win.GetWindowTextW(self.edit, buffer.ptr, @intCast(buffer.len));
        if (copied != length) return error.ImeFixtureTextChanged;
        return buffer[0..@intCast(copied)];
    }
};

fn verify(owned: std.mem.Allocator, report: *Report) !void {
    const profiles = try Profiles.open();
    defer profiles.close();
    report.microsoft_ime_enabled = try profiles.stockEnabled();
    if (!report.microsoft_ime_enabled.?) return error.MicrosoftImeNotEnabled;
    if (report.probe) {
        if (profiles.active()) |active| report.active_before_is_microsoft = knownIme(active) else |_| {}
        return;
    }

    var raw_thread_mgr: ?*tsf.ITfThreadMgr = null;
    if (tsf.TF_CreateThreadMgr(&raw_thread_mgr) != tsf.S_OK or raw_thread_mgr == null) return error.ImeThreadManagerUnavailable;
    const thread_mgr: *tsf.ITfThreadMgr = raw_thread_mgr.?;
    defer release(thread_mgr);
    var client_id: tsf.TfClientId = 0;
    if (call("Activate", thread_mgr, .{&client_id}) != tsf.S_OK) return error.ImeThreadManagerInactive;
    defer _ = call("Deactivate", thread_mgr, .{});

    const fixture = try Fixture.open(&report.counts);
    defer fixture.close();
    report.owner_pid = fixture.pid;
    report.window = windows.number(fixture.host);
    report.edit = windows.number(fixture.edit);
    try fixture.show();
    try dispatchFor(fixture, 125);
    for ([_]c_int{ win.VK_CONTROL, win.VK_MENU, win.VK_SHIFT, win.VK_LWIN, win.VK_RWIN }) |key|
        if (win.GetAsyncKeyState(key) < 0) return error.ImeFixtureModifierHeld;

    const previous = try profiles.active();
    report.active_before_is_microsoft = knownIme(previous);
    if (previous.langid != ja) return error.JapaneseInputLanguageInactive;
    report.original_profile_open = try fixture.readOpen();
    const switch_needed = !knownIme(previous);
    defer restoreProfile(fixture, profiles, previous, switch_needed and report.profile_activation_hresult == tsf.S_OK, report) catch |failure| recordRestoreFailure(report, failure);
    if (switch_needed) {
        try fixture.front();
        report.profile_activation_hresult = profiles.selectStock();
        if (report.profile_activation_hresult != tsf.S_OK) return error.MicrosoftImeActivationFailed;
        try dispatchFor(fixture, 125);
        if (!knownIme(try profiles.active())) return error.MicrosoftImeNotActive;
    }
    report.before_open = try fixture.snapshot(profiles);
    defer restoreOpen(fixture, report.before_open.?.open, report) catch |failure| recordRestoreFailure(report, failure);
    try fixture.front();
    if (report.before_open.?.open) {
        try fixture.setOpen(false);
        try dispatchFor(fixture, 100);
    }
    report.closed_baseline = try fixture.snapshot(profiles);
    if (report.closed_baseline.?.open or !report.closed_baseline.?.microsoft_ime) return error.MicrosoftImeBaselineNotClosed;
    try fixture.setOpen(true);
    try dispatchFor(fixture, 100);
    report.opened = try fixture.snapshot(profiles);
    if (!report.opened.?.open or !report.opened.?.microsoft_ime) return error.MicrosoftImeDidNotOpen;

    try fixture.front();
    try keyboard.insert(alloc, @ptrCast(fixture.host), literal);
    var buffer: [128]u16 = undefined;
    const deadline = win.GetTickCount64() + 4500;
    while (win.GetTickCount64() < deadline) {
        try dispatchFor(fixture, 20);
        if (!(try fixture.readOpen()) and std.mem.eql(u16, try fixture.text(&buffer), expected)) break;
    }
    try dispatchFor(fixture, 160);
    report.after_insert = try fixture.snapshot(profiles);
    const value = try fixture.text(&buffer);
    report.actual_utf16 = try owned.dupe(u16, value);
    report.actual_text = std.unicode.utf16LeToUtf8Alloc(owned, value) catch null;
    if (report.after_insert.?.open or !report.after_insert.?.microsoft_ime) return error.MicrosoftImeDidNotClose;
    if (!std.mem.eql(u16, value, expected)) return error.ImeLiteralTextMismatch;
    if (report.counts.enter_down != 0 or report.counts.enter_up != 0 or report.counts.carriage_or_line_feed != 0)
        return error.UnexpectedEnterInImeFixture;
}

fn recordRestoreFailure(report: *Report, failure: anyerror) void {
    if (report.restore_failure == null) report.restore_failure = @errorName(failure);
}

fn restoreOpen(fixture: Fixture, open: bool, report: *Report) !void {
    if (try fixture.readOpen() != open) {
        try fixture.setOpen(open);
        if (win.GetForegroundWindow() == fixture.host and win.GetFocus() == fixture.edit) try dispatchFor(fixture, 100);
    }
    report.restored_open = (try fixture.readOpen()) == open;
    if (!report.restored_open.?) return error.ImeOpenStateNotRestored;
}

fn restoreProfile(fixture: Fixture, profiles: Profiles, previous: tsf.TF_INPUTPROCESSORPROFILE, switched: bool, report: *Report) !void {
    if (!fixture.ownsBoth()) return error.ImeFixtureWindowNotOwned;
    if (switched) {
        if (profiles.selectPrevious(previous) != tsf.S_OK) return error.ImeProfileNotRestored;
        if (win.GetForegroundWindow() == fixture.host and win.GetFocus() == fixture.edit) try dispatchFor(fixture, 125);
    }
    const current = try profiles.active();
    report.restored_profile = current.dwProfileType == previous.dwProfileType and current.langid == previous.langid and
        std.meta.eql(current.clsid, previous.clsid) and std.meta.eql(current.guidProfile, previous.guidProfile) and current.hkl == previous.hkl;
    if (!report.restored_profile.?) return error.ImeProfileNotRestored;
    report.restored_original_open = (try fixture.readOpen()) == report.original_profile_open.?;
    if (!report.restored_original_open.?) return error.OriginalImeOpenStateChanged;
}

fn dispatchFor(fixture: Fixture, delay: u32) !void {
    const until = win.GetTickCount64() + delay;
    var message: win.MSG = undefined;
    while (true) {
        try fixture.front();
        while (win.PeekMessageW(&message, null, 0, 0, win.PM_REMOVE) != 0) {
            if (message.message == win.WM_QUIT) return error.ImeFixtureClosed;
            _ = win.TranslateMessage(&message);
            _ = win.DispatchMessageW(&message);
        }
        const now = win.GetTickCount64();
        if (now >= until) return;
        _ = win.MsgWaitForMultipleObjectsEx(0, null, @intCast(until - now), win.QS_ALLINPUT, win.MWMO_INPUTAVAILABLE);
    }
}

fn hostProc(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) callconv(.winapi) win.LRESULT {
    if (message == win.WM_CLOSE) {
        win.PostQuitMessage(0);
        return 0;
    }
    return win.DefWindowProcW(hwnd, message, wparam, lparam);
}

fn editProc(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, id: win.UINT_PTR, data: win.DWORD_PTR) callconv(.winapi) win.LRESULT {
    const counts: *Counts = @ptrFromInt(data);
    switch (message) {
        win.WM_KEYDOWN, win.WM_SYSKEYDOWN => if (wparam == win.VK_RETURN) {
            counts.enter_down += 1;
        },
        win.WM_KEYUP, win.WM_SYSKEYUP => if (wparam == win.VK_RETURN) {
            counts.enter_up += 1;
        },
        win.WM_CHAR, win.WM_IME_CHAR => if (wparam == '\r' or wparam == '\n') {
            counts.carriage_or_line_feed += 1;
        },
        win.WM_IME_NOTIFY => if (wparam == tsf.IMN_SETOPENSTATUS) {
            counts.open_status_notifications += 1;
        },
        win.WM_NCDESTROY => _ = windows.RemoveWindowSubclass(hwnd, editProc, id),
        else => {},
    }
    return windows.DefSubclassProc(hwnd, message, wparam, lparam);
}

fn equal(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
