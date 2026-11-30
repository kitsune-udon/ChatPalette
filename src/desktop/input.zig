const std = @import("std");
const spec_constants = @import("spec_constants");
const windows = @import("desktop_win");
const win = windows.api;
const shortcuts = @import("shortcuts.zig");
const supportedBrowser = @import("domain").browser.supported;

const keys = @import("input_channel");

fn down(vk: u16) bool {
    return win.GetAsyncKeyState(vk) < 0;
}

fn modifierMask(ctrl_down: bool) u8 {
    var mask: u8 = if (ctrl_down) shortcuts.ctrl else 0;
    if (down(win.VK_MENU)) mask |= shortcuts.alt;
    if (down(win.VK_SHIFT)) mask |= shortcuts.shift;
    if (down(win.VK_LWIN) or down(win.VK_RWIN)) mask |= shortcuts.windows;
    return mask;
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

pub const Hook = struct {
    handle: win.HHOOK = null,
    install_error_code: ?win.DWORD = null,
    tracker: shortcuts.Tracker = .{},
    user_data: ?*anyopaque = null,
    context: *const fn (?*anyopaque, shortcuts.Action) Context,
    enqueue: *const fn (?*anyopaque, shortcuts.Event) void,

    pub fn install(self: *Hook, bindings: shortcuts.Bindings) !void {
        return self.installWith(bindings, acquireKeyboardHook);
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
                if (!released) {
                    if (hook.tracker.isCaptured(vk)) return 1;
                    if (!hook.tracker.isBoundVk(vk)) return win.CallNextHookEx(null, code, message, data);
                    // Domain invariant: every bound shortcut except Esc requires Ctrl.
                    const ctrl_down = down(win.VK_CONTROL);
                    if (vk != win.VK_ESCAPE and !ctrl_down) return win.CallNextHookEx(null, code, message, data);
                    const mask = modifierMask(ctrl_down);
                    const matched_action: shortcuts.Action = for (hook.tracker.bindings, 0..) |binding, i| {
                        if (binding) |chord| if (shortcuts.matches(chord, vk, mask)) break @enumFromInt(i);
                    } else return win.CallNextHookEx(null, code, message, data);
                    const context = hook.context(hook.user_data, matched_action);
                    if (!context.suspended) {
                        const result = hook.tracker.keyMatched(vk, false, matched_action, context.window, context.browser, context.stoppable);
                        if (result.event) |shortcut| hook.enqueue(hook.user_data, shortcut);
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

pub const browser_cache_slots: usize = spec_constants.browser_cache_slots;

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
    const process = win.OpenProcess(win.PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) orelse return null;
    defer _ = win.CloseHandle(process);
    var stack_path: [1024]u16 = undefined;
    var size: win.DWORD = stack_path.len;
    var path_slice: []const u16 = stack_path[0..];
    var heap_path: ?[]u16 = null;
    defer if (heap_path) |owned| windows.heap.free(owned);
    if (win.QueryFullProcessImageNameW(process, 0, &stack_path, &size) == 0) {
        if (win.GetLastError() != win.ERROR_INSUFFICIENT_BUFFER) return null;
        const owned = windows.heap.alloc(u16, 32768) catch return null;
        heap_path = owned;
        size = @intCast(owned.len);
        if (win.QueryFullProcessImageNameW(process, 0, owned.ptr, &size) == 0) return null;
        path_slice = owned;
    }
    const path = path_slice[0..size];
    const start = if (std.mem.lastIndexOfScalar(u16, path, '\\')) |index| index + 1 else 0;
    var name: [16]u8 = undefined;
    if (size - start > name.len) return null;
    for (path[start..], 0..) |code, i| {
        if (code > 0x7F) return null;
        name[i] = std.ascii.toLower(@intCast(code));
    }
    if (size - start < 4 or !std.mem.endsWith(u8, name[0 .. size - start], ".exe")) return null;
    return supportedBrowser(name[0 .. size - start - 4]);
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
    try @import("test_mode.zig").requireHeadless();
    const t = std.testing;
    var cache: BrowserLruCache = .{};
    for (1..9) |i| {
        const hwnd: win.HWND = @ptrFromInt(i * 16);
        cache.put(hwnd, @intCast(100 + i), if (i % 2 == 0) "brave" else null);
    }
    try t.expectEqual(@as(usize, 8), cache.count);
    // Touch slot 1 (oldest) so slot 2 becomes LRU.
    const h1: win.HWND = @ptrFromInt(16);
    const h2: win.HWND = @ptrFromInt(32);
    try t.expectEqual(@as(?[]const u8, null), cache.lookup(h1, 101).?);
    // Inserting a 9th window evicts h2 (LRU) while keeping promoted h1.
    const h9: win.HWND = @ptrFromInt(144);
    cache.put(h9, 109, "chrome");
    try t.expect(cache.lookup(h2, 102) == null);
    try t.expect(cache.lookup(h1, 101) != null);
    try t.expectEqualStrings("chrome", cache.lookup(h9, 109).?.?);
    // PID mismatch misses and replacement overwrites old entry for same HWND.
    try t.expect(cache.lookup(h9, 999) == null);
    cache.put(h9, 999, "firefox");
    try t.expectEqualStrings("firefox", cache.lookup(h9, 999).?.?);
    try t.expectEqual(@as(usize, 8), cache.count);
}

test "desktop: shared keyboard hook publishes bindings only after acquisition and retries once per owner" {
    try @import("test_mode.zig").requireDesktop();
    const Fixture = struct {
        fn context(_: ?*anyopaque, _: shortcuts.Action) Context {
            return .{ .window = 0, .browser = false, .stoppable = false };
        }
        fn enqueue(_: ?*anyopaque, _: shortcuts.Event) void {}
        fn denied() HookAcquisition {
            if (active_hook != null) @panic("the hook was published before acquisition");
            return .{ .win32_error = win.ERROR_ACCESS_DENIED };
        }
        fn rejectedByWindows() HookAcquisition {
            const result = acquireKeyboardHookFor(win.GetCurrentThreadId());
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
    try testing.expectEqual(@as(?win.DWORD, win.ERROR_ACCESS_DENIED), hook.install_error_code);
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
