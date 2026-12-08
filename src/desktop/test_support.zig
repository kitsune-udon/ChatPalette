//! Shared test-only desktop mock helpers, `TempStore`, `AppTestHarness`, `FakeForeground`, and `TestSink`.
const std = @import("std");
const windows = @import("desktop_win");
const win = windows.api;
const storage = @import("storage");
const host_bridge = @import("host_bridge.zig");
const main = @import("main.zig");
const app_state = @import("app_state.zig");

const App = app_state.App;
const HostCommand = host_bridge.HostCommand;
const HostQuery = host_bridge.HostQuery;
const HostPort = host_bridge.HostPort;

pub fn createDummyWindowEx(ex_style: win.DWORD, style: win.DWORD, x: c_int, y: c_int, w: c_int, h: c_int, parent: win.HWND) !win.HWND {
    return win.CreateWindowExW(
        ex_style,
        windows.wide("STATIC"),
        windows.wide(""),
        style,
        x,
        y,
        w,
        h,
        parent,
        null,
        win.GetModuleHandleW(null),
        null,
    ) orelse error.CreateTestWindow;
}

pub fn createDummyWindow(style: win.DWORD, parent: win.HWND) !win.HWND {
    return createDummyWindowEx(0, style, 0, 0, 16, 16, parent);
}

pub const TestHostWindow = struct {
    class_name: [:0]const u16,
    instance: win.HINSTANCE,
    app: *App,

    pub fn open(app: *App, class_name: [:0]const u16) !TestHostWindow {
        var wc = std.mem.zeroes(win.WNDCLASSW);
        wc.hInstance = win.GetModuleHandleW(null);
        wc.lpfnWndProc = main.messageHandler;
        wc.lpszClassName = class_name;
        if (win.RegisterClassW(&wc) == 0) return error.RegisterTestHostClass;
        errdefer _ = win.UnregisterClassW(class_name, wc.hInstance);
        app.window = win.CreateWindowExW(0, class_name, windows.wide("test"), 0, 0, 0, 0, 0, null, null, wc.hInstance, app) orelse return error.CreateTestHostWindow;
        return .{ .class_name = class_name, .instance = wc.hInstance, .app = app };
    }

    pub fn deinit(self: *TestHostWindow) void {
        self.app.ui.closeAll();
        if (self.app.window != null) {
            _ = win.SetWindowLongPtrW(self.app.window, win.GWLP_USERDATA, 0);
            _ = win.DestroyWindow(self.app.window);
            self.app.window = null;
        }
        _ = win.UnregisterClassW(self.class_name, self.instance);
    }
};

pub fn expectWindowText(hwnd: win.HWND, expected: []const u8) !void {
    const actual = try windows.text(hwnd, std.testing.allocator);
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}

pub fn expectWindowTextContains(hwnd: win.HWND, needle: []const u8) !void {
    const actual = try windows.text(hwnd, std.testing.allocator);
    defer std.testing.allocator.free(actual);
    try std.testing.expect(std.mem.indexOf(u8, actual, needle) != null);
}

pub fn keyDownMsg(hwnd: win.HWND, vk: win.WPARAM) win.MSG {
    var msg = std.mem.zeroes(win.MSG);
    msg.hwnd = hwnd;
    msg.message = win.WM_KEYDOWN;
    msg.wParam = vk;
    return msg;
}

pub fn sendDpiChanged(hwnd: win.HWND, dpi: u16, width: i32, height: i32) void {
    var suggested = win.RECT{ .left = 0, .top = 0, .right = width, .bottom = height };
    const packed_dpi: win.WPARAM = (@as(usize, dpi) << 16) | dpi;
    _ = win.SendMessageW(hwnd, win.WM_DPICHANGED, packed_dpi, @bitCast(@intFromPtr(&suggested)));
}

pub fn resizeClientArea(hwnd: win.HWND, dpi: windows.Dpi, width: i32, height: i32) !void {
    var outer = win.RECT{ .left = 0, .top = 0, .right = dpi.pixels(width), .bottom = dpi.pixels(height) };
    const style: u32 = @bitCast(win.GetWindowLongW(hwnd, win.GWL_STYLE));
    const frame = style & ~@as(u32, win.WS_VSCROLL | win.WS_HSCROLL);
    const extended: u32 = @bitCast(win.GetWindowLongW(hwnd, win.GWL_EXSTYLE));
    try std.testing.expect(win.AdjustWindowRectExForDpi(&outer, frame, 0, extended, dpi.value) != 0);
    const flags = win.SWP_NOACTIVATE | win.SWP_NOZORDER | win.SWP_NOMOVE;
    try std.testing.expect(win.SetWindowPos(hwnd, null, 0, 0, outer.right - outer.left, outer.bottom - outer.top, flags) != 0);
}

pub fn selectListViewRow(list: win.HWND, index: usize, state_mask: win.UINT) bool {
    var row = std.mem.zeroes(win.LVITEMW);
    row.stateMask = state_mask;
    row.state = state_mask;
    return win.SendMessageW(list, win.LVM_SETITEMSTATE, index, @bitCast(@intFromPtr(&row))) != 0;
}

pub fn clickControl(owner: win.HWND, control: win.HWND) void {
    _ = win.SendMessageW(owner, win.WM_COMMAND, @intCast(win.GetDlgCtrlID(control)), @bitCast(@intFromPtr(control)));
}

pub const FakeForeground = struct {
    pub threadlocal var current: win.HWND = null;

    fn read() callconv(.winapi) win.HWND {
        return current;
    }

    pub const Guard = struct {
        previous: win.HWND,
        app: *App,
        prev_reader: @TypeOf(@as(App, undefined).foreground_reader),

        pub fn end(self: Guard) void {
            current = self.previous;
            self.app.foreground_reader = self.prev_reader;
        }
    };

    pub fn bindApp(app: *App, hwnd: win.HWND) Guard {
        const previous = current;
        const prev_reader = app.foreground_reader;
        current = hwnd;
        app.foreground_reader = read;
        return .{ .previous = previous, .app = app, .prev_reader = prev_reader };
    }
};

pub fn testTakeQuitMessage(app: ?*App) ?win.WPARAM {
    // The queue delivers PostQuitMessage after pending posted messages have been serviced.
    var message: win.MSG = undefined;
    while (win.PeekMessageW(&message, null, 0, 0, win.PM_REMOVE) != 0) {
        if (message.message == win.WM_QUIT) return message.wParam;
        if (app) |target_app| {
            main.dispatch(target_app, &message);
        } else {
            _ = win.TranslateMessage(&message);
            _ = win.DispatchMessageW(&message);
        }
    }
    return null;
}

/// Reusable single-pass temporary `storage.Store` fixture for desktop tests.
pub const TempStore = struct {
    alloc: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    root: []u8,
    path: []u8,
    db: storage.Store,

    pub const Opened = struct {
        store: TempStore,
        snapshot: storage.Snapshot,
    };

    pub fn openSeeded(alloc: std.mem.Allocator, filename: []const u8, seed: ?storage.Data) !Opened {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try tmp.dir.realpathAlloc(alloc, ".");
        errdefer alloc.free(root);
        const path = try std.fs.path.join(alloc, &.{ root, filename });
        errdefer alloc.free(path);
        if (seed) |data| {
            try storage.writeSeedFile(alloc, path, data);
        }
        const opened = try storage.Store.openAndLoad(alloc, path);
        return .{
            .store = .{
                .alloc = alloc,
                .tmp = tmp,
                .root = root,
                .path = path,
                .db = opened.store,
            },
            .snapshot = opened.snapshot,
        };
    }

    pub fn open(alloc: std.mem.Allocator, filename: []const u8) !Opened {
        return openSeeded(alloc, filename, null);
    }

    pub fn readSnapshot(self: *const TempStore) !storage.Snapshot {
        return storage.readJsonImport(self.alloc, self.path);
    }

    pub fn reseed(self: *TempStore, data: storage.Data) !storage.Snapshot {
        const prev_version = self.db.next_version;
        try storage.writeSeedFile(self.alloc, self.path, data);
        var opened = try storage.Store.openAndLoad(self.alloc, self.path);
        self.db.close();
        self.db = opened.store;
        self.db.next_version = prev_version + 1;
        opened.snapshot.setUniformVersion(self.db.next_version);
        return opened.snapshot;
    }

    pub fn deinit(self: *TempStore) void {
        self.db.close();
        self.alloc.free(self.path);
        self.alloc.free(self.root);
        self.tmp.cleanup();
    }
};

pub const AppTestHarness = struct {
    store: TempStore,
    app: App,

    pub fn init(self: *AppTestHarness) !void {
        try self.initWith(null);
    }

    pub fn initWith(self: *AppTestHarness, seed: ?storage.Data) !void {
        const opened = try TempStore.openSeeded(app_state.allocator, "settings.json", seed);
        self.store = opened.store;
        errdefer self.store.deinit();
        self.app = .{
            .db = &self.store.db,
            .snapshot = opened.snapshot,
        };
        errdefer self.app.deinit();
        try main.attachHost(&self.app);
    }

    pub fn attachDummyHost(self: *AppTestHarness) !win.HWND {
        const hwnd = try createDummyWindow(0, null);
        self.app.window = hwnd;
        return hwnd;
    }

    pub fn deinit(self: *AppTestHarness) void {
        self.app.deinit();
        self.store.deinit();
    }
};

/// Lightweight mock `HostPort` for desktop unit tests.
pub const TestSink = struct {
    insert_count: usize = 0,
    last_insert_index: ?usize = null,
    profile_count: usize = 0,
    reaction_count: usize = 0,
    changed_count: usize = 0,
    changed_result: bool = true,
    key_capture_active: bool = false,
    key_capture_changes: usize = 0,
    shortcut_save_count: usize = 0,
    shortcut_save_result: bool = true,
    shortcut_confirm_result: bool = true,

    pub fn hostPort(self: *TestSink) HostPort {
        return .{ .context = self, .command_fn = dispatchCommand, .query_fn = dispatchQuery };
    }

    fn dispatchCommand(ctx: *anyopaque, command: HostCommand) void {
        const self: *TestSink = @ptrCast(@alignCast(ctx));
        switch (command) {
            .palette_insert => |index| {
                self.insert_count += 1;
                self.last_insert_index = index;
            },
            .palette_profile => self.profile_count += 1,
            .palette_reaction => self.reaction_count += 1,
            .palette_key_capture => |active| {
                self.key_capture_active = active;
                self.key_capture_changes += 1;
            },
            else => {},
        }
    }

    fn dispatchQuery(ctx: *anyopaque, query: HostQuery) bool {
        const self: *TestSink = @ptrCast(@alignCast(ctx));
        return switch (query) {
            .library_changed => blk: {
                self.changed_count += 1;
                break :blk self.changed_result;
            },
            .library_edit_allowed => true,
            .shortcut_save => blk: {
                self.shortcut_save_count += 1;
                break :blk self.shortcut_save_result;
            },
            .shortcut_confirm => self.shortcut_confirm_result,
            .library_start_channel_verify, .library_confirm => false,
        };
    }
};
