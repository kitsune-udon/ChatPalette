const std = @import("std");
const storage = @import("storage");
const windows = @import("desktop_win");
const host_bridge = @import("host_bridge.zig");
const test_support = @import("test_support.zig");
const palette_mod = @import("palette.zig");
const palette_model = @import("palette_model.zig");
const Palette = palette_mod.Palette;
const Id = palette_mod.Id;
const SortOrder = palette_model.SortOrder;
const minimum_width = palette_mod.minimum_width;
const compact_width = palette_mod.compact_width;
const win = windows.api;
const allocator = windows.heap;

test "desktop: palette keeps unchanged native labels and replaces their displayed ID mapping" {
    try @import("test_mode.zig").requireDesktop();
    const Probe = struct {
        fn countResets(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, _: win.UINT_PTR, reference: win.DWORD_PTR) callconv(.winapi) win.LRESULT {
            const resets: *usize = @ptrFromInt(reference);
            if (message == win.CB_RESETCONTENT) resets.* += 1;
            return windows.DefSubclassProc(hwnd, message, wparam, lparam);
        }
    };
    var palette: Palette = .{};
    defer palette.close();
    try palette.open(null);
    var resets: usize = 0;
    try std.testing.expect(windows.SetWindowSubclass(palette.profile, Probe.countResets, 6, @intFromPtr(&resets)) != 0);
    defer _ = windows.RemoveWindowSubclass(palette.profile, Probe.countResets, 6);

    var profiles = [_]storage.Profile{ .{ .id = "one", .name = "Same" }, .{ .id = "two", .name = "Same" } };
    var data: storage.Data = .{ .profiles = &profiles, .preferences = .{ .auto_mode = false, .input_profile_id = "two" } };
    palette.refresh(data);
    palette.refresh(data);
    try std.testing.expectEqual(@as(usize, 1), resets);
    try std.testing.expectEqual(@as(win.LRESULT, 2), win.SendMessageW(palette.profile, win.CB_GETCURSEL, 0, 0));
    profiles[1].id = "replacement";
    data.preferences.input_profile_id = "replacement";
    palette.refresh(data);
    try std.testing.expectEqual(@as(usize, 1), resets);
    try std.testing.expectEqualStrings("replacement", palette.profile_choices.resolve(data, 2).?);
    profiles[1].name = "same";
    palette.refresh(data);
    try std.testing.expectEqual(@as(usize, 2), resets);
    try std.testing.expectEqual(@as(win.LRESULT, 2), win.SendMessageW(palette.profile, win.CB_GETCURSEL, 0, 0));
}

test "desktop: compact palette leaves room for the registration row and the bottom guidance" {
    try @import("test_mode.zig").requireDesktop();
    const Probe = struct {
        fn resizeClient(palette: *Palette, width: i32, height: i32) !void {
            const dpi = palette.shell.dpi;
            var outer = win.RECT{ .left = 0, .top = 0, .right = dpi.pixels(width), .bottom = dpi.pixels(height) };
            const style: u32 = @bitCast(win.GetWindowLongW(palette.window, win.GWL_STYLE));
            const frame = style & ~@as(u32, win.WS_VSCROLL | win.WS_HSCROLL);
            const extended: u32 = @bitCast(win.GetWindowLongW(palette.window, win.GWL_EXSTYLE));
            try std.testing.expect(win.AdjustWindowRectExForDpi(&outer, frame, 0, extended, dpi.value) != 0);
            const flags = win.SWP_NOACTIVATE | win.SWP_NOZORDER | win.SWP_NOMOVE;
            try std.testing.expect(win.SetWindowPos(palette.window, null, 0, 0, outer.right - outer.left, outer.bottom - outer.top, flags) != 0);
            palette.resize();
        }

        fn boundsInClient(palette: *const Palette, child: win.HWND) !win.RECT {
            var bounds: win.RECT = undefined;
            try std.testing.expect(win.GetWindowRect(child, &bounds) != 0);
            _ = win.MapWindowPoints(null, palette.window, @ptrCast(&bounds), 2);
            return bounds;
        }
    };
    const expect = std.testing.expect;
    var palette: Palette = .{};
    defer palette.close();
    try palette.open(null);
    palette.resetReaction(.{ .reaction_interval_ms = 0 });
    const no_wait = try windows.text(palette.interval_hint, std.testing.allocator);
    defer std.testing.allocator.free(no_wait);
    try std.testing.expect(std.mem.indexOf(u8, no_wait, "前の操作") != null);
    _ = win.SendMessageW(palette.reaction_interval, win.CB_SETCURSEL, 1, 0);
    _ = win.SendMessageW(palette.window, win.WM_COMMAND, (@as(usize, win.CBN_SELCHANGE) << 16) | @intFromEnum(Id.reaction_interval), @bitCast(@intFromPtr(palette.reaction_interval)));
    const timed = try windows.text(palette.interval_hint, std.testing.allocator);
    defer std.testing.allocator.free(timed);
    try std.testing.expect(std.mem.indexOf(u8, timed, "処理時間") != null);
    const compact_min_h = palette.layoutPass(minimum_width, 0, false);
    try Probe.resizeClient(&palette, minimum_width, compact_min_h);
    var client: win.RECT = undefined;
    try expect(win.GetClientRect(palette.window, &client) != 0);
    for ([_]win.HWND{
        palette.mode,              palette.profile,               palette.support_button, palette.input_context,
        palette.search,            palette.link_button,           palette.sort_label,     palette.sort_selector,
        palette.list,              palette.preview,               palette.insert_button,  palette.manage_button,
        palette.reaction_heading,  palette.reaction_menu_button,  palette.reaction_registration, palette.reaction_kind,
        palette.reaction_count,    palette.reaction_interval,     palette.interval_hint,         palette.start_button,
        palette.stop_button,       palette.save_defaults,         palette.load_defaults,         palette.message,
        palette.search_hint,       palette.search_label,          palette.preview_label,
    }) |control_window| {
        const bounds = try Probe.boundsInClient(&palette, control_window);
        try expect(bounds.left >= 0 and bounds.right <= client.right);
        try expect(bounds.top >= 0 and bounds.bottom <= client.bottom);
    }
    try expect(win.IsWindowVisible(palette.reaction_notice) == 0);
    try expect(win.IsWindowVisible(palette.settings_notice) == 0);
    var list: win.RECT = undefined;
    try expect(win.GetClientRect(palette.list, &list) != 0);
    const row_spacing: i32 = @intCast((win.SendMessageW(palette.list, windows.LVM_GETITEMSPACING, 1, 0) >> 16) & 0xffff);
    try expect(row_spacing > 0 and list.bottom >= row_spacing);
    const hint = try Probe.boundsInClient(&palette, palette.search_hint);
    try expect(hint.top >= (try Probe.boundsInClient(&palette, palette.search)).bottom);
    try expect(hint.bottom <= (try Probe.boundsInClient(&palette, palette.list)).top);
    _ = win.ShowWindow(palette.window, win.SW_SHOWNOACTIVATE);
    _ = win.EnableWindow(palette.insert_button, 1);
    try std.testing.expectEqual(palette.preview, win.GetNextDlgTabItem(palette.window, palette.list, 0));
    try std.testing.expectEqual(palette.insert_button, win.GetNextDlgTabItem(palette.window, palette.preview, 0));
    try Probe.resizeClient(&palette, minimum_width, 410);
    _ = win.SendMessageW(palette.window, win.WM_VSCROLL, win.SB_BOTTOM, 0);
    try expect(palette.shell.viewport.y > 0);
    palette.inputFailure("配信者が変わりました。弾幕を選び直してください。");
    palette.show();
    const failure_notice = try Probe.boundsInClient(&palette, palette.input_notice);
    try expect(win.GetClientRect(palette.window, &client) != 0);
    try expect(failure_notice.top >= 0 and failure_notice.bottom <= client.bottom);
    palette.inputFailure("");
    try expect(palette.reactionStatus("リアクションの操作が完了しました。"));
    palette.settingsStatus("標準設定を保存しました。");
    try expect(win.IsWindowVisible(palette.reaction_notice) != 0);
    try expect(win.IsWindowVisible(palette.settings_notice) != 0);
    _ = win.SendMessageW(palette.window, win.WM_VSCROLL, win.SB_BOTTOM, 0);
    try expect(palette.shell.viewport.y > 0 and win.GetClientRect(palette.window, &client) != 0);
    for ([_]win.HWND{ palette.load_defaults, palette.message, palette.reaction_notice, palette.settings_notice }) |tail| {
        const bounds = try Probe.boundsInClient(&palette, tail);
        try expect(bounds.top >= 0 and bounds.bottom <= client.bottom);
    }
    try expect(palette.reactionStatus(""));
    palette.settingsStatus("");
    try expect(win.IsWindowVisible(palette.reaction_notice) == 0);
    try expect(win.IsWindowVisible(palette.settings_notice) == 0);
}

test "desktop: short palette can scroll to every operation and clears its offsets when enlarged" {
    try @import("test_mode.zig").requireDesktop();
    var palette: Palette = .{};
    defer palette.close();
    try palette.open(null);
    const flags = win.SWP_NOACTIVATE | win.SWP_NOZORDER | win.SWP_NOMOVE | win.SWP_NOSENDCHANGING;
    try std.testing.expect(win.SetWindowPos(palette.window, null, 0, 0, 285, 248, flags) != 0);
    _ = win.SendMessageW(palette.window, win.WM_VSCROLL, (@as(usize, 27) << 16) | win.SB_THUMBPOSITION, 0);
    try std.testing.expectEqual(@as(i32, 27), palette.shell.viewport.y);
    _ = win.SendMessageW(palette.window, win.WM_HSCROLL, win.SB_RIGHT, 0);
    _ = win.SendMessageW(palette.window, win.WM_VSCROLL, win.SB_BOTTOM, 0);
    try std.testing.expect(palette.shell.viewport.x > 0 and palette.shell.viewport.y > 0);

    var client_bounds: win.RECT = undefined;
    var bottom: win.RECT = undefined;
    try std.testing.expect(win.GetClientRect(palette.window, &client_bounds) != 0);
    try std.testing.expect(win.GetWindowRect(palette.load_defaults, &bottom) != 0);
    _ = win.MapWindowPoints(null, palette.window, @ptrCast(&bottom), 2);
    try std.testing.expect(bottom.left >= 0 and bottom.right <= client_bounds.right);
    try std.testing.expect(bottom.top >= 0 and bottom.bottom <= client_bounds.bottom);

    const expanded_width = palette.shell.dpi.pixels(compact_width + 45);
    const expanded_height = palette.shell.dpi.pixels(palette.layoutPass(compact_width, 0, false) + 64);
    try std.testing.expect(win.SetWindowPos(palette.window, null, 0, 0, expanded_width, expanded_height, flags) != 0);
    try std.testing.expectEqual(@as(i32, 0), palette.shell.viewport.x);
    try std.testing.expectEqual(@as(i32, 0), palette.shell.viewport.y);
    const style: u32 = @bitCast(win.GetWindowLongW(palette.window, win.GWL_STYLE));
    try std.testing.expectEqual(@as(u32, 0), style & (win.WS_HSCROLL | win.WS_VSCROLL));
}

test "desktop: palette defers hidden saves and restores the visible list position" {
    try @import("test_mode.zig").requireDesktop();
    const Probe = struct {
        resets: usize = 0,

        fn observe(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, _: win.UINT_PTR, context: win.DWORD_PTR) callconv(.winapi) win.LRESULT {
            const self: *@This() = @ptrFromInt(context);
            if (message == windows.LVM_SETITEMCOUNT) self.resets += 1;
            return windows.DefSubclassProc(hwnd, message, wparam, lparam);
        }
    };
    const t = std.testing;
    var sink: test_support.TestSink = .{};
    var palette: Palette = .{ .host_sink = sink.paletteSink() };
    defer palette.close();
    try palette.open(null);
    var probe: Probe = .{};
    try t.expect(windows.SetWindowSubclass(palette.list, Probe.observe, 97, @intFromPtr(&probe)) != 0);
    defer _ = windows.RemoveWindowSubclass(palette.list, Probe.observe, 97);

    var items: [60]storage.Item = undefined;
    var identifiers: [60][16]u8 = undefined;
    for (&items, &identifiers, 0..) |*item, *id, index| {
        const identity = try std.fmt.bufPrint(id, "fixture-{d}", .{index});
        item.* = .{ .id = identity, .name = identity, .text = "before", .slot = 0 };
    }
    var previous = try storage.Snapshot.clone(t.allocator, .{ .shared_items = &items });
    var previous_alive = true;
    defer if (previous_alive) previous.deinit();
    palette.refreshSnapshot(&previous);
    _ = win.ShowWindow(palette.window, win.SW_SHOWNOACTIVATE);
    palette.setSelectedIndex(40);
    palette.selectionChanged();
    palette.scrollToTopIndex(12);
    try t.expectEqual(@as(win.LRESULT, 12), win.SendMessageW(palette.list, windows.LVM_GETTOPINDEX, 0, 0));

    _ = win.ShowWindow(palette.window, win.SW_HIDE);
    previous.deinit();
    previous_alive = false;
    var latest = items;
    std.mem.swap(storage.Item, &latest[12], &latest[20]);
    latest[40].text = "saved while hidden";
    var next_snap = try storage.Snapshot.clone(t.allocator, .{ .shared_items = &latest });
    defer next_snap.deinit();
    palette.deferHiddenRefreshSnapshot(&next_snap);
    _ = win.SendMessageW(palette.window, win.WM_COMMAND, @intFromEnum(Id.insert), @bitCast(@intFromPtr(palette.insert_button)));
    _ = win.SendMessageW(palette.window, win.WM_COMMAND, @intFromEnum(Id.manage), @bitCast(@intFromPtr(palette.manage_button)));
    _ = win.SendMessageW(palette.window, win.WM_COMMAND, (@as(usize, win.CBN_SELCHANGE) << 16) | @intFromEnum(Id.profile), @bitCast(@intFromPtr(palette.profile)));
    try t.expectEqual(@as(usize, 0), sink.insert_count + sink.manage_count + sink.profile_count);
    try t.expectEqual(@as(usize, 1), probe.resets);
    try t.expect(palette.selectedRow() == null);

    palette.show();
    try t.expectEqual(@as(usize, 2), probe.resets);
    try t.expectEqualStrings("fixture-40", (palette.selectedRow() orelse return error.LostPaletteSelection).item.id);
    try t.expectEqualStrings("saved while hidden", palette.rows[40].item.text);
    try t.expectEqual(@as(win.LRESULT, 20), win.SendMessageW(palette.list, windows.LVM_GETTOPINDEX, 0, 0));

    latest[20].id = "replacement-id";
    palette.refresh(.{ .shared_items = &latest });
    try t.expectEqual(@as(usize, 3), probe.resets);
    try t.expectEqual(@as(win.LRESULT, 20), win.SendMessageW(palette.list, windows.LVM_GETTOPINDEX, 0, 0));
    try t.expectEqualStrings("fixture-40", (palette.selectedRow() orelse return error.LostPaletteSelection).item.id);
}

test "desktop: palette searches beyond the visible 500 rows and retains the selected ID after reorder" {
    try @import("test_mode.zig").requireDesktop();
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    var palette: Palette = .{};
    defer palette.close();
    try palette.open(null);
    var items: [502]storage.Item = undefined;
    for (&items, 0..) |*item, index| item.* = .{
        .id = try std.fmt.allocPrint(memory.allocator(), "item-{d}", .{index}),
        .name = "共通の弾幕",
        .text = "前の検索対象",
    };
    items[501].name = "A";
    items[501].text = "末尾の弾幕👏";
    palette.refresh(.{ .shared_items = &items });
    try std.testing.expectEqual(@as(usize, 500), palette.count);
    _ = win.SendMessageW(palette.sort_selector, win.CB_SETCURSEL, @intFromEnum(SortOrder.name_text_asc), 0);
    palette.changeSort();
    try std.testing.expectEqual(@as(usize, 500), palette.count);
    for (palette.rows[0..palette.count]) |row| try std.testing.expect(!std.mem.eql(u8, row.item.id, "item-501"));
    windows.setText(palette.search, "末尾");
    palette.flushSearch();
    try std.testing.expectEqual(@as(usize, 1), palette.count);
    try std.testing.expectEqualStrings("item-501", palette.selectedRow().?.item.id);
    std.mem.swap(storage.Item, &items[0], &items[501]);
    windows.setText(palette.search, "");
    palette.refresh(.{ .shared_items = &items });
    try std.testing.expectEqualStrings("item-501", palette.selectedRow().?.item.id);
}

test "desktop: filtering away an explicit palette selection requires a new choice" {
    try @import("test_mode.zig").requireDesktop();
    var palette: Palette = .{};
    defer palette.close();
    try palette.open(null);
    palette.refresh(.{ .shared_items = &.{
        .{ .id = "a", .name = "alpha", .text = "first" },
        .{ .id = "b", .name = "beta", .text = "second" },
    } });
    palette.operationButtons(true, false);
    try std.testing.expectEqualStrings("a", palette.selectedRow().?.item.id);
    // Clicking the already highlighted row also makes it an explicit choice.
    // Post WM_LBUTTONUP first so SysListView32's DragDetect loop resolves immediately.
    const first_row_point = 4 | (4 << 16);
    _ = win.PostMessageW(palette.list, win.WM_LBUTTONUP, 0, first_row_point);
    _ = win.SendMessageW(palette.list, win.WM_LBUTTONDOWN, win.MK_LBUTTON, first_row_point);
    try std.testing.expect(palette.selection_intent == .explicit);
    palette.setSelectedIndex(1);

    windows.setText(palette.search, "alpha");
    try std.testing.expect(palette.selectedRow() == null);
    try std.testing.expect(win.IsWindowEnabled(palette.insert_button) == 0);
    try std.testing.expect(win.GetWindowTextLengthW(palette.preview) == 0);
    const hint = try windows.text(palette.search_hint, std.testing.allocator);
    defer std.testing.allocator.free(hint);
    try std.testing.expect(std.mem.indexOf(u8, hint, "弾幕を選び直してください。") != null);
    windows.setText(palette.search, "");
    try std.testing.expect(palette.selectedRow() == null);

    palette.setSelectedIndex(0);
    try std.testing.expectEqualStrings("a", palette.selectedRow().?.item.id);
    try std.testing.expect(win.IsWindowEnabled(palette.insert_button) != 0);
}

test "desktop: palette sort preserves native preview and action identities in all five orders" {
    try @import("test_mode.zig").requireDesktop();
    const Probe = struct {
        palette: *Palette,
        inputs: usize = 0,
        edits: usize = 0,
        edited: ?Palette.Row = null,
        input: ?Palette.Row = null,
        switch_on_add: bool = false,
        saw_pending: bool = false,

        fn chooseOrder(palette: *Palette, order: SortOrder) void {
            _ = win.SendMessageW(palette.sort_selector, win.CB_SETCURSEL, @intFromEnum(order), 0);
            command(palette, .sort, win.CBN_SELCHANGE);
        }

        fn command(palette: *Palette, id: Id, notification: u16) void {
            _ = win.SendMessageW(palette.window, win.WM_COMMAND, @as(usize, notification) << 16 | @intFromEnum(id), 0);
        }

        fn observeList(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, _: win.UINT_PTR, userdata: win.DWORD_PTR) callconv(.winapi) win.LRESULT {
            const self: *@This() = @ptrFromInt(userdata);
            if (message == windows.LVM_SETITEMCOUNT and self.switch_on_add) {
                self.switch_on_add = false;
                chooseOrder(self.palette, .key_desc);
                self.saw_pending = self.palette.items_pending and self.palette.refreshing;
            }
            return windows.DefSubclassProc(hwnd, message, wparam, lparam);
        }

        fn onInsert(ctx: *anyopaque, index: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.inputs += 1;
            self.input = if (index < self.palette.count) self.palette.rows[index] else null;
        }
        fn onManage(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.edits += 1;
            self.edited = self.palette.selectedRow();
        }
        const vtable: host_bridge.PaletteSink.VTable = test_support.TestSink.paletteVTableWith(.{
            .paletteInsert = onInsert,
            .paletteManage = onManage,
        });
    };
    const t = std.testing;
    const profile = [_]storage.Item{
        .{ .id = "profile-z", .name = "Z", .text = "profile-z", .slot = 1 },
        .{ .id = "case-item", .name = "Same", .text = "same", .slot = 2 },
    };
    const shared = [_]storage.Item{
        .{ .id = "shared-a", .name = "A", .text = "shared-a", .slot = 2 },
        .{ .id = "CASE-ITEM", .name = "Same", .text = "same", .slot = 1 },
        .{ .id = "body-order", .name = "Same", .text = "first" },
    };
    const Fixture = struct { row: storage.Item, scope: []const u8, text: []const u8 };
    const fixtures = [_]Fixture{
        .{ .row = profile[0], .scope = "caster", .text = "配信者テスト　Z　[Ctrl+Alt+1]" },
        .{ .row = profile[1], .scope = "caster", .text = "配信者テスト　Same　[Ctrl+Alt+2]" },
        .{ .row = shared[0], .scope = "", .text = "共通　A　[Ctrl+Alt+4]" },
        .{ .row = shared[1], .scope = "", .text = "共通　Same　[Ctrl+Alt+3]" },
        .{ .row = shared[2], .scope = "", .text = "共通　Same" },
    };
    const data: storage.Data = .{
        .profiles = &.{.{ .id = "caster", .name = "配信者テスト", .items = &profile }},
        .shared_items = &shared,
        .preferences = .{ .auto_mode = false, .input_profile_id = "caster" },
    };
    var palette: Palette = .{};
    var probe: Probe = .{ .palette = &palette };
    palette.host_sink = .{ .context = &probe, .vtable = &Probe.vtable };
    defer palette.close();
    try palette.open(null);
    palette.refresh(data);
    const expected = [_][5]usize{
        .{ 0, 1, 2, 3, 4 },
        .{ 2, 4, 1, 3, 0 },
        .{ 0, 1, 3, 4, 2 },
        .{ 2, 3, 4, 0, 1 },
        .{ 2, 3, 1, 0, 4 },
    };
    for (std.meta.tags(SortOrder), expected) |order, positions| {
        const previous = palette.selectedRow().?.item.id;
        Probe.chooseOrder(&palette, order);
        try t.expectEqual(order, palette.sort_order);
        try t.expectEqualStrings(previous, palette.selectedRow().?.item.id);
        try t.expectEqual(@as(win.LRESULT, 5), win.SendMessageW(palette.list, windows.LVM_GETITEMCOUNT, 0, 0));
        for (positions, 0..) |fixture_index, index| {
            const fixture = fixtures[fixture_index];
            var native: [80]u16 = undefined;
            var lv_text = std.mem.zeroes(windows.LVITEMW);
            lv_text.pszText = &native;
            lv_text.cchTextMax = native.len;
            const length = win.SendMessageW(palette.list, windows.LVM_GETITEMTEXTW, index, @bitCast(@intFromPtr(&lv_text)));
            try t.expect(length > 0 and length < native.len);
            const caption = try std.unicode.utf16LeToUtf8Alloc(t.allocator, native[0..@intCast(length)]);
            defer t.allocator.free(caption);
            try t.expectEqualStrings(fixture.text, caption);
            palette.setSelectedIndex(index);
            const preview = try windows.text(palette.preview, t.allocator);
            defer t.allocator.free(preview);
            try t.expectEqualStrings(fixture.row.text, preview);
            Probe.command(&palette, .manage, win.BN_CLICKED);
            try t.expectEqualStrings(fixture.scope, probe.edited.?.profile_id);
            try t.expectEqualStrings(fixture.row.id, probe.edited.?.item.id);
            palette.refresh(data);
            try t.expectEqualStrings(fixture.row.id, palette.selectedRow().?.item.id);
            const before = probe.inputs;
            Probe.command(&palette, .insert, win.BN_CLICKED);
            try t.expectEqual(before + 1, probe.inputs);
            try t.expectEqualStrings(fixture.row.id, probe.input.?.item.id);
            try t.expectEqualStrings(fixture.row.text, probe.input.?.item.text);
        }
    }
    try t.expectEqual(@as(usize, 25), probe.edits);
    try t.expectEqualStrings("caster", palette.data.preferences.input_profile_id);

    try t.expect(windows.SetWindowSubclass(palette.list, Probe.observeList, 74, @intFromPtr(&probe)) != 0);
    defer _ = windows.RemoveWindowSubclass(palette.list, Probe.observeList, 74);
    probe.switch_on_add = true;
    Probe.chooseOrder(&palette, .name_text_asc);
    try t.expect(probe.saw_pending and !probe.switch_on_add and !palette.refresh_failed);
    try t.expectEqual(SortOrder.key_desc, palette.sort_order);
    try t.expectEqualStrings("shared-a", palette.rows[0].item.id);

    var alternate = data;
    alternate.profiles = &.{.{ .id = "caster", .name = "Alpha Caster", .items = &profile }};
    palette.refresh(alternate);
    Probe.chooseOrder(&palette, .scope_asc);
    try t.expectEqualStrings("profile-z", palette.rows[0].item.id);
    try t.expectEqualStrings("case-item", palette.rows[1].item.id);
    try t.expectEqualStrings("shared-a", palette.rows[2].item.id);
    Probe.chooseOrder(&palette, .saved);
    for (fixtures, palette.rows[0..palette.count]) |fixture, row|
        try t.expectEqualStrings(fixture.row.id, row.item.id);

    try t.expect(win.SendMessageW(palette.list, windows.LVM_SETITEMCOUNT, 6, 0) != 0);
    for ([_]usize{ 5, 0 }) |index| {
        palette.setSelectedIndex(index);
        palette.selectionChanged();
        try t.expect(palette.selectedRow() == null and win.GetWindowTextLengthW(palette.preview) == 0);
        try t.expect(win.IsWindowEnabled(palette.insert_button) == 0);
        Probe.command(&palette, .insert, win.BN_CLICKED);
        try t.expectEqual(@as(usize, 25), probe.inputs);
        Probe.command(&palette, .manage, win.BN_CLICKED);
        try t.expect(probe.edited == null);
    }
}

test "desktop: scheduled palette search delays only large current scopes and settles before input or editing" {
    try @import("test_mode.zig").requireDesktop();
    const Probe = struct {
        redraws: usize = 0,
        reject_row: bool = false,

        fn observeList(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, _: win.UINT_PTR, reference: win.DWORD_PTR) callconv(.winapi) win.LRESULT {
            const self: *@This() = @ptrFromInt(reference);
            if (message == windows.LVM_SETITEMCOUNT) {
                self.redraws += 1;
                if (self.reject_row and wparam > 0) return 0;
            }
            return windows.DefSubclassProc(hwnd, message, wparam, lparam);
        }
    };
    var probe: Probe = .{};
    var sink: test_support.TestSink = .{};
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    var palette: Palette = .{ .host_sink = sink.paletteSink() };
    defer palette.close();
    try palette.open(null);
    try std.testing.expect(windows.SetWindowSubclass(palette.list, Probe.observeList, 2, @intFromPtr(&probe)) != 0);
    var items: [201]storage.Item = undefined;
    for (&items, 0..) |*row, i| row.* = .{
        .id = try std.fmt.allocPrint(memory.allocator(), "item-{d}", .{i}),
        .name = "fixture",
        .text = if (i == 0) "alpha" else if (i == 1) "beta" else if (i == 200) "final" else "other",
    };
    palette.refresh(.{ .shared_items = items[0..200] });
    const before_small = probe.redraws;
    windows.setText(palette.search, "alpha");
    try std.testing.expect(palette.searchDue() == null);
    try std.testing.expectEqual(@as(usize, 1), palette.count);
    try std.testing.expectEqual(before_small + 1, probe.redraws);
    const data: storage.Data = .{
        .profiles = &.{.{ .id = "P", .name = "fixture", .items = &items }},
        .preferences = .{ .auto_mode = true, .input_profile_id = "P" },
    };
    palette.refresh(data);
    windows.setText(palette.search, "beta");
    try std.testing.expect(palette.searchDue() == null);
    try std.testing.expectEqual(@as(usize, 0), palette.count);
    palette.detected_profile = true;
    palette.refresh(data);
    try std.testing.expectEqualStrings("item-1", palette.rows[0].item.id);

    const before_rapid = probe.redraws;
    windows.setText(palette.search, "fi");
    palette.searchTimer(palette.searchDue().? - 1, true);
    windows.setText(palette.search, "final");
    try std.testing.expectEqual(before_rapid, probe.redraws);
    try std.testing.expectEqualStrings("item-1", palette.rows[0].item.id);
    palette.selectionChanged();
    try std.testing.expect(win.IsWindowEnabled(palette.insert_button) == 0);
    _ = win.SendMessageW(palette.window, win.WM_COMMAND, @intFromEnum(Id.manage), 0);
    try std.testing.expect(palette.searchDue() == null and sink.manage_count == 0);
    try std.testing.expectEqual(before_rapid + 1, probe.redraws);
    try std.testing.expectEqualStrings("item-200", palette.rows[0].item.id);
    _ = win.SendMessageW(palette.window, win.WM_COMMAND, @intFromEnum(Id.manage), 0);
    try std.testing.expectEqual(@as(usize, 1), sink.manage_count);

    windows.setText(palette.search, "alpha");
    _ = win.SendMessageW(palette.window, win.WM_COMMAND, @intFromEnum(Id.insert), 0);
    try std.testing.expect(palette.searchDue() == null and sink.insert_count == 0);
    try std.testing.expectEqualStrings("item-0", palette.rows[0].item.id);
    _ = win.SendMessageW(palette.window, win.WM_COMMAND, @intFromEnum(Id.insert), 0);
    try std.testing.expectEqual(@as(usize, 1), sink.insert_count);

    const before_hide = probe.redraws;
    windows.setText(palette.search, "beta");
    palette.searchTimer(palette.searchDue().?, false);
    try std.testing.expectEqualStrings("item-0", palette.rows[0].item.id);
    try std.testing.expect(palette.searchDue() == null);
    try std.testing.expectEqual(before_hide, probe.redraws);
    palette.refresh(data);
    palette.searchTimer(win.GetTickCount64(), true);
    try std.testing.expectEqualStrings("item-1", palette.rows[0].item.id);
    try std.testing.expectEqual(before_hide + 1, probe.redraws);

    windows.setText(palette.search, "final");
    const due = palette.searchDue().?;
    palette.searchTimer(due, true);
    palette.searchTimer(due + 100, true);
    try std.testing.expectEqualStrings("item-200", palette.rows[0].item.id);
    try std.testing.expectEqual(before_hide + 2, probe.redraws);

    probe.reject_row = true;
    windows.setText(palette.search, "alpha");
    palette.flushSearch();
    try std.testing.expect(palette.refresh_failed and palette.count == 0);
    try std.testing.expectEqual(@as(win.LRESULT, 0), win.SendMessageW(palette.list, windows.LVM_GETITEMCOUNT, 0, 0));
    palette.insert();
    try std.testing.expectEqual(@as(usize, 1), sink.insert_count);

    probe.reject_row = false;
    windows.setText(palette.search, "beta");
    palette.flushSearch();
    try std.testing.expect(!palette.refresh_failed and win.IsWindowEnabled(palette.insert_button) != 0);
    palette.insert();
    try std.testing.expectEqual(@as(usize, 2), sink.insert_count);
}

test "desktop: palette defers reentrant search and publishes matching native text and identity" {
    try @import("test_mode.zig").requireDesktop();
    const Probe = struct {
        palette: *Palette,
        trigger: usize = 0,
        appends: usize = 0,
        calls: usize = 0,
        stale_failure: bool,
        replacement: ?storage.Data = null,
        reject: bool = false,
        updating: bool = false,
        count_before: usize = 0,
        count_after: usize = 0,
        selected_during: bool = false,
        preview_unchanged: bool = false,
        inputs: usize = 0,
        edits: usize = 0,
        input_id: []const u8 = "",
        edit_id: []const u8 = "",

        fn command(palette: *Palette, id: Id, notification: u16) void {
            _ = win.SendMessageW(palette.window, win.WM_COMMAND, @as(usize, notification) << 16 | @intFromEnum(id), 0);
        }

        fn textMatches(hwnd: win.HWND, expected: []const u8) bool {
            const actual = windows.text(hwnd, std.testing.allocator) catch return false;
            defer std.testing.allocator.free(actual);
            return std.mem.eql(u8, expected, actual);
        }

        fn observeList(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, _: win.UINT_PTR, reference: win.DWORD_PTR) callconv(.winapi) win.LRESULT {
            const self: *@This() = @ptrFromInt(reference);
            if (message == windows.LVM_SETITEMCOUNT) {
                if (self.reject and wparam > 0) return 0;
                if (self.trigger != 0) {
                    self.appends += 1;
                    if (self.appends == self.trigger) {
                        self.trigger = 0;
                        self.calls += 1;
                        self.updating = self.palette.refreshing;
                        self.count_before = self.palette.count;
                        if (self.replacement) |data| self.palette.refresh(data);
                        windows.setText(self.palette.search, "intermediate");
                        windows.setText(self.palette.search, "latest");
                        command(self.palette, .insert, win.BN_CLICKED);
                        command(self.palette, .manage, win.BN_CLICKED);
                        self.palette.selectionChanged();
                        self.selected_during = self.palette.selectedRow() != null;
                        self.preview_unchanged = textMatches(self.palette.preview, "prior body");
                        self.count_after = self.palette.count;
                        if (self.stale_failure) return 0;
                    }
                }
            }
            return windows.DefSubclassProc(hwnd, message, wparam, lparam);
        }

        fn onInsert(ctx: *anyopaque, index: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.inputs += 1;
            if (index < self.palette.count) self.input_id = self.palette.rows[index].item.id;
        }
        fn onManage(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.edits += 1;
            if (self.palette.selectedRow()) |row| self.edit_id = row.item.id;
        }
        const vtable: host_bridge.PaletteSink.VTable = test_support.TestSink.paletteVTableWith(.{
            .paletteInsert = onInsert,
            .paletteManage = onManage,
        });
    };
    const expect = std.testing.expect;
    for ([_]struct { total: usize, trigger: usize, stale_failure: bool }{
        .{ .total = 4, .trigger = 1, .stale_failure = false },
        .{ .total = 504, .trigger = 1, .stale_failure = true },
    }) |sample| {
        var palette: Palette = .{};
        var probe: Probe = .{ .palette = &palette, .stale_failure = sample.stale_failure };
        palette.host_sink = .{ .context = &probe, .vtable = &Probe.vtable };
        defer palette.close();
        try palette.open(null);
        try expect(windows.SetWindowSubclass(palette.list, Probe.observeList, 63, @intFromPtr(&probe)) != 0);
        defer _ = windows.RemoveWindowSubclass(palette.list, Probe.observeList, 63);
        var ids = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer ids.deinit();
        var items: [504]storage.Item = undefined;
        for (items[0..sample.total], 0..) |*item, index| item.* = .{
            .id = try std.fmt.allocPrint(ids.allocator(), "old-{d}", .{index}),
            .name = "earlier",
            .text = "same body",
        };
        items[0] = .{ .id = "previous-id", .name = "prior", .text = "prior body" };
        items[sample.total - 2] = .{ .id = "pending-id", .name = "intermediate", .text = "same body" };
        items[sample.total - 1] = .{ .id = "latest-id", .name = "latest", .text = "same body" };
        var replacement: [4]storage.Item = undefined;
        if (sample.total == replacement.len) {
            @memcpy(&replacement, items[0..sample.total]);
            items[sample.total - 1].id = "retired-latest-id";
            probe.replacement = .{ .shared_items = &replacement };
        }
        palette.refresh(.{ .shared_items = items[0..sample.total] });
        try std.testing.expectEqual(@min(sample.total, 500), palette.count);
        try std.testing.expectEqual(@as(win.LRESULT, @intCast(palette.count)), win.SendMessageW(palette.list, windows.LVM_GETITEMCOUNT, 0, 0));
        windows.setText(palette.search, "prior");
        palette.flushSearch();
        try expect(Probe.textMatches(palette.preview, "prior body"));
        probe.trigger = sample.trigger;
        windows.setText(palette.search, "earlier");
        palette.flushSearch();
        try std.testing.expectEqual(@as(usize, 1), probe.calls);
        try expect(probe.updating and !probe.selected_during and probe.preview_unchanged);
        try expect(probe.count_before == 1 and probe.count_after == 1);
        try expect(probe.inputs == 0 and probe.edits == 0);
        try expect(!palette.refresh_failed and !palette.refreshing and palette.searchDue() == null);
        try std.testing.expectEqual(@as(usize, 1), palette.count);
        try std.testing.expectEqual(@as(win.LRESULT, 1), win.SendMessageW(palette.list, windows.LVM_GETITEMCOUNT, 0, 0));
        var label: [80]u16 = undefined;
        var lv_label = std.mem.zeroes(windows.LVITEMW);
        lv_label.pszText = &label;
        lv_label.cchTextMax = label.len;
        const length = win.SendMessageW(palette.list, windows.LVM_GETITEMTEXTW, 0, @bitCast(@intFromPtr(&lv_label)));
        try expect(length > 0 and length < label.len);
        try std.testing.expectEqualSlices(u16, windows.wide("共通　latest"), label[0..@intCast(length)]);
        try std.testing.expectEqualStrings("latest-id", palette.selectedRow().?.item.id);
        try expect(Probe.textMatches(palette.preview, "same body"));
        Probe.command(&palette, .insert, win.BN_CLICKED);
        Probe.command(&palette, .manage, win.BN_CLICKED);
        try expect(probe.inputs == 1 and probe.edits == 1);
        try std.testing.expectEqualStrings("latest-id", probe.input_id);
        try std.testing.expectEqualStrings("latest-id", probe.edit_id);

        probe.reject = true;
        windows.setText(palette.search, "earlier");
        palette.flushSearch();
        try expect(palette.refresh_failed and !palette.refreshing and palette.selectedRow() == null);
        try std.testing.expectEqual(@as(win.LRESULT, 0), win.SendMessageW(palette.list, windows.LVM_GETITEMCOUNT, 0, 0));
        Probe.command(&palette, .insert, win.BN_CLICKED);
        try std.testing.expectEqual(@as(usize, 1), probe.inputs);
        probe.reject = false;
        windows.setText(palette.search, "latest");
        palette.flushSearch();
        try expect(!palette.refresh_failed and win.IsWindowEnabled(palette.insert_button) != 0);
        Probe.command(&palette, .insert, win.BN_CLICKED);
        try std.testing.expectEqual(@as(usize, 2), probe.inputs);
        try std.testing.expectEqualStrings("latest-id", probe.input_id);
    }
}

test "desktop: resetting the imported library clears the native search and drops the old selection" {
    try @import("test_mode.zig").requireDesktop();
    var palette: Palette = .{};
    defer palette.close();
    try palette.open(null);
    var old = try storage.Snapshot.clone(allocator, .{ .shared_items = &.{.{ .id = "old-item", .name = "old", .text = "old text" }} });
    palette.refreshSnapshot(&old);
    windows.setText(palette.search, "stale search");
    old.deinit();
    palette.selected_id = try allocator.dupe(u8, "old-item");
    palette.resetSearch();
    try std.testing.expectEqual(@as(c_int, 0), win.GetWindowTextLengthW(palette.search));
    try std.testing.expect(palette.selected_id == null and palette.searchDue() == null);
}

test "desktop: palette keeps dropdown open Escape scoped, matches visual Tab order, and updates on WM_DPICHANGED" {
    try @import("test_mode.zig").requireDesktop();
    const t = std.testing;
    var palette: Palette = .{};
    defer palette.close();
    try palette.open(null);
    palette.show();
    _ = win.EnableWindow(palette.stop_button, 1);

    // Visual Tab order: manage_button -> reaction_menu_button -> reaction_kind ... start_button -> stop_button
    try t.expectEqual(palette.reaction_menu_button, win.GetNextDlgTabItem(palette.window, palette.manage_button, 0));
    try t.expectEqual(palette.reaction_kind, win.GetNextDlgTabItem(palette.window, palette.reaction_menu_button, 0));
    try t.expectEqual(palette.stop_button, win.GetNextDlgTabItem(palette.window, palette.start_button, 0));

    // Read-only multiline preview must not trap Tab under ComCtl32 v6.
    var tab_msg = std.mem.zeroes(win.MSG);
    tab_msg.hwnd = palette.preview;
    tab_msg.message = win.WM_KEYDOWN;
    tab_msg.wParam = win.VK_TAB;
    tab_msg.lParam = 1;
    const dlg_code = win.SendMessageW(palette.preview, win.WM_GETDLGCODE, win.VK_TAB, @bitCast(@intFromPtr(&tab_msg)));
    try t.expectEqual(@as(win.LRESULT, 0), dlg_code & (win.DLGC_WANTALLKEYS | win.DLGC_WANTTAB));

    // Dynamic minimum height expands with larger font metrics
    const saved_line_height = palette.shell.font.line_height;
    palette.shell.font.line_height = palette.shell.dpi.pixels(16);
    const normal_h = palette.layoutPass(compact_width, 0, false);
    const normal_compact_h = palette.layoutPass(minimum_width, 0, false);
    palette.shell.font.line_height = palette.shell.dpi.pixels(26);
    const larger_h = palette.layoutPass(compact_width, 0, false);
    const larger_compact_h = palette.layoutPass(minimum_width, 0, false);
    palette.shell.font.line_height = saved_line_height;
    try t.expect(larger_h > normal_h);
    try t.expect(larger_compact_h > normal_compact_h);

    // WM_DPICHANGED updates DPI and regenerates font
    const old_font = palette.shell.font.handle;
    var suggested = win.RECT{ .left = 0, .top = 0, .right = 1160, .bottom = 1330 };
    _ = win.SendMessageW(palette.window, win.WM_DPICHANGED, (@as(usize, 192) << 16) | 192, @bitCast(@intFromPtr(&suggested)));
    try t.expectEqual(@as(u32, 192), palette.shell.dpi.value);
    try t.expect(palette.shell.font.handle != null and palette.shell.font.handle != old_font);

    // Escape closes dropdown instead of the palette window when a ComboBox is dropped down
    _ = win.SetFocus(palette.mode);
    _ = win.SendMessageW(palette.mode, win.CB_SHOWDROPDOWN, 1, 0);
    var escape = std.mem.zeroes(win.MSG);
    escape.hwnd = palette.mode;
    escape.message = win.WM_KEYDOWN;
    escape.wParam = win.VK_ESCAPE;
    if (win.SendMessageW(palette.mode, win.CB_GETDROPPEDSTATE, 0, 0) != 0) {
        try t.expect(!windows.shouldCloseOnEscape(&escape));
        try t.expect(!palette.filterMessage(&escape));
        try t.expect(win.IsWindowVisible(palette.window) != 0);
    }
    _ = win.SendMessageW(palette.mode, win.CB_SHOWDROPDOWN, 0, 0);
    try t.expect(windows.shouldCloseOnEscape(&escape));
    try t.expect(palette.filterMessage(&escape));
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowVisible(palette.window));
}

test "desktop: palette executes primary insert on Enter from search and clears settings notice on close" {
    try @import("test_mode.zig").requireDesktop();
    const t = std.testing;
    var sink: test_support.TestSink = .{};

    var palette: Palette = .{ .host_sink = sink.paletteSink() };
    defer palette.close();
    try palette.open(null);
    const items = [_]storage.Item{.{ .id = "i1", .name = "拍手", .text = "👏👏👏" }};
    palette.refresh(.{ .shared_items = &items });
    palette.show();

    try t.expectEqual(windows.defaultButtonResult(@intFromEnum(Id.insert)), win.SendMessageW(palette.window, win.DM_GETDEFID, 0, 0));
    var enter = std.mem.zeroes(win.MSG);
    enter.hwnd = palette.search;
    enter.message = win.WM_KEYDOWN;
    enter.wParam = win.VK_RETURN;
    try t.expect(palette.filterMessage(&enter));
    try t.expectEqual(@as(usize, 1), sink.insert_count);
    try t.expectEqual(@as(?usize, 0), sink.last_insert_index);

    // Double-clicking a virtual ListView row triggers NM_DBLCLK -> insert.
    const row_point: win.LPARAM = 8 | (8 << 16);
    _ = win.PostMessageW(palette.list, win.WM_LBUTTONUP, 0, row_point);
    _ = win.SendMessageW(palette.list, win.WM_LBUTTONDBLCLK, win.MK_LBUTTON, row_point);
    try t.expectEqual(@as(usize, 2), sink.insert_count);
    try t.expectEqual(@as(?usize, 0), sink.last_insert_index);

    // LVN_ODFINDITEMW must return matching index or -1 (never 0 on mismatch).
    const find_items = [_]storage.Item{
        .{ .id = "f1", .name = "Alpha", .text = "a" },
        .{ .id = "f2", .name = "Beta", .text = "b" },
    };
    palette.refresh(.{ .shared_items = &find_items });
    var find_info = std.mem.zeroes(windows.LVFINDINFOW);
    find_info.flags = windows.LVFI_STRING | windows.LVFI_PARTIAL | windows.LVFI_WRAP;
    find_info.psz = windows.wide("be").ptr;
    try t.expectEqual(@as(win.LRESULT, 1), win.SendMessageW(palette.list, windows.LVM_FINDITEMW, @bitCast(@as(isize, -1)), @bitCast(@intFromPtr(&find_info))));
    find_info.psz = windows.wide("nonexistent").ptr;
    try t.expectEqual(@as(win.LRESULT, -1), win.SendMessageW(palette.list, windows.LVM_FINDITEMW, @bitCast(@as(isize, -1)), @bitCast(@intFromPtr(&find_info))));

    palette.loadReactionDefaults(.{});
    try t.expect(palette.settings_banner.isVisible());
    _ = win.SendMessageW(palette.window, win.WM_CLOSE, 0, 0);
    try t.expect(!palette.settings_banner.isVisible());
}

test "desktop: closing palette during debounced search refreshes items on reopen" {
    try @import("test_mode.zig").requireDesktop();
    const t = std.testing;
    var palette: Palette = .{};
    defer palette.close();
    try palette.open(null);
    var items: [220]storage.Item = undefined;
    for (&items, 0..) |*item, i| {
        item.* = if (i == 219)
            .{ .id = "needle-id", .name = "ユニーク弾幕", .text = "探す本文" }
        else
            .{ .id = "filler", .name = "通常", .text = "本文" };
    }
    palette.refresh(.{ .shared_items = &items });
    palette.show();
    try t.expectEqual(@as(usize, 220), palette.count);

    // Typing into search with >200 items arms the 100ms debounce timer.
    windows.setText(palette.search, "ユニーク");
    _ = win.SendMessageW(palette.window, win.WM_COMMAND, (@as(usize, win.EN_CHANGE) << 16) | @intFromEnum(Id.search), @bitCast(@intFromPtr(palette.search)));
    try t.expect(palette.searchDue() != null);

    // Closing during debounce cancels the timer and marks saved_refresh_pending.
    _ = win.SendMessageW(palette.window, win.WM_CLOSE, 0, 0);
    try t.expect(palette.searchDue() == null);
    try t.expect(palette.saved_refresh_pending);

    // Reopening via show() (like presentExisting) must apply the pending search immediately.
    palette.show();
    try t.expect(!palette.saved_refresh_pending);
    try t.expectEqual(@as(usize, 1), palette.count);
    try t.expectEqualStrings("needle-id", palette.rows[0].item.id);
}

test "desktop: newly opened Palette disables stop_button while idle and tracks stop_active" {
    try @import("test_mode.zig").requireDesktop();
    const t = std.testing;
    var palette: Palette = .{};
    defer palette.close();
    try palette.open(null);
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowEnabled(palette.stop_button));
    try t.expect(!palette.stop_active);
    palette.operationButtons(true, true);
    try t.expect(win.IsWindowEnabled(palette.stop_button) != 0);
    try t.expect(palette.stop_active);
    palette.operationButtons(true, false);
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowEnabled(palette.stop_button));
    try t.expect(!palette.stop_active);
}

test "desktop: Palette.searchTimer re-arms instead of stalling when timer fires early" {
    try @import("test_mode.zig").requireDesktop();
    const t = std.testing;
    var palette: Palette = .{};
    defer palette.close();
    try palette.open(null);
    var items: [220]storage.Item = undefined;
    for (&items, 0..) |*item, idx| {
        item.* = if (idx == 0)
            .{ .id = "early-hit", .name = "早期ターゲット", .text = "本文" }
        else
            .{ .id = "filler", .name = "通常", .text = "本文" };
    }
    palette.refresh(.{ .shared_items = &items });
    palette.show();
    windows.setText(palette.search, "早期ターゲット");
    _ = win.SendMessageW(palette.window, win.WM_COMMAND, (@as(usize, win.EN_CHANGE) << 16) | @intFromEnum(Id.search), @bitCast(@intFromPtr(palette.search)));
    const due = palette.searchDue() orelse return error.ExpectedSearchDebounce;
    // Early fire (now < due) keeps debounce pending and re-arms timer without losing search.
    palette.searchTimer(due -| 5, true);
    try t.expectEqual(@as(?u64, due), palette.searchDue());
    // Firing at or after due completes the search cleanly.
    palette.searchTimer(due, true);
    try t.expect(palette.searchDue() == null);
    try t.expectEqual(@as(usize, 1), palette.count);
    try t.expectEqualStrings("early-hit", palette.rows[0].item.id);
}

test "desktop: external WM_NCDESTROY on Palette resets state, releases shell/rows, and allows reopen" {
    try @import("test_mode.zig").requireDesktop();
    const t = std.testing;
    var palette: Palette = .{};
    defer palette.close();
    try palette.open(null);
    const items = [_]storage.Item{.{ .id = "ext-1", .name = "外部破棄", .text = "本文" }};
    palette.refresh(.{ .shared_items = &items });
    try t.expect(palette.window != null and palette.shell.font.handle != null and palette.rows_storage != null);
    _ = win.DestroyWindow(palette.window);
    try t.expect(palette.window == null);
    try t.expect(palette.shell.font.handle == null);
    try t.expect(palette.rows_storage == null);
    try palette.open(null);
    try t.expect(palette.window != null and win.IsWindow(palette.window) != 0);
}
