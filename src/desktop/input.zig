const std = @import("std");
const windows = @import("desktop_win");
const core = windows.core;
const win = windows.api;
const shortcuts = @import("shortcuts.zig");
const browser_domain = @import("domain").browser;

const keys = @import("worker").protocol;

fn down(vk: u16) bool {
    return core.GetAsyncKeyState(vk) < 0;
}

fn modifierMask(ctrl_down: bool) u8 {
    var mask: u8 = if (ctrl_down) shortcuts.ctrl else 0;
    if (down(core.VK_MENU)) mask |= shortcuts.alt;
    if (down(core.VK_SHIFT)) mask |= shortcuts.shift;
    if (down(core.VK_LWIN) or down(core.VK_RWIN)) mask |= shortcuts.windows;
    return mask;
}

fn shortcutMaskFromPhysical(physical: u8) u8 {
    var mask: u8 = 0;
    if (physical & (keys.mod_bit_lcontrol | keys.mod_bit_rcontrol) != 0) mask |= shortcuts.ctrl;
    if (physical & (keys.mod_bit_lmenu | keys.mod_bit_rmenu) != 0) mask |= shortcuts.alt;
    if (physical & (keys.mod_bit_lshift | keys.mod_bit_rshift) != 0) mask |= shortcuts.shift;
    if (physical & (keys.mod_bit_lwin | keys.mod_bit_rwin) != 0) mask |= shortcuts.windows;
    return mask;
}

fn foregroundEventCallback(
    _: win.HWINEVENTHOOK,
    event: win.DWORD,
    hwnd: win.HWND,
    id_object: win.LONG,
    _: win.LONG,
    _: win.DWORD,
    _: win.DWORD,
) callconv(.winapi) void {
    if (event == win.EVENT_SYSTEM_FOREGROUND and id_object == 0 and hwnd != null) {
        // Pre-warm the thread-local BrowserLruCache outside WH_KEYBOARD_LL so shortcut dispatch hits cache.
        _ = browser(hwnd);
        // Symmetrically self-heal both missed key-ups and missed key-downs across UAC / elevated transitions.
        if (active_hook) |hook| hook.reconcilePhysicalModifiers();
    }
}

const Context = struct {
    window: usize,
    browser: bool,
    stoppable: bool,
    suspended: bool = false,
};

const HookAcquisition = union(enum) {
    handle: win.HHOOK,
    win32_error: win.DWORD,
};

fn acquireKeyboardHook() HookAcquisition {
    return acquireKeyboardHookFor(0);
}

fn acquireKeyboardHookFor(thread: win.DWORD) HookAcquisition {
    const handle = win.SetWindowsHookExW(win.WH_KEYBOARD_LL, keyboardEvent, win.GetModuleHandleW(null), thread) orelse
        return .{ .win32_error = win.GetLastError() };
    return .{ .handle = handle };
}

pub const PaletteHotkey = struct {
    pub const id: c_int = 1;

    hwnd: win.HWND = null,
    chord: ?shortcuts.Chord = null,
    registered: bool = false,
    suspended: bool = false,

    pub fn modifiersFor(chord: shortcuts.Chord) win.UINT {
        var mods: win.UINT = win.MOD_NOREPEAT;
        if (chord.modifiers & shortcuts.ctrl != 0) mods |= win.MOD_CONTROL;
        if (chord.modifiers & shortcuts.alt != 0) mods |= win.MOD_ALT;
        if (chord.modifiers & shortcuts.shift != 0) mods |= win.MOD_SHIFT;
        return mods;
    }

    pub fn sync(self: *PaletteHotkey, hwnd: win.HWND, chord: ?shortcuts.Chord) bool {
        if (self.suspended) {
            self.hwnd = hwnd;
            self.chord = chord;
            self.unregisterKeepState();
            return false;
        }
        if (self.registered and self.hwnd == hwnd and std.meta.eql(self.chord, chord)) return true;
        self.unregisterKeepState();
        self.hwnd = hwnd;
        self.chord = chord;
        const target = hwnd orelse return false;
        const binding = chord orelse return false;
        if (binding.key == .escape) return false;
        const ok = win.RegisterHotKey(target, id, modifiersFor(binding), shortcuts.virtualKey(binding.key)) != 0;
        self.registered = ok;
        return ok;
    }

    pub fn suspendForEditor(self: *PaletteHotkey) void {
        self.suspended = true;
        self.unregisterKeepState();
    }

    pub fn resumeAfterEditor(self: *PaletteHotkey) bool {
        self.suspended = false;
        return self.sync(self.hwnd, self.chord);
    }

    fn unregisterKeepState(self: *PaletteHotkey) void {
        if (self.registered and self.hwnd != null) {
            _ = win.UnregisterHotKey(self.hwnd, id);
        }
        self.registered = false;
    }

    pub fn deinit(self: *PaletteHotkey) void {
        self.unregisterKeepState();
        self.* = .{};
    }
};

pub const Hook = struct {
    handle: win.HHOOK = null,
    win_event_hook: win.HWINEVENTHOOK = null,
    shared_state: ?*keys.SharedHandle = null,
    physical_modifiers: u8 = 0,
    tracks_physical_modifiers: bool = false,
    install_error_code: ?win.DWORD = null,
    tracker: shortcuts.Tracker = .{},
    palette_hotkey: PaletteHotkey = .{},
    hotkey_window: win.HWND = null,
    user_data: ?*anyopaque = null,
    context: *const fn (?*anyopaque, shortcuts.Action) Context,
    enqueue: *const fn (?*anyopaque, shortcuts.Event) void,
    input_sending: ?*const fn (?*anyopaque) bool = null,

    pub fn install(self: *Hook, bindings: shortcuts.Bindings) !void {
        try self.installWith(bindings, acquireKeyboardHook);
        errdefer self.remove();
        try self.initAuxiliaryTracking();
    }

    pub fn initSharedState(self: *Hook) !void {
        if (self.shared_state == null) {
            self.shared_state = try keys.SharedHandle.create();
        }
    }

    pub fn deinitSharedState(self: *Hook) void {
        if (self.shared_state) |handle| {
            _ = handle.state.bumpCancelEpoch();
            handle.release();
            self.shared_state = null;
        }
    }

    fn isInputSending(self: *const Hook) bool {
        if (self.input_sending) |probe| return probe(self.user_data);
        return false;
    }

    pub fn reconcilePhysicalModifiers(self: *Hook) void {
        if (!self.tracks_physical_modifiers) return;
        self.tracker.reconcileReleased(struct {
            fn isDown(vk: u8) bool {
                return down(vk);
            }
        }.isDown);
        if (self.isInputSending()) return;
        const reconciled = keys.maskFromAsyncKeyState();
        if (reconciled != self.physical_modifiers) {
            self.physical_modifiers = reconciled;
            if (self.shared_state) |handle| handle.state.writeModifiers(reconciled);
        }
    }

    pub fn reconcileReleasedModifiers(self: *Hook) void {
        if (!self.tracks_physical_modifiers or self.physical_modifiers == 0 or self.isInputSending()) return;
        const reconciled = keys.maskFromAsyncKeyStateMasked(self.physical_modifiers);
        if (reconciled != self.physical_modifiers) {
            self.physical_modifiers = reconciled;
            if (self.shared_state) |handle| handle.state.writeModifiers(reconciled);
        }
    }

    pub fn resyncPhysicalModifiers(self: *Hook) void {
        self.tracker.clearCaptured();
        if (!self.tracks_physical_modifiers or self.isInputSending()) return;
        const next = keys.maskFromAsyncKeyState();
        if (next != self.physical_modifiers) {
            self.physical_modifiers = next;
            if (self.shared_state) |handle| handle.state.writeModifiers(next);
        }
    }

    fn initAuxiliaryTracking(self: *Hook) !void {
        self.physical_modifiers = keys.maskFromAsyncKeyState();
        self.tracks_physical_modifiers = true;
        if (self.shared_state == null) {
            self.shared_state = try keys.SharedHandle.create();
        }
        if (self.shared_state) |handle| {
            handle.state.writeModifiers(self.physical_modifiers);
        }
        if (self.win_event_hook == null) {
            self.win_event_hook = win.SetWinEventHook(
                win.EVENT_SYSTEM_FOREGROUND,
                win.EVENT_SYSTEM_FOREGROUND,
                null,
                foregroundEventCallback,
                0,
                0,
                win.WINEVENT_OUTOFCONTEXT,
            );
        }
        if (win.GetForegroundWindow()) |fg| _ = browser(fg);
    }

    pub fn sharedHandle(self: *const Hook) ?*keys.SharedHandle {
        return self.shared_state;
    }

    pub fn sharedState(self: *const Hook) ?*const keys.SharedState {
        return if (self.shared_state) |handle| &handle.state else null;
    }

    pub fn cancelEpoch(self: *const Hook) ?u32 {
        return if (self.shared_state) |handle| handle.state.cancelEpoch() else null;
    }

    pub fn bumpCancelEpoch(self: *Hook) void {
        if (self.shared_state) |handle| {
            _ = handle.state.bumpCancelEpoch();
        }
    }

    pub fn bindHotkeyWindow(self: *Hook, hwnd: win.HWND) void {
        self.hotkey_window = hwnd;
        _ = self.palette_hotkey.sync(hwnd, self.tracker.bindings[@intFromEnum(shortcuts.Action.palette)]);
    }

    pub fn replaceBindings(self: *Hook, bindings: shortcuts.Bindings) void {
        self.tracker.replace(bindings);
        _ = self.palette_hotkey.sync(self.hotkey_window, bindings[@intFromEnum(shortcuts.Action.palette)]);
    }

    pub fn suspendHotkeyForEditor(self: *Hook) void {
        self.palette_hotkey.suspendForEditor();
    }

    pub fn resumeHotkeyAfterEditor(self: *Hook) void {
        _ = self.palette_hotkey.resumeAfterEditor();
    }

    fn installWith(self: *Hook, bindings: shortcuts.Bindings, comptime acquire: fn () HookAcquisition) !void {
        if (active_hook == self) return;
        if (active_hook != null) return error.KeyboardHookAlreadyInstalled;
        self.handle = switch (acquire()) {
            .handle => |hook| hook,
            .win32_error => |code| {
                self.install_error_code = code;
                return error.InstallKeyboardHook;
            },
        };
        self.install_error_code = null;
        self.tracker = shortcuts.Tracker.init(bindings);
        active_hook = self;
    }

    pub fn remove(self: *Hook) void {
        self.palette_hotkey.deinit();
        self.hotkey_window = null;
        if (self.win_event_hook != null) {
            _ = win.UnhookWinEvent(self.win_event_hook);
            self.win_event_hook = null;
        }
        self.deinitSharedState();
        self.physical_modifiers = 0;
        self.tracks_physical_modifiers = false;
        if (self.handle != null) _ = win.UnhookWindowsHookEx(self.handle);
        if (active_hook == self) active_hook = null;
        self.handle = null;
    }
};

pub const ShortcutContext = Context;
var active_hook: ?*Hook = null;

fn keyboardEvent(code: c_int, message: win.WPARAM, data: win.LPARAM) callconv(.winapi) win.LRESULT {
    if (code == win.HC_ACTION) {
        if (active_hook) |hook| {
            const event: *const win.KBDLLHOOKSTRUCT = @ptrFromInt(@as(usize, @bitCast(data)));
            if (event.dwExtraInfo != keys.input_marker and event.vkCode < 256) {
                const vk: u8 = @intCast(event.vkCode);
                const released = message == win.WM_KEYUP or message == win.WM_SYSKEYUP;
                const mod_bit = keys.modifierBitForVk(vk);
                if (mod_bit != 0) {
                    const prev = hook.physical_modifiers;
                    const next = if (released) prev & ~mod_bit else prev | mod_bit;
                    if (next != prev) {
                        hook.physical_modifiers = next;
                        if (hook.shared_state) |handle| handle.state.writeModifiers(next);
                    }
                    return win.CallNextHookEx(null, code, message, data);
                }
                if (!released) {
                    if (hook.tracker.isCaptured(vk)) return 1;
                    if (!hook.tracker.isBoundVk(vk)) return win.CallNextHookEx(null, code, message, data);
                    // Domain invariant: every bound shortcut except Esc requires Ctrl.
                    // `reconcileReleasedModifiers` only clears stuck bits, so skip its `GetAsyncKeyState`
                    // syscalls when physical Ctrl is already 0 during normal typing or on bare Esc.
                    if (vk != win.VK_ESCAPE and hook.tracks_physical_modifiers and
                        (hook.physical_modifiers & (keys.mod_bit_lcontrol | keys.mod_bit_rcontrol)) == 0)
                    {
                        return win.CallNextHookEx(null, code, message, data);
                    }
                    const mask = if (vk == win.VK_ESCAPE and hook.tracks_physical_modifiers and hook.physical_modifiers == 0)
                        @as(u8, 0)
                    else blk_mask: {
                        // Self-heal any missed modifier key-ups (UAC / Win+L) before matching while no SendInput runs.
                        hook.reconcileReleasedModifiers();
                        break :blk_mask if (hook.tracks_physical_modifiers)
                            shortcutMaskFromPhysical(hook.physical_modifiers)
                        else
                            modifierMask(down(core.VK_CONTROL));
                    };
                    const ctrl_down = (mask & shortcuts.ctrl) != 0;
                    if (vk != win.VK_ESCAPE and !ctrl_down) return win.CallNextHookEx(null, code, message, data);
                    const matched_action: shortcuts.Action = for (hook.tracker.bindings, 0..) |binding, i| {
                        if (binding) |chord| if (shortcuts.matches(chord, vk, mask)) break @enumFromInt(i);
                    } else return win.CallNextHookEx(null, code, message, data);
                    // When the OS-authorized RegisterHotKey is active for `.palette`, let Windows
                    // deliver `WM_HOTKEY` directly so our UI thread receives foreground permission.
                    if (matched_action == .palette and hook.palette_hotkey.registered) {
                        return win.CallNextHookEx(null, code, message, data);
                    }
                    const context = hook.context(hook.user_data, matched_action);
                    if (!context.suspended) {
                        const result = hook.tracker.keyMatched(vk, false, matched_action, context.window, context.browser, context.stoppable);
                        if (result.event) |shortcut| {
                            hook.enqueue(hook.user_data, shortcut);
                        }
                        if (result.consume) return 1;
                    }
                } else if (hook.tracker.isCaptured(vk)) {
                    const result = hook.tracker.keyMatched(vk, true, null, 0, false, false);
                    if (result.event) |shortcut| hook.enqueue(hook.user_data, shortcut);
                    if (result.consume) return 1;
                }
            }
        }
    }
    return win.CallNextHookEx(null, code, message, data);
}

const BrowserCacheEntry = struct {
    hwnd: win.HWND = null,
    pid: win.DWORD = 0,
    result: ?[]const u8 = null,
};

pub const browser_cache_slots: usize = 16;

const BrowserLruCache = struct {
    const capacity = browser_cache_slots;

    entries: [capacity]BrowserCacheEntry = undefined,
    count: usize = 0,

    fn lookup(self: *BrowserLruCache, hwnd: win.HWND, pid: win.DWORD) ?(?[]const u8) {
        for (self.entries[0..self.count], 0..) |entry, i| {
            if (entry.hwnd == hwnd and entry.pid == pid) {
                if (i + 1 < self.count) {
                    const hit = entry;
                    std.mem.copyForwards(BrowserCacheEntry, self.entries[i .. self.count - 1], self.entries[i + 1 .. self.count]);
                    self.entries[self.count - 1] = hit;
                }
                return self.entries[self.count - 1].result;
            }
        }
        return null;
    }

    fn put(self: *BrowserLruCache, hwnd: win.HWND, pid: win.DWORD, result: ?[]const u8) void {
        // Evict any stale entry for the same HWND (e.g., PID reuse after window destruction).
        var i: usize = 0;
        while (i < self.count) {
            if (self.entries[i].hwnd == hwnd) {
                self.count -= 1;
                std.mem.copyForwards(BrowserCacheEntry, self.entries[i..self.count], self.entries[i + 1 .. self.count + 1]);
                continue;
            }
            i += 1;
        }
        if (self.count == capacity) {
            std.mem.copyForwards(BrowserCacheEntry, self.entries[0 .. capacity - 1], self.entries[1..capacity]);
            self.count -= 1;
        }
        self.entries[self.count] = .{ .hwnd = hwnd, .pid = pid, .result = result };
        self.count += 1;
    }
};

threadlocal var browser_cache: BrowserLruCache = .{};

fn resolveBrowserForPid(pid: win.DWORD) ?[]const u8 {
    if (pid == core.GetCurrentProcessId()) return null;
    var stack_path: [1024]u16 = undefined;
    var heap_path: ?[]u16 = null;
    defer if (heap_path) |owned| windows.heap.free(owned);
    const path = (core.queryProcessImageNameW(windows.heap, pid, &stack_path, &heap_path) catch return null) orelse return null;
    return browser_domain.supportedFromExecutablePathUtf16(path);
}

pub fn browser(window: win.HWND) ?[]const u8 {
    if (window == null) return null;
    var pid: win.DWORD = 0;
    _ = win.GetWindowThreadProcessId(window, &pid);
    if (pid == 0) return null;
    if (browser_cache.lookup(window, pid)) |cached| return cached;
    const resolved = resolveBrowserForPid(pid);
    browser_cache.put(window, pid, resolved);
    return resolved;
}

test "browser LRU cache promotes hits, evicts oldest on overflow, and invalidates PID changes" {
    const t = std.testing;
    var cache: BrowserLruCache = .{};
    for (1..browser_cache_slots + 1) |i| {
        const hwnd: win.HWND = @ptrFromInt(i * 16);
        cache.put(hwnd, @intCast(100 + i), if (i % 2 == 0) "brave" else null);
    }
    try t.expectEqual(browser_cache_slots, cache.count);
    // Touch slot 1 (oldest) so slot 2 becomes LRU.
    const h1: win.HWND = @ptrFromInt(16);
    const h2: win.HWND = @ptrFromInt(32);
    try t.expectEqual(@as(?[]const u8, null), cache.lookup(h1, 101).?);
    // Inserting one more window evicts h2 (LRU) while keeping promoted h1.
    const h_extra: win.HWND = @ptrFromInt((browser_cache_slots + 1) * 16);
    cache.put(h_extra, @intCast(100 + browser_cache_slots + 1), "chrome");
    try t.expect(cache.lookup(h2, 102) == null);
    try t.expect(cache.lookup(h1, 101) != null);
    try t.expectEqualStrings("chrome", cache.lookup(h_extra, @intCast(100 + browser_cache_slots + 1)).?.?);
    // PID mismatch misses and replacement overwrites old entry for same HWND.
    try t.expect(cache.lookup(h_extra, 999) == null);
    cache.put(h_extra, 999, "firefox");
    try t.expectEqualStrings("firefox", cache.lookup(h_extra, 999).?.?);
    try t.expectEqual(browser_cache_slots, cache.count);
}

test "V35 19A/19B: PaletteHotkey modifier mapping, suspend/resume, and physical modifier bitmask conversion" {
    const t = std.testing;
    const ctrl_alt_p = (try shortcuts.parse("^!p")).?;
    try t.expectEqual(
        @as(win.UINT, win.MOD_NOREPEAT | win.MOD_CONTROL | win.MOD_ALT),
        PaletteHotkey.modifiersFor(ctrl_alt_p),
    );
    const ctrl_shift_f1 = (try shortcuts.parse("^+f1")).?;
    try t.expectEqual(
        @as(win.UINT, win.MOD_NOREPEAT | win.MOD_CONTROL | win.MOD_SHIFT),
        PaletteHotkey.modifiersFor(ctrl_shift_f1),
    );
    var hotkey: PaletteHotkey = .{};
    defer hotkey.deinit();
    try t.expect(!hotkey.sync(null, ctrl_alt_p));
    try t.expect(!hotkey.registered);
    hotkey.suspendForEditor();
    try t.expect(hotkey.suspended and !hotkey.registered);
    try t.expect(!hotkey.resumeAfterEditor());
    try t.expect(!hotkey.suspended and !hotkey.registered);

    try t.expectEqual(@as(u8, 0), shortcutMaskFromPhysical(0));
    try t.expectEqual(
        shortcuts.ctrl | shortcuts.alt,
        shortcutMaskFromPhysical(keys.mod_bit_lcontrol | keys.mod_bit_rmenu),
    );
    try t.expectEqual(
        shortcuts.ctrl | shortcuts.shift | shortcuts.windows,
        shortcutMaskFromPhysical(keys.mod_bit_rcontrol | keys.mod_bit_lshift | keys.mod_bit_rwin),
    );

    // V36 20A: phantom modifier bits (e.g. Win+L / UAC missed key-up) self-heal when no SendInput is active,
    // while active SendInput preserves hook-tracked physical bits.
    const Probe = struct {
        var sending: bool = false;
        fn isSending(_: ?*anyopaque) bool {
            return sending;
        }
        fn ctx(_: ?*anyopaque, _: shortcuts.Action) Context {
            return .{ .window = 0, .browser = false, .stoppable = false };
        }
        fn enq(_: ?*anyopaque, _: shortcuts.Event) void {}
    };
    var hook: Hook = .{
        .context = Probe.ctx,
        .enqueue = Probe.enq,
        .input_sending = Probe.isSending,
        .tracks_physical_modifiers = true,
    };
    hook.physical_modifiers = keys.mod_bit_lwin | keys.mod_bit_lcontrol;
    Probe.sending = true;
    hook.reconcileReleasedModifiers();
    try t.expectEqual(keys.mod_bit_lwin | keys.mod_bit_lcontrol, hook.physical_modifiers);
    Probe.sending = false;
    hook.reconcileReleasedModifiers();
    try t.expectEqual((keys.mod_bit_lwin | keys.mod_bit_lcontrol) & keys.maskFromAsyncKeyState(), hook.physical_modifiers);
}

test "shared keyboard hook publishes bindings only after acquisition and retries once per owner" {
    const Fixture = struct {
        fn context(_: ?*anyopaque, _: shortcuts.Action) Context {
            return .{ .window = 0, .browser = false, .stoppable = false };
        }
        fn enqueue(_: ?*anyopaque, _: shortcuts.Event) void {}
        fn denied() HookAcquisition {
            if (active_hook != null) @panic("the hook was published before acquisition");
            return .{ .win32_error = core.ERROR_ACCESS_DENIED };
        }
        fn rejectedByWindows() HookAcquisition {
            const result = acquireKeyboardHookFor(core.GetCurrentThreadId());
            if (result == .handle) {
                _ = win.UnhookWindowsHookEx(result.handle);
                @panic("Windows unexpectedly installed a thread-local low-level keyboard hook");
            }
            return result;
        }
        fn acquired() HookAcquisition {
            if (active_hook != null) @panic("the hook was published before acquisition");
            return .{ .handle = @ptrFromInt(1) };
        }
        fn noSecondAcquire() HookAcquisition {
            @panic("a previously installed hook must remain the only OS registration");
        }
    };
    const testing = std.testing;
    try testing.expect(active_hook == null);
    defer active_hook = null;
    var hook: Hook = .{ .context = Fixture.context, .enqueue = Fixture.enqueue };
    const before = try shortcuts.validate(shortcuts.default_keys);
    hook.tracker.replace(before);
    var updated = shortcuts.default_keys;
    updated[@intFromEnum(shortcuts.Action.palette)] = "^+q";
    updated[@intFromEnum(shortcuts.Action.shared1)] = "";
    const after = try shortcuts.validate(updated);

    try testing.expectError(error.InstallKeyboardHook, hook.installWith(after, Fixture.rejectedByWindows));
    try testing.expect(hook.handle == null and active_hook == null);
    try testing.expect((hook.install_error_code orelse 0) != 0);
    try testing.expectEqualDeep(before, hook.tracker.bindings);

    try testing.expectError(error.InstallKeyboardHook, hook.installWith(after, Fixture.denied));
    try testing.expectEqual(@as(?win.DWORD, core.ERROR_ACCESS_DENIED), hook.install_error_code);
    try testing.expect(hook.handle == null and active_hook == null);
    try testing.expectEqualDeep(before, hook.tracker.bindings);

    try hook.installWith(after, Fixture.acquired);
    try testing.expect(hook.handle != null and active_hook == &hook and hook.install_error_code == null);
    try testing.expectEqualDeep(after, hook.tracker.bindings);
    const owned = hook.handle;
    try hook.installWith(before, Fixture.noSecondAcquire);
    try testing.expectEqual(owned, hook.handle);
    try testing.expectEqualDeep(after, hook.tracker.bindings);
    var another: Hook = .{ .context = Fixture.context, .enqueue = Fixture.enqueue };
    try testing.expectError(error.KeyboardHookAlreadyInstalled, another.installWith(before, Fixture.noSecondAcquire));
    try testing.expect(another.handle == null and active_hook == &hook);
}
