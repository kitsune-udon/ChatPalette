const std = @import("std");
const storage = @import("storage");
const windows = @import("desktop_win");
const host_bridge = @import("host_bridge.zig");
const test_support = @import("test_support.zig");
const layout_ui = @import("layout.zig");
const management = @import("management.zig");
const Management = management.Management;
const Id = management.Id;
const ChannelRequest = management.ChannelRequest;
const savedViewWarning = management.savedViewWarning;
const confirmationName = management.confirmationName;
const lowerButtonWidthsUnits = management.lowerButtonWidthsUnits;
const pointerParam = management.pointerParam;
const parent_restore_notice = management.parent_restore_notice;
const win = windows.api;
const wide = windows.wide;

test "desktop: management retries restoring the original disabled parent without repeating its saved edit" {
    try @import("test_mode.zig").requireDesktop();
    const Probe = struct {
        block: bool = true,
        enable_attempts: usize = 0,

        fn observe(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, _: win.UINT_PTR, context: win.DWORD_PTR) callconv(.winapi) win.LRESULT {
            const self: *@This() = @ptrFromInt(context);
            if (message == win.WM_ENABLE and wparam != 0) {
                self.enable_attempts += 1;
                if (self.block) _ = win.EnableWindow(hwnd, 0);
            }
            return windows.DefSubclassProc(hwnd, message, wparam, lparam);
        }
    };
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    const home = try dir.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(home);
    const path = try std.fs.path.join(t.allocator, &.{ home, "settings.db" });
    defer t.allocator.free(path);
    var db = try storage.Store.openForTest(t.allocator, path);
    defer db.close();
    try db.save(.{ .shared_items = &.{.{ .id = "saved-id", .name = "通知試験", .text = "最初の本文" }} });
    var snapshot = try db.load(t.allocator);
    defer snapshot.deinit();
    var history = storage.LibraryHistory.init(t.allocator);
    defer history.deinit();
    const other = win.CreateWindowExW(0, wide("STATIC"), wide(""), win.WS_DISABLED, 0, 0, 1, 1, null, null, win.GetModuleHandleW(null), null) orelse
        return error.TestOtherManagementParent;
    defer _ = win.DestroyWindow(other);
    var sink: test_support.TestSink = .{ .changed_result = false };
    var view: Management = .{ .host_sink = sink.managementSink() };
    try view.open(null, &db, &snapshot, &history);
    defer view.close();
    var probe: Probe = .{};
    try t.expect(windows.SetWindowSubclass(view.window, Probe.observe, 81, @intFromPtr(&probe)) != 0);
    defer _ = windows.RemoveWindowSubclass(view.window, Probe.observe, 81);

    try view.dialog.openAt(view.editorHost(), .edit_item, snapshot.data.shared_items[0], "");
    const closed_editor = view.dialog.window;
    windows.setText(view.dialog.text, "確定した本文");
    try view.dialog.save();
    try t.expect(closed_editor != null and win.IsWindow(closed_editor) == 0 and !view.isEditing());
    try t.expect(view.parent_restore != null and win.IsWindowEnabled(view.window) == 0);
    try t.expectEqual(@as(usize, 1), probe.enable_attempts);
    const failed_notice = try windows.text(view.notice, t.allocator);
    defer t.allocator.free(failed_notice);
    try t.expectEqualStrings("通知：保存しました。\r\n" ++ parent_restore_notice, failed_notice);

    view.show();
    try t.expect(view.parent_restore != null and win.IsWindowEnabled(view.window) == 0);
    try t.expectEqual(@as(usize, 2), probe.enable_attempts);
    probe.block = false;
    view.show();
    try t.expect(view.parent_restore == null and win.IsWindowEnabled(view.window) != 0);
    try t.expectEqual(@as(usize, 3), probe.enable_attempts);
    const restored_notice = try windows.text(view.notice, t.allocator);
    defer t.allocator.free(restored_notice);
    try t.expectEqualStrings("通知：保存しました。", restored_notice);
    var saved = try db.load(t.allocator);
    defer saved.deinit();
    try t.expectEqualStrings("確定した本文", saved.data.shared_items[0].text);
    try t.expectEqual(@as(usize, 1), history.length);
    try t.expect(win.IsWindowEnabled(other) == 0);

    _ = win.EnableWindow(view.window, 0);
    try view.dialog.openAt(view.editorHost(), .edit_item, saved.data.shared_items[0], "");
    view.dialog.cancel();
    try t.expect(view.parent_restore == null and win.IsWindowEnabled(view.window) == 0);
    try t.expectEqual(@as(usize, 3), probe.enable_attempts);
}

test "desktop: management notice wraps scrolls and supports selecting its complete text" {
    try @import("test_mode.zig").requireDesktop();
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
            return windows.DefSubclassProc(hwnd, message, wparam, lparam);
        }

        fn checkLayout(view: *Management, width: i32, height: i32) !i32 {
            const expect = std.testing.expect;
            const dpi = view.shell.dpi;
            var outer = win.RECT{ .left = 0, .top = 0, .right = dpi.pixels(width), .bottom = dpi.pixels(height) };
            const style: u32 = @bitCast(win.GetWindowLongW(view.window, win.GWL_STYLE));
            const frame = style & ~@as(u32, win.WS_VSCROLL | win.WS_HSCROLL);
            const ext_style: u32 = @bitCast(win.GetWindowLongW(view.window, win.GWL_EXSTYLE));
            try expect(win.AdjustWindowRectExForDpi(&outer, frame, 0, ext_style, dpi.value) != 0);
            try expect(win.SetWindowPos(view.window, null, 0, 0, outer.right - outer.left, outer.bottom - outer.top, win.SWP_NOMOVE | win.SWP_NOZORDER | win.SWP_NOACTIVATE) != 0);
            view.resize();
            var notice: win.RECT = undefined;
            var back: win.RECT = undefined;
            var list: win.RECT = undefined;
            try expect(win.GetWindowRect(view.notice, &notice) != 0 and win.GetWindowRect(view.back, &back) != 0 and win.GetWindowRect(view.list, &list) != 0);
            try expect(notice.left == list.left and notice.right == list.right);
            try expect(notice.bottom - notice.top >= dpi.pixels(44) and notice.bottom <= back.top);
            try expect(win.SendMessageW(view.list, windows.LVM_GETCOUNTPERPAGE, 0, 0) >= 1);
            return notice.right - notice.left;
        }
    };
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    const home = try dir.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(home);
    const path = try std.fs.path.join(t.allocator, &.{ home, "settings.db" });
    defer t.allocator.free(path);
    var db = try storage.Store.openForTest(t.allocator, path);
    defer db.close();
    try db.save(.{ .shared_items = &.{.{ .id = "notice-row", .name = "弾幕", .text = "本文" }} });
    var snapshot = try db.load(t.allocator);
    defer snapshot.deinit();
    var history = storage.LibraryHistory.init(t.allocator);
    defer history.deinit();
    var view: Management = .{};
    defer view.close();
    try view.open(null, &db, &snapshot, &history);
    _ = win.ShowWindow(view.window, win.SW_SHOWNOACTIVATE);
    try t.expect(win.IsWindowVisible(view.notice) == 0 and win.GetWindowTextLengthW(view.notice) == 0);
    try t.expect(win.GetNextDlgTabItem(view.window, view.back, 1) != view.notice);
    const style: u32 = @bitCast(win.GetWindowLongW(view.notice, win.GWL_STYLE));
    const notice_styles: u32 = win.ES_MULTILINE | win.ES_READONLY | win.WS_TABSTOP;
    try t.expect(style & notice_styles == notice_styles);
    try t.expect(style & @as(u32, win.WS_HSCROLL | win.ES_AUTOHSCROLL) == 0);

    view.setNotice(savedViewWarning(true, false).?);
    const saved_text = try windows.text(view.notice, t.allocator);
    defer t.allocator.free(saved_text);
    try t.expectEqualStrings("通知：保存済みです。管理画面を更新できませんでした。管理画面を開き直してください。", saved_text);
    view.showError(error.ItemMissing);
    const rejected = try windows.text(view.notice, t.allocator);
    defer t.allocator.free(rejected);
    try t.expectEqualStrings("通知：対象が見つかりません。選び直してください。", rejected);

    const long_notice =
        "保存済みです。\r\n管理一覧を更新できませんでした。\r\nパレットは更新済みです。\r\n" ++
        "選び直してから操作を続けてください。\r\n画面を閉じても確定済みのデータは残ります。\r\n" ++
        "本文はこの編集欄から確認できます。\r\nコピーする範囲を選択できます。\r\n末尾の確認";
    view.setNotice(long_notice);
    try t.expect(win.IsWindowVisible(view.notice) != 0);
    try t.expectEqual(view.notice, win.GetNextDlgTabItem(view.window, view.back, 1));
    try t.expectEqual(view.back, win.GetNextDlgTabItem(view.window, view.notice, 0));
    try t.expectEqual(view.support, win.GetNextDlgTabItem(view.window, view.back, 0));
    const narrow = try Probe.checkLayout(&view, 360, 520);
    const wide_width = try Probe.checkLayout(&view, 760, 660);
    try t.expect(wide_width > narrow);
    try t.expectEqual(narrow, try Probe.checkLayout(&view, 360, 520));
    const first_line = win.SendMessageW(view.notice, win.EM_GETFIRSTVISIBLELINE, 0, 0);
    try t.expect(win.SendMessageW(view.notice, win.EM_GETLINECOUNT, 0, 0) >= 8);
    try t.expect(win.GetWindowLongW(view.notice, win.GWL_STYLE) & win.WS_VSCROLL != 0);
    _ = win.SendMessageW(view.notice, win.WM_VSCROLL, win.SB_BOTTOM, 0);
    try t.expect(win.SendMessageW(view.notice, win.EM_GETFIRSTVISIBLELINE, 0, 0) > first_line);
    const shown = try windows.text(view.notice, t.allocator);
    defer t.allocator.free(shown);
    try t.expectEqualStrings("通知：" ++ long_notice, shown);

    const text_length: win.DWORD = @intCast(win.GetWindowTextLengthW(view.notice));
    const match_length: win.DWORD = @intCast(wide("末尾の確認").len);
    const selection_start = text_length - match_length;
    var copy: Probe = .{};
    try t.expect(windows.SetWindowSubclass(view.notice, Probe.observeCopy, 67, @intFromPtr(&copy)) != 0);
    defer _ = windows.RemoveWindowSubclass(view.notice, Probe.observeCopy, 67);
    _ = win.SendMessageW(view.notice, win.EM_SETSEL, selection_start, -1);
    _ = win.SendMessageW(view.notice, win.WM_COPY, 0, 0);
    try t.expect(copy.copied);
    try t.expectEqual(text_length, copy.last);
    try t.expectEqual(selection_start, copy.first);

    view.setNotice("");
    try t.expect(win.IsWindowVisible(view.notice) == 0 and win.GetWindowTextLengthW(view.notice) == 0);
    try t.expect(win.GetNextDlgTabItem(view.window, view.back, 1) != view.notice);
}

test "desktop: native owner-data rows stay published until explicit refresh" {
    try @import("test_mode.zig").requireDesktop();
    const testing = std.testing;
    const heap = testing.allocator;
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const home = try directory.dir.realpathAlloc(heap, ".");
    defer heap.free(home);
    const path = try std.fs.path.join(heap, &.{ home, "settings.db" });
    defer heap.free(path);
    var db = try storage.Store.openForTest(heap, path);
    defer db.close();
    try db.save(.{ .shared_items = &.{.{ .id = "alpha", .name = "Alpha 日本語", .text = "first", .slot = 1 }} });
    var snapshot = try db.load(heap);
    defer snapshot.deinit();
    var history = storage.LibraryHistory.init(heap);
    defer history.deinit();
    var sink: test_support.TestSink = .{ .changed_result = false };
    var view: Management = .{ .host_sink = sink.managementSink() };
    try view.open(null, &db, &snapshot, &history);
    defer view.close();
    try testing.expect(win.IsWindowVisible(view.window) == 0);
    const first = (view.published_list orelse return error.ManagementListWasNotPublished).retain();
    defer first.release();
    var buffer: [64]u16 = undefined;
    try testing.expectEqualSlices(u16, wide("Alpha 日本語"), try readTestCell(view.list, 0, &buffer));
    try testing.expectEqualSlices(u16, wide("first"), try readTestCell(view.list, 1, &buffer));
    try testing.expectEqualSlices(u16, wide("Ctrl+Alt+3"), try readTestCell(view.list, 2, &buffer));
    _ = try history.item(&db, &snapshot, "", .{ .edit = .{ .id = "alpha", .values = .{ .name = "Changed", .text = "replacement", .slot = 1 } } });
    snapshot.data.preferences.shortcut_keys[@intFromEnum(storage.Action.shared1)] = "^+F12";
    try testing.expectEqualStrings("replacement", snapshot.data.shared_items[0].text);
    try testing.expectEqualSlices(u16, wide("Alpha 日本語"), try readTestCell(view.list, 0, &buffer));
    try testing.expectEqualSlices(u16, wide("first"), try readTestCell(view.list, 1, &buffer));
    try testing.expectEqualSlices(u16, wide("Ctrl+Alt+3"), try readTestCell(view.list, 2, &buffer));
    try testing.expectEqual(@as(i32, 0), findTestText(view.list, wide("Alpha 日本語")));
    try testing.expectEqual(@as(i32, -1), findTestText(view.list, wide("Changed")));
    {
        if (windows.SetWindowSubclass(view.list, refuseTestListCount, 2, 0) == 0) return error.CannotSetNativeRenderFault;
        defer _ = windows.RemoveWindowSubclass(view.list, refuseTestListCount, 2);
        view.refresh();
        try testing.expect(view.list_update_failed);
        try testing.expect(view.published_list.? == first);
        try testing.expect(win.IsWindowEnabled(view.item_buttons[0]) == 0);
        try testing.expectEqualSlices(u16, wide("first"), try readTestCell(view.list, 1, &buffer));
    }
    view.refresh();
    const second = view.published_list orelse return error.ManagementListWasNotPublished;
    try testing.expect(second != first and !view.list_update_failed);
    try testing.expect(win.IsWindowEnabled(view.item_buttons[0]) != 0);
    try testing.expectEqualSlices(u16, wide("Changed"), try readTestCell(view.list, 0, &buffer));
    try testing.expectEqualSlices(u16, wide("replacement"), try readTestCell(view.list, 1, &buffer));
    try testing.expectEqualSlices(u16, wide("Ctrl+Shift+F12"), try readTestCell(view.list, 2, &buffer));
    try testing.expectEqual(@as(i32, 0), findTestText(view.list, wide("Changed")));
    try testing.expectEqual(@as(i32, -1), findTestText(view.list, wide("Alpha 日本語")));
    try testing.expectEqualStrings("alpha", snapshot.data.shared_items[0].id);
    try testing.expectEqualStrings("alpha", second.rows.at(0).id);
    try testing.expectEqualStrings("Alpha 日本語", first.rows.at(0).name);
    try testing.expectEqualStrings("first", first.rows.at(0).text);
    try testing.expectEqualStrings("Ctrl+Alt+3", first.slotLabel(1));
    view.refresh();
    try testing.expect(view.published_list.? == second);
}

fn refuseTestListCount(window: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, _: usize, _: usize) callconv(.winapi) win.LRESULT {
    if (message == windows.LVM_SETITEMCOUNT) return 0;
    return windows.DefSubclassProc(window, message, wparam, lparam);
}

fn findTestText(list: win.HWND, query: [:0]const u16) i32 {
    var request = std.mem.zeroes(windows.LVFINDINFOW);
    request.flags = windows.LVFI_STRING;
    request.psz = query.ptr;
    return @truncate(win.SendMessageW(list, windows.LVM_FINDITEMW, std.math.maxInt(win.WPARAM), pointerParam(&request)));
}

fn readTestCell(list: win.HWND, column: c_int, buffer: []u16) ![]const u16 {
    @memset(buffer, 0xa5a5);
    var cell = std.mem.zeroes(windows.LVITEMW);
    cell.mask = windows.LVIF_TEXT;
    cell.iItem = 0;
    cell.iSubItem = column;
    cell.pszText = buffer.ptr;
    cell.cchTextMax = @intCast(buffer.len);
    if (win.SendMessageW(list, windows.LVM_GETITEMW, 0, pointerParam(&cell)) == 0) return error.CannotReadVirtualCell;
    const end = std.mem.indexOfScalar(u16, buffer, 0) orelse return error.UnterminatedVirtualCell;
    return buffer[0..end];
}

test "desktop: native owner-data ListView searches support the legacy text flags" {
    try @import("test_mode.zig").requireDesktop();
    const testing = std.testing;
    const heap = testing.allocator;
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const home = try directory.dir.realpathAlloc(heap, ".");
    defer heap.free(home);
    const path = try std.fs.path.join(heap, &.{ home, "settings.db" });
    defer heap.free(path);
    var db = try storage.Store.openForTest(heap, path);
    defer db.close();
    try db.save(.{ .shared_items = &.{
        .{ .id = "alpha", .name = "Alpha 日本語", .text = "first" },
        .{ .id = "beta", .name = "Beta", .text = "second" },
        .{ .id = "gamma", .name = "Gamma", .text = "third" },
    } });
    var snapshot = try db.load(heap);
    defer snapshot.deinit();
    var history = storage.LibraryHistory.init(heap);
    defer history.deinit();
    var sink: test_support.TestSink = .{ .changed_result = false };
    var view: Management = .{ .host_sink = sink.managementSink() };
    try view.open(null, &db, &snapshot, &history);
    defer view.close();
    try testing.expect(win.GetWindowLongW(view.list, win.GWL_STYLE) & windows.LVS_OWNERDATA != 0);

    const searches = [_]struct {
        query: [:0]const u16,
        after: i32,
        flags: u32,
        expected: i32,
    }{
        .{ .query = wide("BETA"), .after = -1, .flags = windows.LVFI_STRING, .expected = 1 },
        .{ .query = wide("Al"), .after = -1, .flags = windows.LVFI_PARTIAL, .expected = 0 },
        .{ .query = wide("Al"), .after = 1, .flags = windows.LVFI_PARTIAL, .expected = -1 },
        .{ .query = wide("Al"), .after = 1, .flags = windows.LVFI_PARTIAL | windows.LVFI_WRAP, .expected = 0 },
        .{ .query = wide("et"), .after = -1, .flags = windows.LVFI_SUBSTRING, .expected = -1 },
        .{ .query = wide("Be"), .after = -1, .flags = windows.LVFI_SUBSTRING, .expected = 1 },
        .{ .query = wide("missing"), .after = -1, .flags = windows.LVFI_STRING, .expected = -1 },
        .{ .query = wide("ALPHA 日本語"), .after = -1, .flags = windows.LVFI_STRING, .expected = 0 },
        .{ .query = wide("BETA"), .after = 1, .flags = windows.LVFI_WRAP, .expected = 1 },
    };
    var expected: [searches.len]i32 = undefined;
    var observed: [searches.len]i32 = undefined;
    for (searches, &expected, &observed) |search, *want, *actual| {
        var request = std.mem.zeroes(windows.LVFINDINFOW);
        request.flags = search.flags;
        request.psz = search.query.ptr;
        actual.* = @truncate(win.SendMessageW(view.list, windows.LVM_FINDITEMW, @bitCast(@as(isize, search.after)), pointerParam(&request)));
        want.* = search.expected;
    }
    try testing.expectEqualSlices(i32, &expected, &observed);

    // Exercise native notification fields that the control normally supplies,
    // plus rejection of non-text and incomplete requests.
    var notification = std.mem.zeroes(windows.NMLVFINDITEMW);
    notification.hdr.hwndFrom = view.list;
    notification.hdr.code = @bitCast(@as(i32, -179));
    notification.iStart = -1;
    notification.lvfi.psz = wide("BETA").ptr;
    notification.lvfi.flags = 0;
    try testing.expectEqual(@as(win.LRESULT, 1), win.SendMessageW(view.window, win.WM_NOTIFY, 0, pointerParam(&notification)));
    for ([_]u32{ windows.LVFI_PARAM, windows.LVFI_NEARESTXY }) |non_text| {
        notification.lvfi.flags = @as(u32, windows.LVFI_STRING) | non_text;
        try testing.expectEqual(@as(win.LRESULT, -1), win.SendMessageW(view.window, win.WM_NOTIFY, 0, pointerParam(&notification)));
    }
    notification.lvfi.flags = windows.LVFI_STRING;
    notification.lvfi.psz = null;
    try testing.expectEqual(@as(win.LRESULT, -1), win.SendMessageW(view.window, win.WM_NOTIFY, 0, pointerParam(&notification)));

    // The callback terminates inside the supplied capacity for empty and
    // out-of-range cells, and leaves both guards untouched.
    var display = std.mem.zeroes(windows.NMLVDISPINFOW);
    display.hdr.hwndFrom = view.list;
    display.hdr.code = @bitCast(@as(i32, -177));
    display.item.mask = windows.LVIF_TEXT;
    const name = wide("Alpha 日本語");
    for ([_]usize{ 1, 2, 8 }) |capacity| {
        var guarded: [10]u16 = @splat(0xa5a5);
        display.item.pszText = guarded[1..].ptr;
        display.item.cchTextMax = @intCast(capacity);
        _ = win.SendMessageW(view.window, win.WM_NOTIFY, 0, pointerParam(&display));
        try testing.expectEqual(@as(u16, 0xa5a5), guarded[0]);
        try testing.expectEqual(@as(u16, 0xa5a5), guarded[capacity + 1]);
        try testing.expectEqual(@as(u16, 0), guarded[capacity]);
        try testing.expectEqualSlices(u16, name[0 .. capacity - 1], guarded[1..capacity]);
    }
    var output = [_]u16{ 0xa5a5, 0xa5a5, 0xa5a5 };
    display.item.pszText = output[1..].ptr;
    display.item.cchTextMax = 1;
    display.item.iItem = @intCast(snapshot.data.shared_items.len);
    _ = win.SendMessageW(view.window, win.WM_NOTIFY, 0, pointerParam(&display));
    try testing.expectEqualSlices(u16, &.{ 0xa5a5, 0, 0xa5a5 }, &output);

    view.show();
    var state = std.mem.zeroes(windows.LVITEMW);
    state.stateMask = windows.LVIS_SELECTED | windows.LVIS_FOCUSED;
    state.state = state.stateMask;
    _ = win.SendMessageW(view.list, windows.LVM_SETITEMSTATE, 0, pointerParam(&state));
    _ = win.SetFocus(view.list);
    _ = win.SendMessageW(view.list, win.WM_CHAR, 'b', 1);
    try testing.expectEqual(@as(?usize, 1), view.selectedIndex());
    try testing.expectEqualStrings("beta", view.selection orelse return error.NativeSearchDidNotUpdateIdentity);

    snapshot.data.shared_items = &.{};
    view.refresh();
    var empty_find = std.mem.zeroes(windows.LVFINDINFOW);
    empty_find.flags = windows.LVFI_PARTIAL | windows.LVFI_WRAP;
    empty_find.psz = wide("A").ptr;
    const empty_result: i32 = @truncate(win.SendMessageW(view.list, windows.LVM_FINDITEMW, std.math.maxInt(win.WPARAM), pointerParam(&empty_find)));
    try testing.expectEqual(@as(i32, -1), empty_result);
    try testing.expectEqual(@as(win.LRESULT, 0), win.SendMessageW(view.list, windows.LVM_GETITEMCOUNT, 0, 0));
    try testing.expectEqual(@as(?usize, null), view.selectedIndex());
}

test "desktop: management creates its controls before publishing the first selected row once" {
    try @import("test_mode.zig").requireDesktop();
    const t = std.testing;
    const Counter = struct {
        fn count(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, _: win.UINT_PTR, context: win.DWORD_PTR) callconv(.winapi) win.LRESULT {
            const calls: *usize = @ptrFromInt(context);
            if (message == windows.LVM_SETITEMCOUNT) calls.* += 1;
            return windows.DefSubclassProc(hwnd, message, wparam, lparam);
        }
    };
    var directory = t.tmpDir(.{});
    defer directory.cleanup();
    const root = try directory.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(root);
    const path = try std.fs.path.join(t.allocator, &.{ root, "settings.db" });
    defer t.allocator.free(path);
    var store = try storage.Store.openForTest(t.allocator, path);
    defer store.close();
    try store.save(.{ .shared_items = &.{.{ .id = "first", .name = "最初", .text = "本文", .slot = 0 }} });
    var snapshot = try store.load(t.allocator);
    defer snapshot.deinit();
    var history = storage.LibraryHistory.init(t.allocator);
    defer history.deinit();
    var sink: test_support.TestSink = .{ .changed_result = false };
    var view: Management = .{ .host_sink = sink.managementSink() };
    defer view.close();
    try view.create(null, &store, &snapshot, &history);
    try t.expect(!view.refreshing and view.published_list == null);
    try t.expectEqual(@as(win.LRESULT, 0), win.SendMessageW(view.list, windows.LVM_GETITEMCOUNT, 0, 0));
    try view.selectForEditing("", "first");
    var calls: usize = 0;
    try t.expect(windows.SetWindowSubclass(view.list, Counter.count, 1, @intFromPtr(&calls)) != 0);
    defer _ = windows.RemoveWindowSubclass(view.list, Counter.count, 1);
    view.show();
    try t.expectEqual(@as(usize, 1), calls);
    try t.expectEqual(@as(?usize, 0), view.selectedIndex());
    const edit = win.GetDlgItem(view.window, @intFromEnum(Id.edit)) orelse return error.TestManagementEditMissing;
    try t.expectEqual(true, win.IsWindowEnabled(edit) != 0);
}

test "desktop: management stores list changes, restores selection by ID, and keeps the input profile separate" {
    try @import("test_mode.zig").requireDesktop();
    const testing = std.testing;
    const heap = testing.allocator;
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const home = try directory.dir.realpathAlloc(heap, ".");
    defer heap.free(home);
    const path = try std.fs.path.join(heap, &.{ home, "settings.db" });
    defer heap.free(path);
    var db = try storage.Store.openForTest(heap, path);
    defer db.close();
    try db.save(.{
        .preferences = .{ .input_profile_id = "b" },
        .profiles = &.{
            .{ .id = "a", .name = "編集対象" },
            .{ .id = "b", .name = "入力対象" },
        },
        .shared_items = &.{
            .{ .id = "first", .name = "第一👏", .text = "本文" },
            .{ .id = "second", .name = "第二", .text = "body" },
        },
    });
    var snap = try db.load(heap);
    defer snap.deinit();
    var history = storage.LibraryHistory.init(heap);
    defer history.deinit();
    var sink: test_support.TestSink = .{ .changed_result = false };
    var view: Management = .{ .host_sink = sink.managementSink() };
    try view.open(null, &db, &snap, &history);
    defer view.close();
    try testing.expectEqual(@as(win.LRESULT, 2), win.SendMessageW(view.list, windows.LVM_GETITEMCOUNT, 0, 0));

    var stored = std.mem.zeroes(windows.LVITEMW);
    stored.stateMask = windows.LVIS_SELECTED;
    stored.state = windows.LVIS_SELECTED;
    _ = win.SendMessageW(view.list, windows.LVM_SETITEMSTATE, 0, pointerParam(&stored));
    _ = win.SendMessageW(view.window, win.WM_COMMAND, @intFromEnum(Id.down), 0);
    try testing.expectEqualStrings("first", snap.data.shared_items[1].id);
    try testing.expectEqual(@as(?usize, 1), view.selectedIndex());
    try testing.expectEqual(@as(usize, 1), sink.changed_count);

    windows.setComboChoice(view.scope, 1);
    _ = win.SendMessageW(view.window, win.WM_COMMAND, (@as(usize, win.CBN_SELCHANGE) << 16) | @intFromEnum(Id.scope), 0);
    try testing.expectEqualStrings("a", view.editingId());
    try testing.expectEqualStrings("b", snap.data.preferences.input_profile_id);
    try testing.expectEqual(@as(win.LRESULT, 0), win.SendMessageW(view.list, windows.LVM_GETITEMCOUNT, 0, 0));

    try view.selectForEditing("", "first");
    view.refresh();
    try testing.expectEqualStrings("", view.editingId());
    try testing.expectEqual(@as(?usize, 1), view.selectedIndex());
    try testing.expectEqualStrings("b", snap.data.preferences.input_profile_id);

    var arena = std.heap.ArenaAllocator.init(heap);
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
    if (windows.SetWindowSubclass(view.list, NativeManagementReads.observe, 2, @intFromPtr(&reads)) == 0)
        return error.CannotTrackNativeManagementReads;
    errdefer _ = windows.RemoveWindowSubclass(view.list, NativeManagementReads.observe, 2);
    for ([_][]const storage.Item{ rows, moved, removed }, [_]usize{ 999, 0, 0 }, [_][]const u8{ "item-1000", "item-1000", "item-1" }) |next, index, id| {
        snap.data.shared_items = rows;
        try view.selectForEditing("", "item-1000");
        view.refresh();
        try testing.expectEqual(@as(?usize, 999), view.selectedIndex());

        snap.data.shared_items = next;
        reads.text_messages = 0;
        view.refresh();
        try testing.expectEqual(@as(usize, 0), reads.text_messages);
        try testing.expectEqual(@as(?usize, index), view.selectedIndex());
        try testing.expectEqualStrings(id, view.selection orelse return error.SelectionWasNotRestored);
        try testing.expectEqualStrings(id, view.items().at(view.selectedIndex().?).id);

        var cell = std.mem.zeroes(windows.LVITEMW);
        var text_buffer: [20]u16 = @splat(0);
        cell.mask = windows.LVIF_TEXT;
        cell.iItem = @intCast(index);
        cell.pszText = &text_buffer;
        cell.cchTextMax = text_buffer.len;
        _ = win.SendMessageW(view.list, windows.LVM_GETITEMW, 0, pointerParam(&cell));
        try testing.expectEqual(@as(usize, 1), reads.text_messages);
    }
    try testing.expect(windows.RemoveWindowSubclass(view.list, NativeManagementReads.observe, 2) != 0);

    // A new scope uses its own selection even if it has rows. Explicit
    // clearing and a newly empty scope must also remain unselected.
    const profiles = try scratch.dupe(storage.Profile, snap.data.profiles);
    profiles[0].items = &.{.{ .id = "scope-row", .name = "scope row", .text = "profile body" }};
    snap.data.profiles = profiles;
    view.refresh();
    windows.setComboChoice(view.scope, 1);
    _ = win.SendMessageW(view.window, win.WM_COMMAND, (@as(usize, win.CBN_SELCHANGE) << 16) | @intFromEnum(Id.scope), 0);
    try testing.expectEqualStrings("a", view.editingId());
    try testing.expectEqual(@as(win.LRESULT, 1), win.SendMessageW(view.list, windows.LVM_GETITEMCOUNT, 0, 0));
    try testing.expect(view.selectedIndex() == null and view.selection == null);

    try view.selectForEditing("", "");
    view.refresh();
    try testing.expect(view.selectedIndex() == null and view.selection == null);
    try view.selectForEditing("", "item-1");
    snap.data.shared_items = &.{};
    view.refresh();
    try testing.expect(view.selectedIndex() == null and view.selection == null);
    snap.data.shared_items = &.{.{ .id = "restored", .name = "Restored", .text = "body" }};
    view.refresh();
    try testing.expectEqual(@as(?usize, 0), view.selectedIndex());
    try testing.expectEqualStrings("restored", view.selection.?);
    try view.selectForEditing("", "");
    view.refresh();
    try testing.expect(view.selectedIndex() == null and view.selection == null);
    try testing.expectEqualStrings("b", snap.data.preferences.input_profile_id);
}

const NativeManagementReads = struct {
    text_messages: usize = 0,

    fn observe(window: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, _: usize, context: usize) callconv(.winapi) win.LRESULT {
        const count: *NativeManagementReads = @ptrFromInt(context);
        if (message == windows.LVM_GETITEMTEXTW) {
            count.text_messages += 1;
        } else if (message == windows.LVM_GETITEMW and lparam != 0) {
            const item: *const windows.LVITEMW = @ptrFromInt(@as(usize, @bitCast(lparam)));
            if (item.mask & windows.LVIF_TEXT != 0) count.text_messages += 1;
        }
        return windows.DefSubclassProc(window, message, wparam, lparam);
    }
};

test "desktop: move editor saves the displayed destination ID across profile deletion" {
    try @import("test_mode.zig").requireDesktop();
    const testing = std.testing;
    const heap = testing.allocator;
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
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const root = try directory.dir.realpathAlloc(heap, ".");
    defer heap.free(root);
    const path = try std.fs.path.join(heap, &.{ root, "settings.db" });
    defer heap.free(path);
    var db = try storage.Store.openForTest(heap, path);
    defer db.close();
    try db.save(.{
        .profiles = &.{
            .{ .id = "link-a", .name = "同じ名前" },
            .{ .id = "link-A", .name = "同じ名前" },
            .{ .id = "third", .name = "別の配信者" },
        },
        .shared_items = &.{.{ .id = "moved", .name = "弾幕", .text = "本文", .slot = 1 }},
    });
    var snapshot = try db.load(heap);
    defer snapshot.deinit();
    var history = storage.LibraryHistory.init(heap);
    defer history.deinit();
    var sink: test_support.TestSink = .{ .changed_result = false };
    var manager: Management = .{ .host_sink = sink.managementSink() };
    try manager.open(null, &db, &snapshot, &history);
    defer manager.close();

    {
        const hook = win.SetWindowsHookExW(win.WH_CALLWNDPROC, @ptrCast(&CloseDuringBuild.observe), null, win.GetCurrentThreadId()) orelse return error.TestBuildHook;
        defer _ = win.UnhookWindowsHookEx(hook);
        defer CloseDuringBuild.editor = null;
        try manager.dialog.openAt(manager.editorHost(), .move_item, snapshot.data.shared_items[0], "");
        try testing.expect(CloseDuringBuild.editor != null);
        try testing.expect(win.IsWindow(CloseDuringBuild.editor) == 0);
        try testing.expect(manager.dialog.window == null and win.IsWindowEnabled(manager.window) != 0);
        try testing.expectEqual(@as(usize, 0), history.length);
    }

    try manager.dialog.openAt(manager.editorHost(), .move_item, snapshot.data.shared_items[0], "");
    try testing.expectEqual(@as(win.LRESULT, 3), win.SendMessageW(manager.dialog.choice, win.CB_GETCOUNT, 0, 0));
    windows.setComboChoice(manager.dialog.choice, 1);
    _ = try history.profile(&db, &snapshot, .{ .delete = "link-a" });
    try manager.dialog.save();
    try testing.expect(manager.dialog.window == null);
    var saved = try db.load(heap);
    defer saved.deinit();
    const moved = try saved.data.itemsFor("link-A");
    try testing.expectEqual(@as(usize, 1), moved.len);
    try testing.expectEqualStrings("moved", moved[0].id);
    try testing.expectEqual(@as(u8, 0), moved[0].slot);
    try testing.expectEqual(@as(usize, 0), (try saved.data.itemsFor("third")).len);
    try testing.expectEqual(@as(usize, 0), saved.data.shared_items.len);

    try manager.dialog.openAt(manager.editorHost(), .move_item, moved[0], "link-A");
    try testing.expectEqual(@as(win.LRESULT, 2), win.SendMessageW(manager.dialog.choice, win.CB_GETCOUNT, 0, 0));
    try testing.expectEqual(@as(?usize, 0), windows.getComboChoice(manager.dialog.choice));
    windows.setComboChoice(manager.dialog.choice, 1);
    _ = try history.profile(&db, &snapshot, .{ .delete = "third" });
    const before = history.length;
    try testing.expectError(error.ProfileMissing, manager.dialog.save());
    try testing.expectEqual(before, history.length);
    try testing.expect(manager.dialog.window != null);
    windows.setComboChoice(manager.dialog.choice, 0);
    try manager.dialog.save();
    var returned = try db.load(heap);
    defer returned.deinit();
    try testing.expectEqual(@as(usize, 1), returned.data.shared_items.len);
    try testing.expectEqualStrings("moved", returned.data.shared_items[0].id);
    try testing.expectEqual(@as(usize, 0), (try returned.data.itemsFor("link-A")).len);

    _ = try history.profile(&db, &snapshot, .{ .delete = "link-A" });
    try manager.dialog.openAt(manager.editorHost(), .move_item, snapshot.data.shared_items[0], "");
    try testing.expectEqual(@as(?usize, null), windows.getComboChoice(manager.dialog.choice));
    try testing.expect(win.IsWindowEnabled(manager.dialog.save_button) == 0);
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
            .edit_choice => windows.setComboChoice(self.management.dialog.choice, 2),
            .cancel, .replace_with_error => {
                self.busy = true;
                _ = win.SendMessageW(self.management.dialog.window, win.WM_CLOSE, 0, 0);
                self.actions_disabled_while_waiting = win.IsWindowEnabled(self.management.item_buttons[0]) == 0 and
                    win.IsWindowEnabled(self.management.undo_button) == 0;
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
        if (self.management.dialog.window == null) self.management.updateActions();
    }

    fn sink(self: *LinkFixture) host_bridge.ManagementSink {
        return .{ .context = self, .vtable = &vtable };
    }

    fn fromCtx(ctx: *anyopaque) *LinkFixture {
        return @ptrCast(@alignCast(ctx));
    }

    fn onEditAllowed(ctx: *anyopaque) bool {
        return !fromCtx(ctx).busy;
    }

    fn onChanged(ctx: *anyopaque) bool {
        fromCtx(ctx).changed_calls += 1;
        return false;
    }

    fn onBack(ctx: *anyopaque) void {
        fromCtx(ctx).back_calls += 1;
    }

    fn onLookup(ctx: *anyopaque, origin: []const u8, return_to_palette: bool) void {
        const self = fromCtx(ctx);
        self.lookups += 1;
        const candidate = self.makeCandidate(.none);
        self.management.openResolvedLink(origin, &candidate, return_to_palette);
    }

    fn onVerify(ctx: *anyopaque, editor_window: win.HWND, editor_generation: u64, target_id: []const u8, display_name: []const u8) bool {
        const self = fromCtx(ctx);
        self.verifies += 1;
        self.pending_editor = editor_window;
        self.pending_generation = editor_generation;
        self.pending_target_len = @min(target_id.len, self.pending_target.len);
        @memcpy(self.pending_target[0..self.pending_target_len], target_id[0..self.pending_target_len]);
        self.pending_name_len = @min(display_name.len, self.pending_name.len);
        @memcpy(self.pending_name[0..self.pending_name_len], display_name[0..self.pending_name_len]);
        return true;
    }

    const vtable: host_bridge.ManagementSink.VTable = test_support.TestSink.managementVTableWith(.{
        .managementChanged = onChanged,
        .managementBack = onBack,
        .managementEditAllowed = onEditAllowed,
        .managementStartChannelLookup = onLookup,
        .managementStartChannelVerify = onVerify,
    });
};

test "desktop: channel linking uses the displayed identity and drops results after cancel or replacement" {
    try @import("test_mode.zig").requireDesktop();
    const test_alloc = std.testing.allocator;
    var fixture_dir = std.testing.tmpDir(.{});
    defer fixture_dir.cleanup();
    const root = try fixture_dir.dir.realpathAlloc(test_alloc, ".");
    defer test_alloc.free(root);
    const path = try std.fs.path.join(test_alloc, &.{ root, "settings.db" });
    defer test_alloc.free(path);
    var db = try storage.Store.openForTest(test_alloc, path);
    defer db.close();
    try db.save(.{ .profiles = &.{
        .{ .id = "fan-a", .name = "same", .channel = "/@old" },
        .{ .id = "fan-A", .name = "same", .channel = "/@linked" },
    } });
    var snapshot = try db.load(test_alloc);
    defer snapshot.deinit();
    var history = storage.LibraryHistory.init(test_alloc);
    defer history.deinit();
    var view: Management = .{};
    var fixture: LinkFixture = .{ .management = &view };
    view.host_sink = fixture.sink();
    try view.open(null, &db, &snapshot, &history);
    defer view.close();
    try view.selectForEditing("fan-a", "");

    view.linkFromPalette();
    try std.testing.expectEqual(@as(?usize, 2), windows.getComboChoice(view.dialog.choice));
    try std.testing.expectEqualStrings("fan-a", view.editingId());
    try std.testing.expectEqual(@as(win.BOOL, 0), win.IsWindowEnabled(view.window));
    view.dialog.cancel();
    try std.testing.expect(view.dialog.window == null and win.IsWindowEnabled(view.window) != 0);

    fixture.channel = "/@fresh";
    const fresh = fixture.makeCandidate(.none);
    try view.dialog.openLinkWithCandidate(view.editorHost(), view.editingId(), &fresh, false);
    try std.testing.expectEqual(@as(?usize, 1), windows.getComboChoice(view.dialog.choice));
    fixture.transition = .edit_choice;
    try view.dialog.save();
    try std.testing.expect(view.dialog.isSaving());
    try std.testing.expectEqual(@as(win.BOOL, 0), win.IsWindowEnabled(view.dialog.save_button));
    fixture.completeVerify();
    try std.testing.expectEqualStrings("/@fresh", snapshot.data.findProfile("fan-a").?.channel);
    try std.testing.expectEqualStrings("/@linked", snapshot.data.findProfile("fan-A").?.channel);
    try std.testing.expectEqual(@as(usize, 1), history.length);
    try std.testing.expect(view.dialog.window == null);

    for ([_]LinkFixture.Transition{ .changed_channel, .changed_window, .changed_owner }) |change| {
        view.linkFromPalette();
        fixture.transition = change;
        try view.dialog.save();
        fixture.completeVerify();
        const status_text = try windows.text(view.dialog.status, test_alloc);
        defer test_alloc.free(status_text);
        try std.testing.expect(std.mem.indexOf(u8, status_text, "チャンネルが変わりました") != null);
        try std.testing.expect(view.dialog.window != null and win.IsWindowEnabled(view.window) == 0);
        try std.testing.expect(win.IsWindowEnabled(view.dialog.save_button) != 0);
        view.dialog.cancel();
    }

    for ([_]LinkFixture.Transition{ .cancel, .replace_with_error }) |change| {
        fixture.channel = "/@uncommitted";
        view.linkFromPalette();
        const prior = view.dialog.generation;
        fixture.transition = change;
        try view.dialog.save();
        fixture.completeVerify();
        if (change == .replace_with_error) {
            try std.testing.expect(fixture.replacement_error == null);
            try std.testing.expect(view.dialog.window != null and view.dialog.generation != prior and win.IsWindowEnabled(view.window) == 0);
            view.dialog.cancel();
        }
        try std.testing.expect(view.dialog.window == null and win.IsWindowEnabled(view.window) != 0);
        try std.testing.expect(fixture.actions_disabled_while_waiting);
        try std.testing.expect(win.IsWindowEnabled(view.item_buttons[0]) != 0 and win.IsWindowEnabled(view.undo_button) != 0);
        try std.testing.expectEqual(@as(usize, 1), history.length);
    }

    var stored = try db.load(test_alloc);
    defer stored.deinit();
    try std.testing.expectEqualStrings("/@fresh", stored.data.findProfile("fan-a").?.channel);
    try std.testing.expectEqualStrings("/@linked", stored.data.findProfile("fan-A").?.channel);
    try std.testing.expectEqual(@as(usize, 6), fixture.lookups);
    try std.testing.expectEqual(@as(usize, 6), fixture.verifies);
}

test "desktop: management editor isolates its DPI/font from parent and main window closes on Escape" {
    try @import("test_mode.zig").requireDesktop();
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    const home = try dir.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(home);
    const path = try std.fs.path.join(t.allocator, &.{ home, "settings.db" });
    defer t.allocator.free(path);
    var db = try storage.Store.openForTest(t.allocator, path);
    defer db.close();
    try db.save(.{});
    var snapshot = try db.load(t.allocator);
    defer snapshot.deinit();
    var history = storage.LibraryHistory.init(t.allocator);
    defer history.deinit();
    var view: Management = .{};
    defer view.close();
    try view.open(null, &db, &snapshot, &history);
    _ = win.ShowWindow(view.window, win.SW_SHOWNOACTIVATE);

    const parent_dpi = view.shell.dpi.value;
    const parent_font = view.shell.font.handle;
    try view.dialog.openAt(view.editorHost(), .add_item, null, view.editingId());
    try t.expect(view.dialog.window != null);
    try t.expect(view.dialog.shell.font.handle != null);

    var suggested = win.RECT{ .left = 0, .top = 0, .right = 520, .bottom = 360 };
    _ = win.SendMessageW(view.dialog.window, win.WM_DPICHANGED, (@as(usize, 192) << 16) | 192, pointerParam(&suggested));
    try t.expectEqual(@as(u32, 192), view.dialog.shell.dpi.value);
    try t.expectEqual(parent_dpi, view.shell.dpi.value);
    try t.expect(view.dialog.shell.font.handle != null and view.dialog.shell.font.handle != parent_font);
    try t.expectEqual(parent_font, view.shell.font.handle);

    view.dialog.cancel();
    try t.expect(view.dialog.window == null);
    try t.expectEqual(windows.defaultButtonResult(@intFromEnum(Id.edit)), win.SendMessageW(view.window, win.DM_GETDEFID, 0, 0));
    var escape = std.mem.zeroes(win.MSG);
    escape.hwnd = view.list;
    escape.message = win.WM_KEYDOWN;
    escape.wParam = win.VK_ESCAPE;
    try t.expect(view.filterMessage(&escape));
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowVisible(view.window));
}

test "desktop: management distinguishes alert notices and reveals slot reassignment warnings" {
    try @import("test_mode.zig").requireDesktop();
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    const home = try dir.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(home);
    const path = try std.fs.path.join(t.allocator, &.{ home, "settings.db" });
    defer t.allocator.free(path);
    var db = try storage.Store.openForTest(t.allocator, path);
    defer db.close();
    try db.save(.{ .shared_items = &.{.{ .id = "slot-owner", .name = "既存", .text = "本文", .slot = 1 }} });
    var snapshot = try db.load(t.allocator);
    defer snapshot.deinit();
    var history = storage.LibraryHistory.init(t.allocator);
    defer history.deinit();
    var view: Management = .{};
    defer view.close();
    try view.open(null, &db, &snapshot, &history);

    view.setNotice("保存しました。");
    try t.expect(!view.notice_banner.isAlert());
    view.setAlertNotice("保存できませんでした。");
    try t.expect(view.notice_banner.isAlert());
    view.setNotice("");
    try t.expect(!view.notice_banner.isAlert());

    try view.dialog.openAt(view.editorHost(), .add_item, null, view.editingId());
    try t.expect(view.dialog.status != null);
    try t.expectEqual(@as(win.LONG, 0), win.GetWindowLongW(view.dialog.status, win.GWL_STYLE) & win.WS_VISIBLE);
    windows.setComboChoice(view.dialog.choice, 1);
    view.dialog.updateChoice();
    try t.expect((win.GetWindowLongW(view.dialog.status, win.GWL_STYLE) & win.WS_VISIBLE) != 0);
    var rect: win.RECT = undefined;
    try t.expect(win.GetWindowRect(view.dialog.status, &rect) != 0);
    try t.expect(rect.bottom - rect.top > 10);
    windows.setComboChoice(view.dialog.choice, 0);
    view.dialog.updateChoice();
    try t.expectEqual(@as(win.LONG, 0), win.GetWindowLongW(view.dialog.status, win.GWL_STYLE) & win.WS_VISIBLE);
    view.dialog.cancel();
}

test "desktop: closing management editor re-enables parent while modeless document is open" {
    try @import("test_mode.zig").requireDesktop();
    const support_document = @import("support_document.zig");
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    const home = try dir.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(home);
    const path = try std.fs.path.join(t.allocator, &.{ home, "settings.db" });
    defer t.allocator.free(path);
    var db = try storage.Store.openForTest(t.allocator, path);
    defer db.close();
    try db.save(.{});
    var snapshot = try db.load(t.allocator);
    defer snapshot.deinit();
    var history = storage.LibraryHistory.init(t.allocator);
    defer history.deinit();
    var view: Management = .{};
    defer view.close();
    try view.open(null, &db, &snapshot, &history);
    _ = win.ShowWindow(view.window, win.SW_SHOWNOACTIVATE);

    const modeless = win.CreateWindowExW(
        0,
        wide("STATIC"),
        wide("modeless"),
        win.WS_POPUP | win.WS_VISIBLE,
        0,
        0,
        80,
        40,
        view.window,
        null,
        win.GetModuleHandleW(null),
        null,
    ) orelse return error.ModelessFixtureFailed;
    defer _ = win.DestroyWindow(modeless);
    _ = win.SetPropW(modeless, support_document.modeless_document_property, @ptrFromInt(1));
    defer _ = win.RemovePropW(modeless, support_document.modeless_document_property);

    try view.dialog.openAt(view.editorHost(), .add_item, null, view.editingId());
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowEnabled(view.window));
    view.dialog.cancel();
    try t.expect(view.dialog.window == null);
    try t.expect(win.IsWindowEnabled(view.window) != 0);
    try t.expect(view.parent_restore == null);
}

test "desktop: management updates scope_choices IDs when profile names stay unchanged" {
    try @import("test_mode.zig").requireDesktop();
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    const home = try dir.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(home);
    const path = try std.fs.path.join(t.allocator, &.{ home, "settings.db" });
    defer t.allocator.free(path);
    var db = try storage.Store.openForTest(t.allocator, path);
    defer db.close();
    try db.save(.{ .profiles = &.{.{ .id = "profile-v1", .name = "同名配信者" }} });
    var snapshot = try db.load(t.allocator);
    defer snapshot.deinit();
    var history = storage.LibraryHistory.init(t.allocator);
    defer history.deinit();
    var view: Management = .{};
    defer view.close();
    try view.open(null, &db, &snapshot, &history);

    try db.save(.{ .profiles = &.{.{ .id = "profile-v2", .name = "同名配信者" }} });
    const next = try db.load(t.allocator);
    snapshot.deinit();
    snapshot = next;
    view.refresh();

    windows.setComboChoice(view.scope, 1);
    try view.selectScope();
    try t.expectEqualStrings("profile-v2", view.editingId());
}

test "desktop: clearing parent_restore restores non-error color on normal notices and preserves alert color" {
    try @import("test_mode.zig").requireDesktop();
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    const home = try dir.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(home);
    const path = try std.fs.path.join(t.allocator, &.{ home, "settings.db" });
    defer t.allocator.free(path);
    var db = try storage.Store.openForTest(t.allocator, path);
    defer db.close();
    try db.save(.{});
    var snapshot = try db.load(t.allocator);
    defer snapshot.deinit();
    var history = storage.LibraryHistory.init(t.allocator);
    defer history.deinit();
    var view: Management = .{};
    defer view.close();
    try view.open(null, &db, &snapshot, &history);

    view.setNotice("通常通知");
    try t.expect(!view.notice_banner.isAlert());
    view.parent_restore = .{ .parent = view.window, .generation = view.dialog.generation };
    view.updateParentRestoreNotice();
    try t.expect(view.notice_banner.isAlert());
    try t.expect(view.retryParentRestore());
    try t.expect(!view.notice_banner.isAlert());

    view.setAlertNotice("エラー通知");
    try t.expect(view.notice_banner.isAlert());
    view.parent_restore = .{ .parent = view.window, .generation = view.dialog.generation };
    view.updateParentRestoreNotice();
    try t.expect(view.notice_banner.isAlert());
    try t.expect(view.retryParentRestore());
    try t.expect(view.notice_banner.isAlert());
}

test "desktop: Escape while scope ComboBox is dropped down does not close management window" {
    try @import("test_mode.zig").requireDesktop();
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    const home = try dir.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(home);
    const path = try std.fs.path.join(t.allocator, &.{ home, "settings.db" });
    defer t.allocator.free(path);
    var db = try storage.Store.openForTest(t.allocator, path);
    defer db.close();
    try db.save(.{ .profiles = &.{.{ .id = "p1", .name = "配信者1" }} });
    var snapshot = try db.load(t.allocator);
    defer snapshot.deinit();
    var history = storage.LibraryHistory.init(t.allocator);
    defer history.deinit();
    var view: Management = .{};
    defer view.close();
    try view.open(null, &db, &snapshot, &history);
    _ = win.ShowWindow(view.window, win.SW_SHOWNOACTIVATE);

    _ = win.SetFocus(view.scope);
    _ = win.SendMessageW(view.scope, win.CB_SHOWDROPDOWN, 1, 0);
    var escape = std.mem.zeroes(win.MSG);
    escape.hwnd = view.scope;
    escape.message = win.WM_KEYDOWN;
    escape.wParam = win.VK_ESCAPE;
    if (win.SendMessageW(view.scope, win.CB_GETDROPPEDSTATE, 0, 0) != 0) {
        try t.expect(!view.filterMessage(&escape));
        try t.expect(win.IsWindowVisible(view.window) != 0);
    }
    _ = win.SendMessageW(view.scope, win.CB_SHOWDROPDOWN, 0, 0);
    try t.expect(view.filterMessage(&escape));
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowVisible(view.window));
}

test "desktop: editor save closes dialog and notifies host after committing item" {
    try @import("test_mode.zig").requireDesktop();
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    const home = try dir.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(home);
    const path = try std.fs.path.join(t.allocator, &.{ home, "settings.db" });
    defer t.allocator.free(path);
    var db = try storage.Store.openForTest(t.allocator, path);
    defer db.close();
    try db.save(.{ .profiles = &.{.{ .id = "p1", .name = "配信者1" }} });
    var snapshot = try db.load(t.allocator);
    defer snapshot.deinit();
    var history = storage.LibraryHistory.init(t.allocator);
    defer history.deinit();
    var sink: test_support.TestSink = .{ .changed_result = false };
    var view: Management = .{ .host_sink = sink.managementSink() };
    defer view.close();
    try view.open(null, &db, &snapshot, &history);
    try view.selectForEditing("p1", "");
    try view.dialog.openAt(view.editorHost(), .add_item, null, "p1");
    windows.setText(view.dialog.name, "新規弾幕");
    windows.setText(view.dialog.text, "テスト本文");
    try view.dialog.save();
    try t.expect(view.dialog.window == null);
    try t.expectEqual(@as(usize, 1), sink.changed_count);
    try t.expectEqualStrings("p1", view.editingId());
    try t.expectEqual(@as(usize, 1), (try snapshot.data.itemsFor("p1")).len);
}

test "desktop: cancelling link_profile during save returns immediately and discards stale completion" {
    try @import("test_mode.zig").requireDesktop();
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    const home = try dir.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(home);
    const path = try std.fs.path.join(t.allocator, &.{ home, "settings.db" });
    defer t.allocator.free(path);
    var db = try storage.Store.openForTest(t.allocator, path);
    defer db.close();
    try db.save(.{ .profiles = &.{.{ .id = "p1", .name = "配信者1" }} });
    var snapshot = try db.load(t.allocator);
    defer snapshot.deinit();
    var history = storage.LibraryHistory.init(t.allocator);
    defer history.deinit();
    var view: Management = .{};
    var fixture: LinkFixture = .{ .management = &view, .channel = "/@caster" };
    view.host_sink = fixture.sink();
    defer view.close();
    try view.open(null, &db, &snapshot, &history);
    view.linkFromPalette();
    try t.expect(view.dialog.window != null);
    try t.expect(view.dialog.return_to_palette);
    try view.dialog.save();
    try t.expect(view.dialog.isSaving());
    // V33 17C: clicking Cancel during async verify immediately exits `.saving` and returns to Palette.
    view.dialog.cancel();
    try t.expect(view.dialog.window == null);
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
    try t.expect(view.dialog.window == null);
    try t.expect(!view.isEditing());
    try t.expectEqual(@as(usize, 1), fixture.back_calls);
}

test "desktop: external WM_NCDESTROY on management editor unlocks parent and releases shell/arena" {
    try @import("test_mode.zig").requireDesktop();
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    const home = try dir.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(home);
    const path = try std.fs.path.join(t.allocator, &.{ home, "settings.db" });
    defer t.allocator.free(path);
    var db = try storage.Store.openForTest(t.allocator, path);
    defer db.close();
    try db.save(.{});
    var snapshot = try db.load(t.allocator);
    defer snapshot.deinit();
    var history = storage.LibraryHistory.init(t.allocator);
    defer history.deinit();
    var sink: test_support.TestSink = .{ .changed_result = false };
    var view: Management = .{ .host_sink = sink.managementSink() };
    defer view.close();
    try view.open(null, &db, &snapshot, &history);
    try view.dialog.openAt(view.editorHost(), .add_item, null, "");
    const editor_hwnd = view.dialog.window orelse return error.MissingEditorWindow;
    try t.expect(win.IsWindowEnabled(view.window) == 0);
    try t.expect(view.dialog.arena_initialized);
    // Destroy the editor window directly (bypassing Editor.close()) and verify WM_NCDESTROY cleans up.
    _ = win.DestroyWindow(editor_hwnd);
    try t.expect(view.dialog.window == null);
    try t.expect(!view.dialog.arena_initialized);
    try t.expect(view.dialog.shell.font.handle == null);
    try t.expect(win.IsWindowEnabled(view.window) != 0);

    // Destroy the management window directly (bypassing Management.close()) and verify WM_NCDESTROY cleans up & allows reopen.
    const mgmt_hwnd = view.window orelse return error.MissingManagementWindow;
    try t.expect(view.shell.font.handle != null);
    _ = win.DestroyWindow(mgmt_hwnd);
    try t.expect(view.window == null);
    try t.expect(view.shell.font.handle == null);
    try t.expect(view.published_list == null);
    try view.open(null, &db, &snapshot, &history);
    try t.expect(view.window != null and win.IsWindow(view.window) != 0);
}
