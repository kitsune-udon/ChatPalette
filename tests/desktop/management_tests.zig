const std = @import("std");
const t = std.testing;
const h = @import("desktop_harness.zig");
const storage = h.storage;
const windows = h.windows;
const host_bridge = h.host_bridge;
const management = h.management;
const TempStore = h.TempStore;
const TestSink = h.TestSink;
const createDummyWindow = h.createDummyWindow;
const Management = management.Management;
const Id = management.Id;
const ChannelRequest = management.ChannelRequest;
const savedViewWarning = management.savedViewWarning;
const pointerParam = management.pointerParam;
const parent_restore_notice = management.parent_restore_notice;
const win = windows.api;
const wide = windows.wide;

const ManagementFixture = struct {
    store: TempStore,
    snapshot: storage.Snapshot,
    sink: TestSink = .{ .changed_result = false },
    view: Management = .{},

    fn init(self: *ManagementFixture, alloc: std.mem.Allocator, seed: ?storage.Data, attach_sink: bool) !void {
        const opened = try TempStore.openSeeded(alloc, "settings.json", seed);
        self.store = opened.store;
        errdefer self.store.deinit();
        self.snapshot = opened.snapshot;
        errdefer self.snapshot.deinit();
        self.sink = .{ .changed_result = false };
        self.view = .{ .shell = .{ .host_port = if (attach_sink) self.sink.hostPort() else null } };
    }

    fn initOpen(self: *ManagementFixture, alloc: std.mem.Allocator, seed: ?storage.Data, attach_sink: bool) !void {
        try self.init(alloc, seed, attach_sink);
        errdefer {
            self.snapshot.deinit();
            self.store.deinit();
        }
        try self.view.open(&self.store.db, &self.snapshot);
    }

    fn deinit(self: *ManagementFixture) void {
        self.view.close();
        self.snapshot.deinit();
        self.store.deinit();
    }
};

test "desktop: management retries restoring the original disabled parent without repeating its saved edit" {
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
    var f: ManagementFixture = undefined;
    try f.initOpen(t.allocator, .{ .shared_items = &.{.{ .id = "saved-id", .name = "通知試験", .text = "最初の本文" }} }, true);
    defer f.deinit();
    const other = try createDummyWindow(win.WS_DISABLED, null);
    defer _ = win.DestroyWindow(other);
    var probe: Probe = .{};
    try t.expect(win.SetWindowSubclass(f.view.window, Probe.observe, 81, @intFromPtr(&probe)) != 0);
    defer _ = win.RemoveWindowSubclass(f.view.window, Probe.observe, 81);

    try f.view.dialog.openAt(f.view.editorHost(), .edit_item, f.snapshot.data.shared_items[0], "");
    const closed_editor = f.view.dialog.hwnd();
    windows.setText(f.view.dialog.openEditor().?.textHwnd(), "確定した本文");
    try f.view.dialog.save();
    try t.expect(closed_editor != null and win.IsWindow(closed_editor) == 0 and !f.view.isEditing());
    try t.expect(f.view.parent_restore != null and win.IsWindowEnabled(f.view.window) == 0);
    try t.expectEqual(@as(usize, 1), probe.enable_attempts);
    try h.expectWindowText(f.view.notice, "通知：保存しました。\r\n" ++ parent_restore_notice);

    f.view.show();
    try t.expect(f.view.parent_restore != null and win.IsWindowEnabled(f.view.window) == 0);
    try t.expectEqual(@as(usize, 2), probe.enable_attempts);
    probe.block = false;
    f.view.show();
    try t.expect(f.view.parent_restore == null and win.IsWindowEnabled(f.view.window) != 0);
    try t.expectEqual(@as(usize, 3), probe.enable_attempts);
    try h.expectWindowText(f.view.notice, "通知：保存しました。");
    var saved = try f.store.readSnapshot();
    defer saved.deinit();
    try t.expectEqualStrings("確定した本文", saved.data.shared_items[0].text);
    try t.expect(win.IsWindowEnabled(other) == 0);

    _ = win.EnableWindow(f.view.window, 0);
    try f.view.dialog.openAt(f.view.editorHost(), .edit_item, saved.data.shared_items[0], "");
    f.view.dialog.cancel();
    try t.expect(f.view.parent_restore == null and win.IsWindowEnabled(f.view.window) == 0);
    try t.expectEqual(@as(usize, 3), probe.enable_attempts);
}

test "desktop: management notice wraps scrolls and supports selecting its complete text" {
    const Probe = struct {
        copied: bool = false,
        first: win.DWORD = 0,
        last: win.DWORD = 0,

        fn observeCopy(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, _: win.UINT_PTR, context: win.DWORD_PTR) callconv(.winapi) win.LRESULT {
            if (message == win.WM_COPY) {
                const self: *@This() = @ptrFromInt(context);
                _ = win.SendMessageW(hwnd, win.EM_GETSEL, @intFromPtr(&self.first), pointerParam(&self.last));
                self.copied = true;
                return 0;
            }
            return win.DefSubclassProc(hwnd, message, wparam, lparam);
        }

        fn checkLayout(view: *Management, width: i32, height: i32) !i32 {
            const dpi = view.shell.dpi;
            try h.resizeClientArea(view.window, dpi, width, height);
            view.resize();
            var notice: win.RECT = undefined;
            var back: win.RECT = undefined;
            var list: win.RECT = undefined;
            try t.expect(win.GetWindowRect(view.notice, &notice) != 0 and win.GetWindowRect(view.back, &back) != 0 and win.GetWindowRect(view.list, &list) != 0);
            try t.expect(notice.left == list.left and notice.right == list.right);
            try t.expect(notice.bottom - notice.top >= dpi.pixels(44) and notice.bottom <= back.top);
            try t.expect(win.SendMessageW(view.list, win.LVM_GETCOUNTPERPAGE, 0, 0) >= 1);
            return notice.right - notice.left;
        }
    };
    var f: ManagementFixture = undefined;
    try f.initOpen(t.allocator, .{ .shared_items = &.{.{ .id = "notice-row", .name = "弾幕", .text = "本文" }} }, false);
    defer f.deinit();
    const view = &f.view;
    _ = win.ShowWindow(view.window, win.SW_SHOWNOACTIVATE);
    try t.expect(win.IsWindowVisible(view.notice) == 0 and win.GetWindowTextLengthW(view.notice) == 0);
    try t.expect(win.GetNextDlgTabItem(view.window, view.back, 1) != view.notice);
    const style: u32 = @bitCast(win.GetWindowLongW(view.notice, win.GWL_STYLE));
    const notice_styles: u32 = win.ES_MULTILINE | win.ES_READONLY | win.WS_TABSTOP;
    try t.expect(style & notice_styles == notice_styles);
    try t.expect(style & @as(u32, win.WS_HSCROLL | win.ES_AUTOHSCROLL) == 0);

    view.setNotice(savedViewWarning(true, false).?);
    try h.expectWindowText(view.notice, "通知：保存済みです。管理画面を更新できませんでした。管理画面を開き直してください。");
    view.showError(error.ItemMissing);
    try h.expectWindowText(view.notice, "通知：対象が見つかりません。選び直してください。");

    const long_notice =
        "保存済みです。\r\n管理一覧を更新できませんでした。\r\nパレットは更新済みです。\r\n" ++
        "選び直してから操作を続けてください。\r\n画面を閉じても確定済みのデータは残ります。\r\n" ++
        "本文はこの編集欄から確認できます。\r\nコピーする範囲を選択できます。\r\n末尾の確認";
    view.setNotice(long_notice);
    try t.expect(win.IsWindowVisible(view.notice) != 0);
    try t.expectEqual(view.notice, win.GetNextDlgTabItem(view.window, view.back, 1));
    try t.expectEqual(view.back, win.GetNextDlgTabItem(view.window, view.notice, 0));
    try t.expectEqual(view.support, win.GetNextDlgTabItem(view.window, view.back, 0));
    const narrow = try Probe.checkLayout(view, 360, 520);
    const wide_width = try Probe.checkLayout(view, 760, 660);
    try t.expect(wide_width > narrow);
    try t.expectEqual(narrow, try Probe.checkLayout(view, 360, 520));
    const first_line = win.SendMessageW(view.notice, win.EM_GETFIRSTVISIBLELINE, 0, 0);
    try t.expect(win.SendMessageW(view.notice, win.EM_GETLINECOUNT, 0, 0) >= 8);
    try t.expect(win.GetWindowLongW(view.notice, win.GWL_STYLE) & win.WS_VSCROLL != 0);
    _ = win.SendMessageW(view.notice, win.WM_VSCROLL, win.SB_BOTTOM, 0);
    try t.expect(win.SendMessageW(view.notice, win.EM_GETFIRSTVISIBLELINE, 0, 0) > first_line);
    try h.expectWindowText(view.notice, "通知：" ++ long_notice);

    const text_length: win.DWORD = @intCast(win.GetWindowTextLengthW(view.notice));
    const match_length: win.DWORD = @intCast(wide("末尾の確認").len);
    const selection_start = text_length - match_length;
    var copy: Probe = .{};
    try t.expect(win.SetWindowSubclass(view.notice, Probe.observeCopy, 67, @intFromPtr(&copy)) != 0);
    defer _ = win.RemoveWindowSubclass(view.notice, Probe.observeCopy, 67);
    _ = win.SendMessageW(view.notice, win.EM_SETSEL, selection_start, -1);
    _ = win.SendMessageW(view.notice, win.WM_COPY, 0, 0);
    try t.expect(copy.copied);
    try t.expectEqual(text_length, copy.last);
    try t.expectEqual(selection_start, copy.first);

    view.setNotice("");
    try t.expect(win.IsWindowVisible(view.notice) == 0 and win.GetWindowTextLengthW(view.notice) == 0);
    try t.expect(win.GetNextDlgTabItem(view.window, view.back, 1) != view.notice);
}

test "desktop: native ListView rows stay published until explicit refresh" {
    var f: ManagementFixture = undefined;
    try f.initOpen(t.allocator, .{ .shared_items = &.{.{ .id = "alpha", .name = "Alpha 日本語", .text = "first", .slot = 1 }} }, true);
    defer f.deinit();
    const view = &f.view;
    try t.expect(win.IsWindowVisible(view.window) == 0);
    try t.expect(view.displayed_lease != null);
    var buffer: [64]u16 = undefined;
    try t.expectEqualSlices(u16, wide("Alpha 日本語"), try readTestCell(view.list, 0, &buffer));
    try t.expectEqualSlices(u16, wide("first"), try readTestCell(view.list, 1, &buffer));
    try t.expectEqualSlices(u16, wide("Ctrl+Alt+3"), try readTestCell(view.list, 2, &buffer));
    _ = try f.store.db.applyItem(&f.snapshot, "", .{ .edit = .{ .id = "alpha", .values = .{ .name = "Changed", .text = "replacement", .slot = 1 } } });
    f.snapshot.data.preferences.shortcut_keys[@intFromEnum(storage.Action.shared1)] = "^+F12";
    try t.expectEqualStrings("replacement", f.snapshot.data.shared_items[0].text);
    try t.expectEqualSlices(u16, wide("Alpha 日本語"), try readTestCell(view.list, 0, &buffer));
    try t.expectEqualSlices(u16, wide("first"), try readTestCell(view.list, 1, &buffer));
    try t.expectEqualSlices(u16, wide("Ctrl+Alt+3"), try readTestCell(view.list, 2, &buffer));
    try t.expectEqual(@as(i32, 0), findTestText(view.list, wide("Alpha 日本語")));
    try t.expectEqual(@as(i32, -1), findTestText(view.list, wide("Changed")));
    {
        if (win.SetWindowSubclass(view.list, refuseTestListInsert, 2, 0) == 0) return error.CannotSetNativeRenderFault;
        defer _ = win.RemoveWindowSubclass(view.list, refuseTestListInsert, 2);
        view.refresh();
        try t.expect(view.list_update_failed);
        try t.expect(win.IsWindowEnabled(view.item_buttons[0]) == 0);
    }
    view.refresh();
    try t.expect(!view.list_update_failed);
    try t.expect(win.IsWindowEnabled(view.item_buttons[0]) != 0);
    try t.expectEqualSlices(u16, wide("Changed"), try readTestCell(view.list, 0, &buffer));
    try t.expectEqualSlices(u16, wide("replacement"), try readTestCell(view.list, 1, &buffer));
    try t.expectEqualSlices(u16, wide("Ctrl+Shift+F12"), try readTestCell(view.list, 2, &buffer));
    try t.expectEqual(@as(i32, 0), findTestText(view.list, wide("Changed")));
    try t.expectEqual(@as(i32, -1), findTestText(view.list, wide("Alpha 日本語")));
    try t.expectEqualStrings("alpha", f.snapshot.data.shared_items[0].id);
    try t.expectEqualStrings("alpha", view.displayed_rows[0].id);
}

fn refuseTestListInsert(window: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, _: usize, _: usize) callconv(.winapi) win.LRESULT {
    if (message == win.LVM_SETITEMCOUNT and wparam != 0) return 0;
    return win.DefSubclassProc(window, message, wparam, lparam);
}

fn findTestText(list: win.HWND, query: [:0]const u16) i32 {
    var request = std.mem.zeroes(win.LVFINDINFOW);
    request.flags = win.LVFI_STRING;
    request.psz = query.ptr;
    return @truncate(win.SendMessageW(list, win.LVM_FINDITEMW, std.math.maxInt(win.WPARAM), pointerParam(&request)));
}

fn readTestCell(list: win.HWND, column: c_int, buffer: []u16) ![]const u16 {
    @memset(buffer, 0xa5a5);
    var cell = std.mem.zeroes(win.LVITEMW);
    cell.mask = win.LVIF_TEXT;
    cell.iItem = 0;
    cell.iSubItem = column;
    cell.pszText = buffer.ptr;
    cell.cchTextMax = @intCast(buffer.len);
    if (win.SendMessageW(list, win.LVM_GETITEMW, 0, pointerParam(&cell)) == 0) return error.CannotReadCell;
    const end = std.mem.indexOfScalar(u16, buffer, 0) orelse return error.UnterminatedCell;
    return buffer[0..end];
}

test "desktop: native ListView keyboard prefix search updates selection identity" {
    var f: ManagementFixture = undefined;
    try f.initOpen(t.allocator, .{ .shared_items = &.{
        .{ .id = "alpha", .name = "Alpha 日本語", .text = "first" },
        .{ .id = "beta", .name = "Beta", .text = "second" },
        .{ .id = "gamma", .name = "Gamma", .text = "third" },
    } }, true);
    defer f.deinit();
    const view = &f.view;
    try t.expect((win.GetWindowLongW(view.list, win.GWL_STYLE) & win.LVS_OWNERDATA) != 0);
    try t.expectEqual(@as(i32, 1), findTestText(view.list, wide("Beta")));
    try t.expectEqual(@as(i32, -1), findTestText(view.list, wide("missing")));

    view.show();
    _ = h.selectListViewRow(view.list, 0, win.LVIS_SELECTED | win.LVIS_FOCUSED);
    _ = win.SetFocus(view.list);
    _ = win.SendMessageW(view.list, win.WM_CHAR, 'b', 1);
    try t.expectEqual(@as(?usize, 1), view.selectedIndex());
    try t.expectEqualStrings("beta", view.selection orelse return error.NativeSearchDidNotUpdateIdentity);

    f.snapshot.data.shared_items = &.{};
    view.refresh();
    try t.expectEqual(@as(win.LRESULT, 0), win.SendMessageW(view.list, win.LVM_GETITEMCOUNT, 0, 0));
    try t.expectEqual(@as(?usize, null), view.selectedIndex());
}

test "desktop: management creates its controls before publishing the first selected row once" {
    const Counter = struct {
        fn count(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, _: win.UINT_PTR, context: win.DWORD_PTR) callconv(.winapi) win.LRESULT {
            const calls: *usize = @ptrFromInt(context);
            if (message == win.LVM_SETITEMCOUNT) calls.* += 1;
            return win.DefSubclassProc(hwnd, message, wparam, lparam);
        }
    };
    var f: ManagementFixture = undefined;
    try f.init(t.allocator, .{ .shared_items = &.{.{ .id = "first", .name = "最初", .text = "本文", .slot = 0 }} }, true);
    defer f.deinit();
    const view = &f.view;
    try view.create(&f.store.db, &f.snapshot);
    try t.expect(!view.isRefreshing() and view.displayed_lease == null);
    try t.expectEqual(@as(win.LRESULT, 0), win.SendMessageW(view.list, win.LVM_GETITEMCOUNT, 0, 0));
    try view.selectForEditing("", "first");
    var calls: usize = 0;
    try t.expect(win.SetWindowSubclass(view.list, Counter.count, 1, @intFromPtr(&calls)) != 0);
    defer _ = win.RemoveWindowSubclass(view.list, Counter.count, 1);
    view.show();
    try t.expectEqual(@as(usize, 1), calls);
    try t.expectEqual(@as(?usize, 0), view.selectedIndex());
    const edit = win.GetDlgItem(view.window, @intFromEnum(Id.edit)) orelse return error.TestManagementEditMissing;
    try t.expectEqual(true, win.IsWindowEnabled(edit) != 0);
}

test "desktop: management stores list changes, restores selection by ID, and keeps the input profile separate" {
    var f: ManagementFixture = undefined;
    try f.initOpen(t.allocator, .{
        .preferences = .{ .input_profile_id = "b" },
        .profiles = &.{
            .{ .id = "a", .name = "編集対象" },
            .{ .id = "b", .name = "入力対象" },
        },
        .shared_items = &.{
            .{ .id = "first", .name = "第一👏", .text = "本文" },
            .{ .id = "second", .name = "第二", .text = "body" },
        },
    }, true);
    defer f.deinit();
    const view = &f.view;
    const snap = &f.snapshot;
    try t.expectEqual(@as(win.LRESULT, 2), win.SendMessageW(view.list, win.LVM_GETITEMCOUNT, 0, 0));

    _ = h.selectListViewRow(view.list, 0, win.LVIS_SELECTED);
    _ = win.SendMessageW(view.window, win.WM_COMMAND, @intFromEnum(Id.down), 0);
    try t.expectEqualStrings("first", snap.data.shared_items[1].id);
    try t.expectEqual(@as(?usize, 1), view.selectedIndex());
    try t.expectEqual(@as(usize, 1), f.sink.changed_count);

    windows.setComboChoice(view.scope, 1);
    _ = win.SendMessageW(view.window, win.WM_COMMAND, (@as(usize, win.CBN_SELCHANGE) << 16) | @intFromEnum(Id.scope), 0);
    try t.expectEqualStrings("a", view.editingId());
    try t.expectEqualStrings("b", snap.data.preferences.input_profile_id);
    try t.expectEqual(@as(win.LRESULT, 0), win.SendMessageW(view.list, win.LVM_GETITEMCOUNT, 0, 0));

    try view.selectForEditing("", "first");
    view.refresh();
    try t.expectEqualStrings("", view.editingId());
    try t.expectEqual(@as(?usize, 1), view.selectedIndex());
    try t.expectEqualStrings("b", snap.data.preferences.input_profile_id);

    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const db_data = snap.data;
    defer snap.data = db_data;
    const scratch = arena.allocator();
    const rows = try scratch.alloc(storage.Item, 1000);
    for (rows, 1..) |*row, i| {
        row.* = .{
            .id = try std.fmt.allocPrint(scratch, "item-{d}", .{i}),
            .name = try std.fmt.allocPrint(scratch, "row {d}", .{i}),
            .text = "body",
        };
    }
    const removed = rows[0 .. rows.len - 1];
    const moved = try scratch.alloc(storage.Item, rows.len);
    moved[0] = rows[rows.len - 1];
    @memcpy(moved[1..], removed);

    var reads: NativeManagementReads = .{};
    if (win.SetWindowSubclass(view.list, NativeManagementReads.observe, 2, @intFromPtr(&reads)) == 0)
        return error.CannotTrackNativeManagementReads;
    errdefer _ = win.RemoveWindowSubclass(view.list, NativeManagementReads.observe, 2);
    for ([_][]const storage.Item{ rows, moved, removed }, [_]usize{ 999, 0, 0 }, [_][]const u8{ "item-1000", "item-1000", "item-1" }) |next, index, id| {
        snap.data.shared_items = rows;
        try view.selectForEditing("", "item-1000");
        view.refresh();
        try t.expectEqual(@as(?usize, 999), view.selectedIndex());

        snap.data.shared_items = next;
        reads.text_messages = 0;
        view.refresh();
        try t.expectEqual(@as(usize, 0), reads.text_messages);
        try t.expectEqual(@as(?usize, index), view.selectedIndex());
        try t.expectEqualStrings(id, view.selection orelse return error.SelectionWasNotRestored);
        try t.expectEqualStrings(id, view.items()[view.selectedIndex().?].id);

        var cell = std.mem.zeroes(win.LVITEMW);
        var text_buffer: [20]u16 = @splat(0);
        cell.mask = win.LVIF_TEXT;
        cell.iItem = @intCast(index);
        cell.pszText = &text_buffer;
        cell.cchTextMax = text_buffer.len;
        _ = win.SendMessageW(view.list, win.LVM_GETITEMW, 0, pointerParam(&cell));
        try t.expectEqual(@as(usize, 1), reads.text_messages);
    }
    try t.expect(win.RemoveWindowSubclass(view.list, NativeManagementReads.observe, 2) != 0);

    // A new scope uses its own selection even if it has rows. Explicit
    // clearing and a newly empty scope must also remain unselected.
    const profiles = try scratch.dupe(storage.Profile, snap.data.profiles);
    profiles[0].items = &.{.{ .id = "scope-row", .name = "scope row", .text = "profile body" }};
    snap.data.profiles = profiles;
    view.refresh();
    windows.setComboChoice(view.scope, 1);
    _ = win.SendMessageW(view.window, win.WM_COMMAND, (@as(usize, win.CBN_SELCHANGE) << 16) | @intFromEnum(Id.scope), 0);
    try t.expectEqualStrings("a", view.editingId());
    try t.expectEqual(@as(win.LRESULT, 1), win.SendMessageW(view.list, win.LVM_GETITEMCOUNT, 0, 0));
    try t.expect(view.selectedIndex() == null and view.selection == null);

    try view.selectForEditing("", "");
    view.refresh();
    try t.expect(view.selectedIndex() == null and view.selection == null);
    try view.selectForEditing("", "item-1");
    snap.data.shared_items = &.{};
    view.refresh();
    try t.expect(view.selectedIndex() == null and view.selection == null);
    snap.data.shared_items = &.{.{ .id = "restored", .name = "Restored", .text = "body" }};
    view.refresh();
    try t.expectEqual(@as(?usize, 0), view.selectedIndex());
    try t.expectEqualStrings("restored", view.selection.?);
    try view.selectForEditing("", "");
    view.refresh();
    try t.expect(view.selectedIndex() == null and view.selection == null);
    try t.expectEqualStrings("b", snap.data.preferences.input_profile_id);
}

const NativeManagementReads = struct {
    text_messages: usize = 0,

    fn observe(window: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, _: usize, context: usize) callconv(.winapi) win.LRESULT {
        const count: *NativeManagementReads = @ptrFromInt(context);
        if (message == win.LVM_GETITEMTEXTW) {
            count.text_messages += 1;
        } else if (message == win.LVM_GETITEMW and lparam != 0) {
            const item: *const win.LVITEMW = @ptrFromInt(@as(usize, @bitCast(lparam)));
            if (item.mask & win.LVIF_TEXT != 0) count.text_messages += 1;
        }
        return win.DefSubclassProc(window, message, wparam, lparam);
    }
};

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
    var f: ManagementFixture = undefined;
    try f.initOpen(t.allocator, .{
        .profiles = &.{
            .{ .id = "link-a", .name = "同じ名前" },
            .{ .id = "link-A", .name = "同じ名前" },
            .{ .id = "third", .name = "別の配信者" },
        },
        .shared_items = &.{.{ .id = "moved", .name = "弾幕", .text = "本文", .slot = 1 }},
    }, true);
    defer f.deinit();
    const manager = &f.view;

    {
        const hook = win.SetWindowsHookExW(win.WH_CALLWNDPROC, @ptrCast(&CloseDuringBuild.observe), null, windows.core.GetCurrentThreadId()) orelse return error.TestBuildHook;
        defer _ = win.UnhookWindowsHookEx(hook);
        defer CloseDuringBuild.editor = null;
        try manager.dialog.openAt(manager.editorHost(), .move_item, f.snapshot.data.shared_items[0], "");
        try t.expect(CloseDuringBuild.editor != null);
        try t.expect(win.IsWindow(CloseDuringBuild.editor) == 0);
        try t.expect(manager.dialog.hwnd() == null and win.IsWindowEnabled(manager.window) != 0);
    }

    try manager.dialog.openAt(manager.editorHost(), .move_item, f.snapshot.data.shared_items[0], "");
    try t.expectEqual(@as(win.LRESULT, 3), win.SendMessageW(manager.dialog.openEditor().?.choiceHwnd(), win.CB_GETCOUNT, 0, 0));
    windows.setComboChoice(manager.dialog.openEditor().?.choiceHwnd(), 1);
    _ = try f.store.db.applyProfile(&f.snapshot, .{ .delete = "link-a" });
    try manager.dialog.save();
    try t.expect(manager.dialog.hwnd() == null);
    var saved = try f.store.readSnapshot();
    defer saved.deinit();
    const moved = try saved.data.itemsFor("link-A");
    try t.expectEqual(@as(usize, 1), moved.len);
    try t.expectEqualStrings("moved", moved[0].id);
    try t.expectEqual(@as(u8, 0), moved[0].slot);
    try t.expectEqual(@as(usize, 0), (try saved.data.itemsFor("third")).len);
    try t.expectEqual(@as(usize, 0), saved.data.shared_items.len);

    try manager.dialog.openAt(manager.editorHost(), .move_item, moved[0], "link-A");
    try t.expectEqual(@as(win.LRESULT, 2), win.SendMessageW(manager.dialog.openEditor().?.choiceHwnd(), win.CB_GETCOUNT, 0, 0));
    try t.expectEqual(@as(?usize, 0), windows.getComboChoice(manager.dialog.openEditor().?.choiceHwnd()));
    windows.setComboChoice(manager.dialog.openEditor().?.choiceHwnd(), 1);
    _ = try f.store.db.applyProfile(&f.snapshot, .{ .delete = "third" });
    try t.expectError(error.ProfileMissing, manager.dialog.save());
    try t.expect(manager.dialog.hwnd() != null);
    windows.setComboChoice(manager.dialog.openEditor().?.choiceHwnd(), 0);
    try manager.dialog.save();
    var returned = try f.store.readSnapshot();
    defer returned.deinit();
    try t.expectEqual(@as(usize, 1), returned.data.shared_items.len);
    try t.expectEqualStrings("moved", returned.data.shared_items[0].id);
    try t.expectEqual(@as(usize, 0), (try returned.data.itemsFor("link-A")).len);

    _ = try f.store.db.applyProfile(&f.snapshot, .{ .delete = "link-A" });
    try manager.dialog.openAt(manager.editorHost(), .move_item, f.snapshot.data.shared_items[0], "");
    try t.expectEqual(@as(?usize, null), windows.getComboChoice(manager.dialog.openEditor().?.choiceHwnd()));
    try t.expect(win.IsWindowEnabled(manager.dialog.openEditor().?.save_button) == 0);
}

const LinkFixture = struct {
    const Transition = enum { none, edit_choice, cancel, replace_with_error, changed_channel, changed_window, changed_owner };

    management: *Management,
    channel: []const u8 = "/@linked",
    transition: Transition = .none,
    lookups: usize = 0,
    verifies: usize = 0,
    back_calls: usize = 0,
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
            .edit_choice => windows.setComboChoice(self.management.dialog.openEditor().?.choiceHwnd(), 2),
            .cancel, .replace_with_error => {
                self.busy = true;
                _ = win.SendMessageW(self.management.dialog.hwnd(), win.WM_CLOSE, 0, 0);
                self.actions_disabled_while_waiting = win.IsWindowEnabled(self.management.item_buttons[0]) == 0;
                self.busy = false;
                if (change == .replace_with_error) {
                    const replacement = self.makeCandidate(.none);
                    self.management.dialog.openLinkWithCandidate(self.management.editorHost(), "", &replacement, true) catch |failure| {
                        self.replacement_error = failure;
                    };
                }
            },
            else => {},
        }
        const latest = self.makeCandidate(change);
        self.management.dialog.finishAsyncLinkSave(
            self.pending_editor,
            self.pending_generation,
            self.pending_target[0..self.pending_target_len],
            self.pending_name[0..self.pending_name_len],
            &latest,
        );
        // Mirror host `completeJob` post-completion `syncOperationButtons` once the worker is idle.
        if (self.management.dialog.hwnd() == null) self.management.updateActions();
    }

    fn port(self: *LinkFixture) host_bridge.HostPort {
        return .{ .context = self, .command_fn = dispatchCommand, .query_fn = dispatchQuery };
    }

    fn dispatchCommand(ctx: *anyopaque, cmd: host_bridge.HostCommand) void {
        const self: *LinkFixture = @ptrCast(@alignCast(ctx));
        switch (cmd) {
            .management_back => self.back_calls += 1,
            .management_start_channel_lookup => |lookup| {
                self.lookups += 1;
                const candidate = self.makeCandidate(.none);
                self.management.openResolvedLink(lookup.origin, &candidate, lookup.return_to_palette);
            },
            else => {},
        }
    }

    fn dispatchQuery(ctx: *anyopaque, q: host_bridge.HostQuery) bool {
        const self: *LinkFixture = @ptrCast(@alignCast(ctx));
        return switch (q) {
            .management_edit_allowed => !self.busy,
            .management_changed => blk: {
                self.changed_calls += 1;
                break :blk false;
            },
            .management_start_channel_verify => |verify| blk: {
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
    var f: ManagementFixture = undefined;
    try f.init(t.allocator, .{ .profiles = &.{
        .{ .id = "fan-a", .name = "same", .channel = "/@old" },
        .{ .id = "fan-A", .name = "same", .channel = "/@linked" },
    } }, false);
    defer f.deinit();
    const view = &f.view;
    var fixture: LinkFixture = .{ .management = view };
    view.shell.host_port = fixture.port();
    try view.open(&f.store.db, &f.snapshot);
    try view.selectForEditing("fan-a", "");

    view.linkFromPalette();
    try t.expectEqual(@as(?usize, 2), windows.getComboChoice(view.dialog.openEditor().?.choiceHwnd()));
    try t.expectEqualStrings("fan-a", view.editingId());
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowEnabled(view.window));
    view.dialog.cancel();
    try t.expect(view.dialog.hwnd() == null and win.IsWindowEnabled(view.window) != 0);

    fixture.channel = "/@fresh";
    const fresh = fixture.makeCandidate(.none);
    try view.dialog.openLinkWithCandidate(view.editorHost(), view.editingId(), &fresh, false);
    try t.expectEqual(@as(?usize, 1), windows.getComboChoice(view.dialog.openEditor().?.choiceHwnd()));
    fixture.transition = .edit_choice;
    try view.dialog.save();
    try t.expect(view.dialog.isSaving());
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowEnabled(view.dialog.openEditor().?.save_button));
    fixture.completeVerify();
    try t.expectEqualStrings("/@fresh", f.snapshot.data.findProfile("fan-a").?.channel);
    try t.expectEqualStrings("/@linked", f.snapshot.data.findProfile("fan-A").?.channel);
    try t.expect(view.dialog.hwnd() == null);

    for ([_]LinkFixture.Transition{ .changed_channel, .changed_window, .changed_owner }) |change| {
        view.linkFromPalette();
        fixture.transition = change;
        try view.dialog.save();
        fixture.completeVerify();
        try h.expectWindowTextContains(view.dialog.openEditor().?.status, "チャンネルが変わりました");
        try t.expect(view.dialog.hwnd() != null and win.IsWindowEnabled(view.window) == 0);
        try t.expect(win.IsWindowEnabled(view.dialog.openEditor().?.save_button) != 0);
        view.dialog.cancel();
    }

    for ([_]LinkFixture.Transition{ .cancel, .replace_with_error }) |change| {
        fixture.channel = "/@uncommitted";
        view.linkFromPalette();
        const prior = view.dialog.lifecycle.generation;
        fixture.transition = change;
        try view.dialog.save();
        fixture.completeVerify();
        if (change == .replace_with_error) {
            try t.expect(fixture.replacement_error == null);
            try t.expect(view.dialog.hwnd() != null and view.dialog.lifecycle.generation != prior and win.IsWindowEnabled(view.window) == 0);
            view.dialog.cancel();
        }
        try t.expect(view.dialog.hwnd() == null and win.IsWindowEnabled(view.window) != 0);
        try t.expect(fixture.actions_disabled_while_waiting);
        try t.expect(win.IsWindowEnabled(view.item_buttons[0]) != 0);
    }

    var stored = try f.store.readSnapshot();
    defer stored.deinit();
    try t.expectEqualStrings("/@fresh", stored.data.findProfile("fan-a").?.channel);
    try t.expectEqualStrings("/@linked", stored.data.findProfile("fan-A").?.channel);
    try t.expectEqual(@as(usize, 6), fixture.lookups);
    try t.expectEqual(@as(usize, 6), fixture.verifies);
}

test "desktop: management editor isolates its DPI/font from parent and main window closes on Escape" {
    var f: ManagementFixture = undefined;
    try f.initOpen(t.allocator, null, false);
    defer f.deinit();
    const view = &f.view;
    _ = win.ShowWindow(view.window, win.SW_SHOWNOACTIVATE);

    const parent_dpi = view.shell.dpi.value;
    const parent_font = view.shell.font.handle;
    try view.dialog.openAt(view.editorHost(), .add_item, null, view.editingId());
    try t.expect(view.dialog.hwnd() != null);
    try t.expect(view.dialog.openEditor().?.shell.font.handle != null);

    h.sendDpiChanged(view.dialog.hwnd(), 192, 520, 360);
    try t.expectEqual(@as(u32, 192), view.dialog.openEditor().?.shell.dpi.value);
    try t.expectEqual(parent_dpi, view.shell.dpi.value);
    try t.expect(view.dialog.openEditor().?.shell.font.handle != null and view.dialog.openEditor().?.shell.font.handle != parent_font);
    try t.expectEqual(parent_font, view.shell.font.handle);

    view.dialog.cancel();
    try t.expect(view.dialog.hwnd() == null);
    try t.expectEqual(windows.defaultButtonResult(@intFromEnum(Id.edit)), win.SendMessageW(view.window, win.DM_GETDEFID, 0, 0));
    var escape = h.keyDownMsg(view.list, win.VK_ESCAPE);
    try t.expect(view.filterMessageForRoot(view.window, &escape));
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowVisible(view.window));
}

test "desktop: management distinguishes alert notices, reveals slot warnings, and re-enables parent on editor cancel" {
    var f: ManagementFixture = undefined;
    try f.initOpen(t.allocator, .{ .shared_items = &.{.{ .id = "slot-owner", .name = "既存", .text = "本文", .slot = 1 }} }, false);
    defer f.deinit();
    const view = &f.view;
    _ = win.ShowWindow(view.window, win.SW_SHOWNOACTIVATE);

    view.setNotice("保存しました。");
    try t.expect(!view.notice_banner.isAlert());
    view.setAlertNotice("保存できませんでした。");
    try t.expect(view.notice_banner.isAlert());
    view.setNotice("");
    try t.expect(!view.notice_banner.isAlert());

    try view.dialog.openAt(view.editorHost(), .add_item, null, view.editingId());
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowEnabled(view.window));
    const open_ed = view.dialog.openEditor().?;
    try t.expect(open_ed.status != null);
    try t.expectEqual(@as(win.LONG, 0), win.GetWindowLongW(open_ed.status, win.GWL_STYLE) & win.WS_VISIBLE);
    windows.setComboChoice(open_ed.choiceHwnd(), 1);
    view.dialog.updateChoice();
    try t.expect((win.GetWindowLongW(open_ed.status, win.GWL_STYLE) & win.WS_VISIBLE) != 0);
    var rect: win.RECT = undefined;
    try t.expect(win.GetWindowRect(open_ed.status, &rect) != 0);
    try t.expect(rect.bottom - rect.top > 10);
    windows.setComboChoice(open_ed.choiceHwnd(), 0);
    view.dialog.updateChoice();
    try t.expectEqual(@as(win.LONG, 0), win.GetWindowLongW(open_ed.status, win.GWL_STYLE) & win.WS_VISIBLE);
    view.dialog.cancel();
    try t.expect(view.dialog.hwnd() == null);
    try t.expect(win.IsWindowEnabled(view.window) != 0);
    try t.expect(view.parent_restore == null);
}

test "desktop: management updates scope_choices IDs when profile names stay unchanged" {
    var f: ManagementFixture = undefined;
    try f.initOpen(t.allocator, .{ .profiles = &.{.{ .id = "profile-v1", .name = "同名配信者" }} }, false);
    defer f.deinit();
    const view = &f.view;

    const next = try f.store.reseed(.{ .profiles = &.{.{ .id = "profile-v2", .name = "同名配信者" }} });
    f.snapshot.deinit();
    f.snapshot = next;
    view.refresh();

    windows.setComboChoice(view.scope, 1);
    try view.selectScope();
    try t.expectEqualStrings("profile-v2", view.editingId());
}

test "desktop: clearing parent_restore restores non-error color on normal notices and preserves alert color" {
    var f: ManagementFixture = undefined;
    try f.initOpen(t.allocator, null, false);
    defer f.deinit();
    const view = &f.view;

    view.setNotice("通常通知");
    try t.expect(!view.notice_banner.isAlert());
    view.parent_restore = .{ .parent = view.window, .generation = view.dialog.lifecycle.generation };
    view.updateParentRestoreNotice();
    try t.expect(view.notice_banner.isAlert());
    try t.expect(view.retryParentRestore());
    try t.expect(!view.notice_banner.isAlert());

    view.setAlertNotice("エラー通知");
    try t.expect(view.notice_banner.isAlert());
    view.parent_restore = .{ .parent = view.window, .generation = view.dialog.lifecycle.generation };
    view.updateParentRestoreNotice();
    try t.expect(view.notice_banner.isAlert());
    try t.expect(view.retryParentRestore());
    try t.expect(view.notice_banner.isAlert());
}

test "desktop: Escape while scope ComboBox is dropped down does not close management window" {
    var f: ManagementFixture = undefined;
    try f.initOpen(t.allocator, .{ .profiles = &.{.{ .id = "p1", .name = "配信者1" }} }, false);
    defer f.deinit();
    const view = &f.view;
    _ = win.ShowWindow(view.window, win.SW_SHOWNOACTIVATE);

    _ = win.SetFocus(view.scope);
    _ = win.SendMessageW(view.scope, win.CB_SHOWDROPDOWN, 1, 0);
    var escape = h.keyDownMsg(view.scope, win.VK_ESCAPE);
    try t.expect(win.SendMessageW(view.scope, win.CB_GETDROPPEDSTATE, 0, 0) != 0);
    try t.expect(!view.filterMessageForRoot(view.window, &escape));
    try t.expect(win.IsWindowVisible(view.window) != 0);
    _ = win.SendMessageW(view.scope, win.CB_SHOWDROPDOWN, 0, 0);
    try t.expect(view.filterMessageForRoot(view.window, &escape));
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowVisible(view.window));
}

test "desktop: editor save closes dialog and notifies host after committing item" {
    var f: ManagementFixture = undefined;
    try f.initOpen(t.allocator, .{ .profiles = &.{.{ .id = "p1", .name = "配信者1" }} }, true);
    defer f.deinit();
    const view = &f.view;
    try view.selectForEditing("p1", "");
    try view.dialog.openAt(view.editorHost(), .add_item, null, "p1");
    windows.setText(view.dialog.openEditor().?.nameHwnd(), "新規弾幕");
    windows.setText(view.dialog.openEditor().?.textHwnd(), "テスト本文");
    try view.dialog.save();
    try t.expect(view.dialog.hwnd() == null);
    try t.expectEqual(@as(usize, 1), f.sink.changed_count);
    try t.expectEqualStrings("p1", view.editingId());
    try t.expectEqual(@as(usize, 1), (try f.snapshot.data.itemsFor("p1")).len);
}

test "desktop: cancelling link_profile during save returns immediately and discards stale completion" {
    var f: ManagementFixture = undefined;
    try f.init(t.allocator, .{ .profiles = &.{.{ .id = "p1", .name = "配信者1" }} }, false);
    defer f.deinit();
    const view = &f.view;
    var fixture: LinkFixture = .{ .management = view, .channel = "/@caster" };
    view.shell.host_port = fixture.port();
    try view.open(&f.store.db, &f.snapshot);
    view.linkFromPalette();
    try t.expect(view.dialog.hwnd() != null);
    try t.expect(view.dialog.openEditorConst().?.return_to_palette);
    try view.dialog.save();
    try t.expect(view.dialog.isSaving());
    // V33 17C: clicking Cancel during async verify immediately exits `.saving` and returns to Palette.
    view.dialog.cancel();
    try t.expect(view.dialog.hwnd() == null);
    try t.expect(!view.isEditing());
    try t.expectEqual(@as(usize, 1), fixture.back_calls);
    // Late stale completion from the cancelled verify request must be a pure no-op.
    view.dialog.finishAsyncLinkSave(
        fixture.pending_editor,
        fixture.pending_generation,
        fixture.pending_target[0..fixture.pending_target_len],
        fixture.pending_name[0..fixture.pending_name_len],
        error.ChannelLookupStale,
    );
    try t.expect(view.dialog.hwnd() == null);
    try t.expect(!view.isEditing());
    try t.expectEqual(@as(usize, 1), fixture.back_calls);
}

test "desktop: external WM_NCDESTROY on management editor unlocks parent, clears saving deadlock, and releases shell/arena" {
    var f: ManagementFixture = undefined;
    try f.initOpen(t.allocator, null, true);
    defer f.deinit();
    const view = &f.view;
    try view.dialog.openAt(view.editorHost(), .add_item, null, "");
    const editor_hwnd = view.dialog.hwnd() orelse return error.MissingEditorWindow;
    try t.expect(win.IsWindowEnabled(view.window) == 0);
    try t.expect(view.dialog.isActive());
    // Destroy the editor window directly (bypassing Editor.close()) and verify WM_NCDESTROY cleans up.
    _ = win.DestroyWindow(editor_hwnd);
    try t.expect(view.dialog.hwnd() == null);
    try t.expect(!view.dialog.isActive());
    try t.expect(!view.isEditing());
    try t.expect(win.IsWindowEnabled(view.window) != 0);

    // Plan V37 21A-2: external WM_NCDESTROY during async link_profile `.saving` must NOT deadlock `isEditing()`.
    var fixture: LinkFixture = .{ .management = view, .channel = "/@destroyed-mid-save" };
    view.shell.host_port = fixture.port();
    view.linkFromPalette();
    const link_hwnd = view.dialog.hwnd() orelse return error.MissingEditorWindow;
    const link_gen = view.dialog.lifecycle.generation;
    try view.dialog.save();
    try t.expect(view.dialog.isSaving());
    try t.expect(view.isEditing());
    _ = win.DestroyWindow(link_hwnd);
    try t.expect(view.dialog.hwnd() == null);
    try t.expect(!view.dialog.isSaving());
    try t.expect(!view.dialog.isActive());
    try t.expect(!view.isEditing());
    try t.expect(view.dialog.lifecycle.generation != link_gen);
    try t.expect(win.IsWindowEnabled(view.window) != 0);
    // Late finishAsyncLinkSave must be a pure no-op and add no profiles.
    const profiles_before = f.snapshot.data.profiles.len;
    const late_candidate = fixture.makeCandidate(.none);
    view.dialog.finishAsyncLinkSave(
        fixture.pending_editor,
        fixture.pending_generation,
        fixture.pending_target[0..fixture.pending_target_len],
        fixture.pending_name[0..fixture.pending_name_len],
        &late_candidate,
    );
    try t.expectEqual(profiles_before, f.snapshot.data.profiles.len);
    try t.expect(!view.isEditing());
    view.shell.host_port = f.sink.hostPort();

    // Destroy the management window directly (bypassing Management.close()) and verify WM_NCDESTROY cleans up & allows reopen.
    const mgmt_hwnd = view.window orelse return error.MissingManagementWindow;
    try t.expect(view.shell.font.handle != null);
    _ = win.DestroyWindow(mgmt_hwnd);
    try t.expect(view.window == null);
    try t.expect(view.shell.font.handle == null);
    try t.expect(view.displayed_lease == null);
    try view.open(&f.store.db, &f.snapshot);
    try t.expect(view.window != null and win.IsWindow(view.window) != 0);
}
