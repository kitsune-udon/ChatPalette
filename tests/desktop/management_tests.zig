const std = @import("std");
const t = std.testing;
const h = @import("desktop_harness.zig");
const storage = h.storage;
const windows = h.windows;
const host_bridge = h.host_bridge;
const view = h.view;
const palette_library = h.palette_library;
const TempStore = h.TempStore;
const TestSink = h.TestSink;
const createDummyWindow = h.createDummyWindow;
const Palette = view.Palette;
const ChannelRequest = palette_library.ChannelRequest;
const savedViewWarning = palette_library.savedViewWarning;
const parent_restore_notice = palette_library.parent_restore_notice;
const win = windows.api;

const LibraryFixture = struct {
    store: TempStore,
    snapshot: storage.Snapshot,
    sink: TestSink = .{ .changed_result = false },
    palette: Palette = .{},

    fn init(self: *LibraryFixture, alloc: std.mem.Allocator, seed: ?storage.Data, attach_sink: bool) !void {
        const opened = try TempStore.openSeeded(alloc, "settings.json", seed);
        self.store = opened.store;
        errdefer self.store.deinit();
        self.snapshot = opened.snapshot;
        errdefer self.snapshot.deinit();
        self.sink = .{ .changed_result = false };
        self.palette = .{ .shell = .{ .host_port = if (attach_sink) self.sink.hostPort() else null } };
    }

    fn initOpen(self: *LibraryFixture, alloc: std.mem.Allocator, seed: ?storage.Data, attach_sink: bool) !void {
        try self.init(alloc, seed, attach_sink);
        errdefer {
            self.snapshot.deinit();
            self.store.deinit();
        }
        try self.palette.open();
        self.palette.attachStorage(&self.store.db, &self.snapshot);
        const profile_id = if (self.snapshot.data.preferences.auto_mode) "" else self.snapshot.data.preferences.input_profile_id;
        self.palette.refreshSnapshot(&self.snapshot, profile_id);
    }

    fn deinit(self: *LibraryFixture) void {
        self.palette.close();
        self.snapshot.deinit();
        self.store.deinit();
    }
};

test "desktop: palette library retries restoring the original disabled parent without repeating its saved edit" {
    const Probe = struct {
        block: bool = true,
        enable_attempts: usize = 0,

        fn observe(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, _: win.UINT_PTR, context: win.DWORD_PTR) callconv(.winapi) win.LRESULT {
            const self: *@This() = @ptrFromInt(context);
            if (message == win.WM_ENABLE and wparam != 0) {
                self.enable_attempts += 1;
                if (self.block) _ = win.EnableWindow(hwnd, 0);
            }
            return win.DefSubclassProc(hwnd, message, wparam, lparam);
        }
    };
    var f: LibraryFixture = undefined;
    try f.initOpen(t.allocator, .{ .shared_items = &.{.{ .id = "saved-id", .name = "通知試験", .text = "最初の本文" }} }, true);
    defer f.deinit();
    const other = try createDummyWindow(win.WS_DISABLED, null);
    defer _ = win.DestroyWindow(other);
    var probe: Probe = .{};
    try t.expect(win.SetWindowSubclass(f.palette.window, Probe.observe, 81, @intFromPtr(&probe)) != 0);
    defer _ = win.RemoveWindowSubclass(f.palette.window, Probe.observe, 81);

    try f.palette.library.dialog.openAt(f.palette.library.editorHost(), .edit_item, f.snapshot.data.shared_items[0], "");
    const closed_editor = f.palette.library.dialog.hwnd();
    windows.setText(f.palette.library.dialog.openEditor().?.textHwnd(), "確定した本文");
    try f.palette.library.dialog.save();
    try t.expect(closed_editor != null and win.IsWindow(closed_editor) == 0 and !f.palette.isEditingLibrary());
    try t.expect(f.palette.library.parent_restore != null and win.IsWindowEnabled(f.palette.window) == 0);
    try t.expectEqual(@as(usize, 1), probe.enable_attempts);
    try h.expectWindowText(f.palette.alert_notice, parent_restore_notice);

    f.palette.show();
    try t.expect(f.palette.library.parent_restore != null and win.IsWindowEnabled(f.palette.window) == 0);
    try t.expectEqual(@as(usize, 2), probe.enable_attempts);
    probe.block = false;
    f.palette.show();
    try t.expect(f.palette.library.parent_restore == null and win.IsWindowEnabled(f.palette.window) != 0);
    try t.expectEqual(@as(usize, 3), probe.enable_attempts);
    try t.expect(!f.palette.alert_banner.isVisible());
    var saved = try f.store.readSnapshot();
    defer saved.deinit();
    try t.expectEqualStrings("確定した本文", saved.data.shared_items[0].text);
    try t.expect(win.IsWindowEnabled(other) == 0);

    _ = win.EnableWindow(f.palette.window, 0);
    try f.palette.library.dialog.openAt(f.palette.library.editorHost(), .edit_item, saved.data.shared_items[0], "");
    f.palette.library.dialog.cancel();
    try t.expect(f.palette.library.parent_restore == null and win.IsWindowEnabled(f.palette.window) == 0);
    try t.expectEqual(@as(usize, 3), probe.enable_attempts);
}

test "desktop: palette library reorders, duplicates, and saves view warning notices cleanly" {
    var f: LibraryFixture = undefined;
    try f.initOpen(t.allocator, .{
        .shared_items = &.{
            .{ .id = "first", .name = "第一👏", .text = "本文" },
            .{ .id = "second", .name = "第二", .text = "body" },
        },
    }, true);
    defer f.deinit();

    f.palette.alert(savedViewWarning(true).?);
    try h.expectWindowText(f.palette.alert_notice, "保存済みです。パレットを更新できませんでした。パレットを開き直してください。");
    f.palette.showLibraryError(error.ItemMissing);
    try h.expectWindowText(f.palette.alert_notice, "対象が見つかりません。選び直してください。");
    f.palette.alert("");
    try t.expect(!f.palette.alert_banner.isVisible());

    f.palette.library.moveItemOrder("", f.snapshot.data.shared_items[0], false);
    try t.expectEqualStrings("first", f.snapshot.data.shared_items[1].id);
    try t.expectEqual(@as(usize, 1), f.sink.changed_count);

    f.palette.library.duplicateItem("", f.snapshot.data.shared_items[1]);
    try t.expectEqual(@as(usize, 3), f.snapshot.data.shared_items.len);
    try t.expectEqual(@as(usize, 2), f.sink.changed_count);
}

test "desktop: move editor saves the displayed destination ID across profile deletion" {
    const CloseDuringBuild = struct {
        var editor: win.HWND = null;

        fn observe(code: c_int, wparam: win.WPARAM, lparam: win.LPARAM) callconv(.winapi) win.LRESULT {
            if (code == win.HC_ACTION and editor == null) {
                const message: *const win.CWPSTRUCT = @ptrFromInt(@as(usize, @bitCast(lparam)));
                if (message.message == win.CB_ADDSTRING) {
                    editor = win.GetParent(message.hwnd);
                    _ = win.SendMessageW(editor, win.WM_CLOSE, 0, 0);
                }
            }
            return win.CallNextHookEx(null, code, wparam, lparam);
        }
    };
    var f: LibraryFixture = undefined;
    try f.initOpen(t.allocator, .{
        .profiles = &.{
            .{ .id = "link-a", .name = "同じ名前" },
            .{ .id = "link-A", .name = "同じ名前" },
            .{ .id = "third", .name = "別の配信者" },
        },
        .shared_items = &.{.{ .id = "moved", .name = "弾幕", .text = "本文", .slot = 1 }},
    }, true);
    defer f.deinit();
    const pal = &f.palette;

    {
        const hook = win.SetWindowsHookExW(win.WH_CALLWNDPROC, @ptrCast(&CloseDuringBuild.observe), null, windows.core.GetCurrentThreadId()) orelse return error.TestBuildHook;
        defer _ = win.UnhookWindowsHookEx(hook);
        defer CloseDuringBuild.editor = null;
        try pal.library.dialog.openAt(pal.library.editorHost(), .move_item, f.snapshot.data.shared_items[0], "");
        try t.expect(CloseDuringBuild.editor != null);
        try t.expect(win.IsWindow(CloseDuringBuild.editor) == 0);
        try t.expect(pal.library.dialog.hwnd() == null and win.IsWindowEnabled(pal.window) != 0);
    }

    try pal.library.dialog.openAt(pal.library.editorHost(), .move_item, f.snapshot.data.shared_items[0], "");
    try t.expectEqual(@as(win.LRESULT, 3), win.SendMessageW(pal.library.dialog.openEditor().?.choiceHwnd(), win.CB_GETCOUNT, 0, 0));
    windows.setComboChoice(pal.library.dialog.openEditor().?.choiceHwnd(), 1);
    _ = try f.store.db.applyProfile(&f.snapshot, .{ .delete = "link-a" });
    try pal.library.dialog.save();
    try t.expect(pal.library.dialog.hwnd() == null);
    var saved = try f.store.readSnapshot();
    defer saved.deinit();
    const moved = try saved.data.itemsFor("link-A");
    try t.expectEqual(@as(usize, 1), moved.len);
    try t.expectEqualStrings("moved", moved[0].id);
    try t.expectEqual(@as(u8, 0), moved[0].slot);
    try t.expectEqual(@as(usize, 0), (try saved.data.itemsFor("third")).len);
    try t.expectEqual(@as(usize, 0), saved.data.shared_items.len);

    try pal.library.dialog.openAt(pal.library.editorHost(), .move_item, moved[0], "link-A");
    try t.expectEqual(@as(win.LRESULT, 2), win.SendMessageW(pal.library.dialog.openEditor().?.choiceHwnd(), win.CB_GETCOUNT, 0, 0));
    try t.expectEqual(@as(?usize, 0), windows.getComboChoice(pal.library.dialog.openEditor().?.choiceHwnd()));
    windows.setComboChoice(pal.library.dialog.openEditor().?.choiceHwnd(), 1);
    _ = try f.store.db.applyProfile(&f.snapshot, .{ .delete = "third" });
    try t.expectError(error.ProfileMissing, pal.library.dialog.save());
    try t.expect(pal.library.dialog.hwnd() != null);
    windows.setComboChoice(pal.library.dialog.openEditor().?.choiceHwnd(), 0);
    try pal.library.dialog.save();
    var returned = try f.store.readSnapshot();
    defer returned.deinit();
    try t.expectEqual(@as(usize, 1), returned.data.shared_items.len);
    try t.expectEqualStrings("moved", returned.data.shared_items[0].id);
    try t.expectEqual(@as(usize, 0), (try returned.data.itemsFor("link-A")).len);

    _ = try f.store.db.applyProfile(&f.snapshot, .{ .delete = "link-A" });
    try pal.library.dialog.openAt(pal.library.editorHost(), .move_item, f.snapshot.data.shared_items[0], "");
    try t.expectEqual(@as(?usize, null), windows.getComboChoice(pal.library.dialog.openEditor().?.choiceHwnd()));
    try t.expect(win.IsWindowEnabled(pal.library.dialog.openEditor().?.save_button) == 0);
}

const LinkFixture = struct {
    const Transition = enum { none, edit_choice, cancel, replace_with_error, changed_channel, changed_window, changed_owner };

    palette: *Palette,
    channel: []const u8 = "/@linked",
    transition: Transition = .none,
    lookups: usize = 0,
    verifies: usize = 0,
    changed_calls: usize = 0,
    replacement_error: ?anyerror = null,
    busy: bool = false,
    actions_disabled_while_waiting: bool = false,
    pending_editor: win.HWND = null,
    pending_generation: u64 = 0,
    pending_target: [64]u8 = undefined,
    pending_target_len: usize = 0,
    pending_name: [64]u8 = undefined,
    pending_name_len: usize = 0,

    fn makeCandidate(self: *const LinkFixture, change: Transition) ChannelRequest {
        return .{
            .channel = if (change == .changed_channel) "/@FRESH" else self.channel,
            .author = "合成配信者",
            .target = if (change == .changed_window) 27 else 26,
            .target_pid = if (change == .changed_owner) 91 else 90,
        };
    }

    fn completeVerify(self: *LinkFixture) void {
        const change = self.transition;
        self.transition = .none;
        switch (change) {
            .edit_choice => windows.setComboChoice(self.palette.library.dialog.openEditor().?.choiceHwnd(), 2),
            .cancel, .replace_with_error => {
                self.busy = true;
                self.palette.operationButtons(false, false);
                _ = win.SendMessageW(self.palette.library.dialog.hwnd(), win.WM_CLOSE, 0, 0);
                self.actions_disabled_while_waiting = win.IsWindowEnabled(self.palette.danmaku.add_item_button) == 0;
                self.busy = false;
                if (change == .replace_with_error) {
                    const replacement = self.makeCandidate(.none);
                    self.palette.library.dialog.openLinkWithCandidate(self.palette.library.editorHost(), "", &replacement) catch |failure| {
                        self.replacement_error = failure;
                    };
                }
            },
            else => {},
        }
        const latest = self.makeCandidate(change);
        self.palette.library.dialog.finishAsyncLinkSave(
            self.pending_editor,
            self.pending_generation,
            self.pending_target[0..self.pending_target_len],
            self.pending_name[0..self.pending_name_len],
            &latest,
        );
        if (self.palette.library.dialog.hwnd() == null) self.palette.operationButtons(true, false);
    }

    fn port(self: *LinkFixture) host_bridge.HostPort {
        return .{ .context = self, .command_fn = dispatchCommand, .query_fn = dispatchQuery };
    }

    fn dispatchCommand(ctx: *anyopaque, cmd: host_bridge.HostCommand) void {
        const self: *LinkFixture = @ptrCast(@alignCast(ctx));
        switch (cmd) {
            .library_start_channel_lookup => |origin| {
                self.lookups += 1;
                const candidate = self.makeCandidate(.none);
                self.palette.openResolvedLink(origin, &candidate);
            },
            else => {},
        }
    }

    fn dispatchQuery(ctx: *anyopaque, q: host_bridge.HostQuery) bool {
        const self: *LinkFixture = @ptrCast(@alignCast(ctx));
        return switch (q) {
            .library_edit_allowed => !self.busy,
            .library_changed => blk: {
                self.changed_calls += 1;
                break :blk false;
            },
            .library_start_channel_verify => |verify| blk: {
                self.verifies += 1;
                self.pending_editor = verify.editor_window;
                self.pending_generation = verify.editor_generation;
                self.pending_target_len = @min(verify.target_id.len, self.pending_target.len);
                @memcpy(self.pending_target[0..self.pending_target_len], verify.target_id[0..self.pending_target_len]);
                self.pending_name_len = @min(verify.display_name.len, self.pending_name.len);
                @memcpy(self.pending_name[0..self.pending_name_len], verify.display_name[0..self.pending_name_len]);
                break :blk true;
            },
            else => false,
        };
    }
};

test "desktop: channel linking uses the displayed identity and drops results after cancel or replacement" {
    var f: LibraryFixture = undefined;
    try f.init(t.allocator, .{
        .preferences = .{ .auto_mode = false, .input_profile_id = "fan-a" },
        .profiles = &.{
            .{ .id = "fan-a", .name = "same", .channel = "/@old" },
            .{ .id = "fan-A", .name = "same", .channel = "/@linked" },
        },
    }, false);
    defer f.deinit();
    const pal = &f.palette;
    var fixture: LinkFixture = .{ .palette = pal };
    pal.shell.host_port = fixture.port();
    try pal.open();
    pal.attachStorage(&f.store.db, &f.snapshot);
    pal.refreshSnapshot(&f.snapshot, "fan-a");
    _ = win.ShowWindow(pal.window, win.SW_SHOWNOACTIVATE);

    pal.library.startChannelLookup("");
    try t.expectEqual(@as(?usize, 2), windows.getComboChoice(pal.library.dialog.openEditor().?.choiceHwnd()));
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowEnabled(pal.window));
    pal.library.dialog.cancel();
    try t.expect(pal.library.dialog.hwnd() == null and win.IsWindowEnabled(pal.window) != 0);

    fixture.channel = "/@fresh";
    const fresh = fixture.makeCandidate(.none);
    try pal.library.dialog.openLinkWithCandidate(pal.library.editorHost(), "fan-a", &fresh);
    try t.expectEqual(@as(?usize, 1), windows.getComboChoice(pal.library.dialog.openEditor().?.choiceHwnd()));
    fixture.transition = .edit_choice;
    try pal.library.dialog.save();
    try t.expect(pal.library.dialog.isSaving());
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowEnabled(pal.library.dialog.openEditor().?.save_button));
    fixture.completeVerify();
    try t.expectEqualStrings("/@fresh", f.snapshot.data.findProfile("fan-a").?.channel);
    try t.expectEqualStrings("/@linked", f.snapshot.data.findProfile("fan-A").?.channel);
    try t.expect(pal.library.dialog.hwnd() == null);

    for ([_]LinkFixture.Transition{ .changed_channel, .changed_window, .changed_owner }) |change| {
        pal.library.startChannelLookup("fan-a");
        fixture.transition = change;
        try pal.library.dialog.save();
        fixture.completeVerify();
        try h.expectWindowTextContains(pal.library.dialog.openEditor().?.status, "チャンネルが変わりました");
        try t.expect(pal.library.dialog.hwnd() != null and win.IsWindowEnabled(pal.window) == 0);
        try t.expect(win.IsWindowEnabled(pal.library.dialog.openEditor().?.save_button) != 0);
        pal.library.dialog.cancel();
    }

    for ([_]LinkFixture.Transition{ .cancel, .replace_with_error }) |change| {
        fixture.channel = "/@uncommitted";
        pal.library.startChannelLookup("fan-a");
        const prior = pal.library.dialog.lifecycle.generation;
        fixture.transition = change;
        try pal.library.dialog.save();
        fixture.completeVerify();
        if (change == .replace_with_error) {
            try t.expect(fixture.replacement_error == null);
            try t.expect(pal.library.dialog.hwnd() != null and pal.library.dialog.lifecycle.generation != prior and win.IsWindowEnabled(pal.window) == 0);
            pal.library.dialog.cancel();
            pal.operationButtons(true, false);
        }
        try t.expect(pal.library.dialog.hwnd() == null and win.IsWindowEnabled(pal.window) != 0);
        try t.expect(fixture.actions_disabled_while_waiting);
        try t.expect(win.IsWindowEnabled(pal.danmaku.add_item_button) != 0);
    }

    var stored = try f.store.readSnapshot();
    defer stored.deinit();
    try t.expectEqualStrings("/@fresh", stored.data.findProfile("fan-a").?.channel);
    try t.expectEqualStrings("/@linked", stored.data.findProfile("fan-A").?.channel);
    try t.expectEqual(@as(usize, 6), fixture.lookups);
    try t.expectEqual(@as(usize, 6), fixture.verifies);
}

test "desktop: palette editor isolates its DPI/font from parent and reveals slot warnings" {
    var f: LibraryFixture = undefined;
    try f.initOpen(t.allocator, .{ .shared_items = &.{.{ .id = "slot-owner", .name = "既存", .text = "本文", .slot = 1 }} }, false);
    defer f.deinit();
    const pal = &f.palette;
    _ = win.ShowWindow(pal.window, win.SW_SHOWNOACTIVATE);

    const parent_dpi = pal.shell.dpi.value;
    const parent_font = pal.shell.font.handle;
    try pal.library.dialog.openAt(pal.library.editorHost(), .add_item, null, "");
    try t.expect(pal.library.dialog.hwnd() != null);
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowEnabled(pal.window));
    const open_ed = pal.library.dialog.openEditor().?;
    try t.expect(open_ed.shell.font.handle != null);

    h.sendDpiChanged(pal.library.dialog.hwnd(), 192, 520, 360);
    try t.expectEqual(@as(u32, 192), open_ed.shell.dpi.value);
    try t.expectEqual(parent_dpi, pal.shell.dpi.value);
    try t.expect(open_ed.shell.font.handle != null and open_ed.shell.font.handle != parent_font);
    try t.expectEqual(parent_font, pal.shell.font.handle);

    try t.expectEqual(@as(win.LONG, 0), win.GetWindowLongW(open_ed.status, win.GWL_STYLE) & win.WS_VISIBLE);
    windows.setComboChoice(open_ed.choiceHwnd(), 1);
    pal.library.dialog.updateChoice();
    try t.expect((win.GetWindowLongW(open_ed.status, win.GWL_STYLE) & win.WS_VISIBLE) != 0);
    var rect: win.RECT = undefined;
    try t.expect(win.GetWindowRect(open_ed.status, &rect) != 0);
    try t.expect(rect.bottom - rect.top > 10);
    windows.setComboChoice(open_ed.choiceHwnd(), 0);
    pal.library.dialog.updateChoice();
    try t.expectEqual(@as(win.LONG, 0), win.GetWindowLongW(open_ed.status, win.GWL_STYLE) & win.WS_VISIBLE);

    pal.library.dialog.cancel();
    try t.expect(pal.library.dialog.hwnd() == null);
    try t.expect(win.IsWindowEnabled(pal.window) != 0);
    try t.expect(pal.library.parent_restore == null);
}

test "desktop: editor save closes dialog and notifies host after committing item" {
    var f: LibraryFixture = undefined;
    try f.initOpen(t.allocator, .{
        .preferences = .{ .auto_mode = false, .input_profile_id = "p1" },
        .profiles = &.{.{ .id = "p1", .name = "配信者1" }},
    }, true);
    defer f.deinit();
    const pal = &f.palette;
    try pal.library.dialog.openAt(pal.library.editorHost(), .add_item, null, "p1");
    windows.setText(pal.library.dialog.openEditor().?.nameHwnd(), "新規弾幕");
    windows.setText(pal.library.dialog.openEditor().?.textHwnd(), "テスト本文");
    try pal.library.dialog.save();
    try t.expect(pal.library.dialog.hwnd() == null);
    try t.expectEqual(@as(usize, 1), f.sink.changed_count);
    try t.expectEqual(@as(usize, 1), (try f.snapshot.data.itemsFor("p1")).len);
}

test "desktop: cancelling link_profile during save returns immediately and discards stale completion" {
    var f: LibraryFixture = undefined;
    try f.init(t.allocator, .{ .profiles = &.{.{ .id = "p1", .name = "配信者1" }} }, false);
    defer f.deinit();
    const pal = &f.palette;
    var fixture: LinkFixture = .{ .palette = pal, .channel = "/@caster" };
    pal.shell.host_port = fixture.port();
    try pal.open();
    pal.attachStorage(&f.store.db, &f.snapshot);
    pal.refreshSnapshot(&f.snapshot, "");
    pal.library.startChannelLookup("");
    try t.expect(pal.library.dialog.hwnd() != null);
    try pal.library.dialog.save();
    try t.expect(pal.library.dialog.isSaving());
    pal.library.dialog.cancel();
    try t.expect(pal.library.dialog.hwnd() == null);
    try t.expect(!pal.isEditingLibrary());
    pal.library.dialog.finishAsyncLinkSave(
        fixture.pending_editor,
        fixture.pending_generation,
        fixture.pending_target[0..fixture.pending_target_len],
        fixture.pending_name[0..fixture.pending_name_len],
        error.ChannelLookupStale,
    );
    try t.expect(pal.library.dialog.hwnd() == null);
    try t.expect(!pal.isEditingLibrary());
}

test "desktop: external WM_NCDESTROY on palette editor unlocks parent, clears saving deadlock, and releases shell/arena" {
    var f: LibraryFixture = undefined;
    try f.initOpen(t.allocator, null, true);
    defer f.deinit();
    const pal = &f.palette;
    try pal.library.dialog.openAt(pal.library.editorHost(), .add_item, null, "");
    const editor_hwnd = pal.library.dialog.hwnd() orelse return error.MissingEditorWindow;
    try t.expect(win.IsWindowEnabled(pal.window) == 0);
    try t.expect(pal.library.dialog.isActive());
    _ = win.DestroyWindow(editor_hwnd);
    try t.expect(pal.library.dialog.hwnd() == null);
    try t.expect(!pal.library.dialog.isActive());
    try t.expect(!pal.isEditingLibrary());
    try t.expect(win.IsWindowEnabled(pal.window) != 0);

    var fixture: LinkFixture = .{ .palette = pal, .channel = "/@destroyed-mid-save" };
    pal.shell.host_port = fixture.port();
    pal.library.startChannelLookup("");
    const link_hwnd = pal.library.dialog.hwnd() orelse return error.MissingEditorWindow;
    const link_gen = pal.library.dialog.lifecycle.generation;
    try pal.library.dialog.save();
    try t.expect(pal.library.dialog.isSaving());
    try t.expect(pal.isEditingLibrary());
    _ = win.DestroyWindow(link_hwnd);
    try t.expect(pal.library.dialog.hwnd() == null);
    try t.expect(!pal.library.dialog.isSaving());
    try t.expect(!pal.library.dialog.isActive());
    try t.expect(!pal.isEditingLibrary());
    try t.expect(pal.library.dialog.lifecycle.generation != link_gen);
    try t.expect(win.IsWindowEnabled(pal.window) != 0);
    const profiles_before = f.snapshot.data.profiles.len;
    const late_candidate = fixture.makeCandidate(.none);
    pal.library.dialog.finishAsyncLinkSave(
        fixture.pending_editor,
        fixture.pending_generation,
        fixture.pending_target[0..fixture.pending_target_len],
        fixture.pending_name[0..fixture.pending_name_len],
        &late_candidate,
    );
    try t.expectEqual(profiles_before, f.snapshot.data.profiles.len);
    try t.expect(!pal.isEditingLibrary());
}
