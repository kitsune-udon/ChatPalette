const std = @import("std");
const t = std.testing;
const h = @import("desktop_harness.zig");
const storage = h.storage;
const windows = h.windows;
const desktop = h.desktop;
const host_bridge = h.host_bridge;
const palette_mod = h.view;
const palette_model = desktop.palette_model;
const Palette = palette_mod.Palette;
const Id = palette_mod.Id;
const SortOrder = palette_model.SortOrder;
const minimum_width = palette_mod.minimum_width;
const compact_width = palette_mod.compact_width;
const win = h.win;
const allocator = windows.heap;
const TestSink = h.TestSink;

const TestSnap = struct {
    snap: storage.Snapshot,

    fn init() TestSnap {
        return .{ .snap = storage.Snapshot.init() };
    }

    fn deinit(self: *TestSnap, palette: *Palette) void {
        palette.clearSnapshot();
        self.snap.deinit();
    }

    fn refresh(self: *TestSnap, palette: *Palette, data: storage.Data) void {
        self.snap.data = data;
        self.snap.setUniformVersion(storage.Snapshot.nextSyntheticVersion());
        const profile_id = if (data.preferences.auto_mode) "" else data.preferences.input_profile_id;
        palette.refreshSnapshot(&self.snap, profile_id);
    }
};

test "desktop: palette keeps unchanged native labels and replaces their displayed ID mapping" {
    const Probe = struct {
        fn countResets(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, _: win.UINT_PTR, reference: win.DWORD_PTR) callconv(.winapi) win.LRESULT {
            const resets: *usize = @ptrFromInt(reference);
            if (message == win.CB_RESETCONTENT) resets.* += 1;
            return win.DefSubclassProc(hwnd, message, wparam, lparam);
        }
    };
    var palette: Palette = .{};
    defer palette.close();
    var ts = TestSnap.init();
    defer ts.deinit(&palette);
    try palette.open();
    var resets: usize = 0;
    try t.expect(win.SetWindowSubclass(palette.profile, Probe.countResets, 6, @intFromPtr(&resets)) != 0);
    defer _ = win.RemoveWindowSubclass(palette.profile, Probe.countResets, 6);

    var profiles = [_]storage.Profile{ .{ .id = "one", .name = "Same" }, .{ .id = "two", .name = "Same" } };
    var data: storage.Data = .{ .profiles = &profiles, .preferences = .{ .auto_mode = false, .input_profile_id = "two" } };
    ts.refresh(&palette, data);
    ts.refresh(&palette, data);
    try t.expectEqual(@as(usize, 1), resets);
    try t.expectEqual(@as(win.LRESULT, 2), win.SendMessageW(palette.profile, win.CB_GETCURSEL, 0, 0));
    profiles[1].id = "replacement";
    data.preferences.input_profile_id = "replacement";
    ts.refresh(&palette, data);
    try t.expectEqual(@as(usize, 1), resets);
    try t.expectEqualStrings("replacement", palette.profile_choices.resolve(data, 2).?);
    profiles[1].name = "same";
    ts.refresh(&palette, data);
    try t.expectEqual(@as(usize, 2), resets);
    try t.expectEqual(@as(win.LRESULT, 2), win.SendMessageW(palette.profile, win.CB_GETCURSEL, 0, 0));
}

test "desktop: compact palette leaves room for the registration row and the bottom guidance" {
    const Probe = struct {
        fn resizeClient(palette: *Palette, width: i32, height: i32) !void {
            try h.resizeClientArea(palette.window, palette.shell.dpi, width, height);
            palette.resize();
        }

        fn boundsInClient(palette: *const Palette, child: win.HWND) !win.RECT {
            var bounds: win.RECT = undefined;
            try t.expect(win.GetWindowRect(child, &bounds) != 0);
            _ = win.MapWindowPoints(null, palette.window, @ptrCast(&bounds), 2);
            return bounds;
        }
    };
    var palette: Palette = .{};
    defer palette.close();
    try palette.open();
    palette.resetReaction(.{ .reaction_interval_ms = 0 });
    try h.expectWindowTextContains(palette.interval_hint, "前の操作");
    _ = win.SendMessageW(palette.reaction_interval, win.CB_SETCURSEL, 1, 0);
    _ = win.SendMessageW(palette.window, win.WM_COMMAND, (@as(usize, win.CBN_SELCHANGE) << 16) | @intFromEnum(Id.reaction_interval), @bitCast(@intFromPtr(palette.reaction_interval)));
    try h.expectWindowTextContains(palette.interval_hint, "処理時間");
    const compact_min_h = palette.layoutPass(minimum_width, 0, false);
    try Probe.resizeClient(&palette, minimum_width, compact_min_h);
    var client: win.RECT = undefined;
    try t.expect(win.GetClientRect(palette.window, &client) != 0);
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
        try t.expect(bounds.left >= 0 and bounds.right <= client.right);
        try t.expect(bounds.top >= 0 and bounds.bottom <= client.bottom);
    }
    try t.expect(win.IsWindowVisible(palette.reaction_notice) == 0);
    try t.expect(win.IsWindowVisible(palette.settings_notice) == 0);
    var list: win.RECT = undefined;
    try t.expect(win.GetClientRect(palette.list, &list) != 0);
    const row_spacing: i32 = @intCast((win.SendMessageW(palette.list, win.LVM_GETITEMSPACING, 1, 0) >> 16) & 0xffff);
    try t.expect(row_spacing > 0 and list.bottom >= row_spacing);
    const hint = try Probe.boundsInClient(&palette, palette.search_hint);
    try t.expect(hint.top >= (try Probe.boundsInClient(&palette, palette.search)).bottom);
    try t.expect(hint.bottom <= (try Probe.boundsInClient(&palette, palette.list)).top);
    _ = win.ShowWindow(palette.window, win.SW_SHOWNOACTIVATE);
    _ = win.EnableWindow(palette.insert_button, 1);
    try t.expectEqual(palette.preview, win.GetNextDlgTabItem(palette.window, palette.list, 0));
    try t.expectEqual(palette.insert_button, win.GetNextDlgTabItem(palette.window, palette.preview, 0));
    try Probe.resizeClient(&palette, minimum_width, 410);
    _ = win.SendMessageW(palette.window, win.WM_VSCROLL, win.SB_BOTTOM, 0);
    try t.expect(palette.shell.viewport.y > 0);
    palette.inputFailure("配信者が変わりました。弾幕を選び直してください。");
    palette.show();
    const failure_notice = try Probe.boundsInClient(&palette, palette.input_notice);
    try t.expect(win.GetClientRect(palette.window, &client) != 0);
    try t.expect(failure_notice.top >= 0 and failure_notice.bottom <= client.bottom);
    palette.inputFailure("");
    try t.expect(palette.reactionStatus("リアクションの操作が完了しました。"));
    palette.settingsStatus("標準設定を保存しました。");
    try t.expect(win.IsWindowVisible(palette.reaction_notice) != 0);
    try t.expect(win.IsWindowVisible(palette.settings_notice) != 0);
    _ = win.SendMessageW(palette.window, win.WM_VSCROLL, win.SB_BOTTOM, 0);
    try t.expect(palette.shell.viewport.y > 0 and win.GetClientRect(palette.window, &client) != 0);
    for ([_]win.HWND{ palette.load_defaults, palette.message, palette.reaction_notice, palette.settings_notice }) |tail| {
        const bounds = try Probe.boundsInClient(&palette, tail);
        try t.expect(bounds.top >= 0 and bounds.bottom <= client.bottom);
    }
    try t.expect(palette.reactionStatus(""));
    palette.settingsStatus("");
    try t.expect(win.IsWindowVisible(palette.reaction_notice) == 0);
    try t.expect(win.IsWindowVisible(palette.settings_notice) == 0);
}

test "desktop: short palette can scroll to every operation and clears its offsets when enlarged" {
    var palette: Palette = .{};
    defer palette.close();
    try palette.open();
    const flags = win.SWP_NOACTIVATE | win.SWP_NOZORDER | win.SWP_NOMOVE | win.SWP_NOSENDCHANGING;
    try t.expect(win.SetWindowPos(palette.window, null, 0, 0, 285, 248, flags) != 0);
    _ = win.SendMessageW(palette.window, win.WM_VSCROLL, (@as(usize, 27) << 16) | win.SB_THUMBPOSITION, 0);
    try t.expectEqual(@as(i32, 27), palette.shell.viewport.y);
    _ = win.SendMessageW(palette.window, win.WM_HSCROLL, win.SB_RIGHT, 0);
    _ = win.SendMessageW(palette.window, win.WM_VSCROLL, win.SB_BOTTOM, 0);
    try t.expect(palette.shell.viewport.x > 0 and palette.shell.viewport.y > 0);

    var client_bounds: win.RECT = undefined;
    var bottom: win.RECT = undefined;
    try t.expect(win.GetClientRect(palette.window, &client_bounds) != 0);
    try t.expect(win.GetWindowRect(palette.load_defaults, &bottom) != 0);
    _ = win.MapWindowPoints(null, palette.window, @ptrCast(&bottom), 2);
    try t.expect(bottom.left >= 0 and bottom.right <= client_bounds.right);
    try t.expect(bottom.top >= 0 and bottom.bottom <= client_bounds.bottom);

    const expanded_width = palette.shell.dpi.pixels(compact_width + 45);
    const expanded_height = palette.shell.dpi.pixels(palette.layoutPass(compact_width, 0, false) + 64);
    try t.expect(win.SetWindowPos(palette.window, null, 0, 0, expanded_width, expanded_height, flags) != 0);
    try t.expectEqual(@as(i32, 0), palette.shell.viewport.x);
    try t.expectEqual(@as(i32, 0), palette.shell.viewport.y);
    const style: u32 = @bitCast(win.GetWindowLongW(palette.window, win.GWL_STYLE));
    try t.expectEqual(@as(u32, 0), style & (win.WS_HSCROLL | win.WS_VSCROLL));
}

test "desktop: palette defers hidden saves and restores the visible list position" {
    const Probe = struct {
        resets: usize = 0,

        fn observe(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, _: win.UINT_PTR, context: win.DWORD_PTR) callconv(.winapi) win.LRESULT {
            const self: *@This() = @ptrFromInt(context);
            if (message == win.LVM_SETITEMCOUNT) self.resets += 1;
            return win.DefSubclassProc(hwnd, message, wparam, lparam);
        }
    };
    var sink: TestSink = .{};
    var palette: Palette = .{ .shell = .{ .host_port = sink.hostPort() } };
    defer palette.close();
    try palette.open();
    var probe: Probe = .{};
    try t.expect(win.SetWindowSubclass(palette.list, Probe.observe, 97, @intFromPtr(&probe)) != 0);
    defer _ = win.RemoveWindowSubclass(palette.list, Probe.observe, 97);

    var items: [60]storage.Item = undefined;
    var identifiers: [60][16]u8 = undefined;
    for (&items, &identifiers, 0..) |*item, *id, index| {
        const identity = try std.fmt.bufPrint(id, "fixture-{d}", .{index});
        item.* = .{ .id = identity, .name = identity, .text = "before", .slot = 0 };
    }
    var previous = try storage.Snapshot.clone(t.allocator, .{ .shared_items = &items});
    var previous_alive = true;
    defer if (previous_alive) previous.deinit();
    palette.refreshSnapshot(&previous, "");
    _ = win.ShowWindow(palette.window, win.SW_SHOWNOACTIVATE);
    palette.setSelectedIndex(40);
    palette.selectionChanged();
    palette.scrollToTopIndex(12);
    try t.expectEqual(@as(win.LRESULT, 12), win.SendMessageW(palette.list, win.LVM_GETTOPINDEX, 0, 0));

    _ = win.ShowWindow(palette.window, win.SW_HIDE);
    previous.deinit();
    previous_alive = false;
    var latest = items;
    std.mem.swap(storage.Item, &latest[12], &latest[20]);
    latest[40].text = "saved while hidden";
    var next_snap = try storage.Snapshot.clone(t.allocator, .{ .shared_items = &latest});
    defer next_snap.deinit();
    palette.deferHiddenRefreshSnapshot(&next_snap, "");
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
    try t.expectEqual(@as(win.LRESULT, 20), win.SendMessageW(palette.list, win.LVM_GETTOPINDEX, 0, 0));

    latest[20].id = "replacement-id";
    var third_snap = try storage.Snapshot.clone(t.allocator, .{ .shared_items = &latest});
    defer third_snap.deinit();
    defer palette.clearSnapshot();
    palette.refreshSnapshot(&third_snap, "");
    try t.expectEqual(@as(usize, 3), probe.resets);
    try t.expectEqual(@as(win.LRESULT, 20), win.SendMessageW(palette.list, win.LVM_GETTOPINDEX, 0, 0));
    try t.expectEqualStrings("fixture-40", (palette.selectedRow() orelse return error.LostPaletteSelection).item.id);
}

test "desktop: palette searches beyond the visible 500 rows and retains the selected ID after reorder" {
    var memory = std.heap.ArenaAllocator.init(t.allocator);
    defer memory.deinit();
    var palette: Palette = .{};
    defer palette.close();
    var ts = TestSnap.init();
    defer ts.deinit(&palette);
    try palette.open();
    var items: [502]storage.Item = undefined;
    for (&items, 0..) |*item, index| item.* = .{
        .id = try std.fmt.allocPrint(memory.allocator(), "item-{d}", .{index}),
        .name = "共通の弾幕",
        .text = "前の検索対象",
    };
    items[501].name = "A";
    items[501].text = "末尾の弾幕👏";
    ts.refresh(&palette, .{ .shared_items = &items});
    try t.expectEqual(@as(usize, 500), palette.rows.len);
    _ = win.SendMessageW(palette.sort_selector, win.CB_SETCURSEL, @intFromEnum(SortOrder.name_text_asc), 0);
    palette.changeSort();
    try t.expectEqual(@as(usize, 500), palette.rows.len);
    for (palette.rows[0..palette.rows.len]) |row| try t.expect(!std.mem.eql(u8, row.item.id, "item-501"));
    windows.setText(palette.search, "末尾");
    try t.expectEqual(@as(usize, 1), palette.rows.len);
    try t.expectEqualStrings("item-501", palette.selectedRow().?.item.id);
    std.mem.swap(storage.Item, &items[0], &items[501]);
    windows.setText(palette.search, "");
    ts.refresh(&palette, .{ .shared_items = &items});
    try t.expectEqualStrings("item-501", palette.selectedRow().?.item.id);
}

test "desktop: filtering away an explicit palette selection requires a new choice" {
    var palette: Palette = .{};
    defer palette.close();
    var ts = TestSnap.init();
    defer ts.deinit(&palette);
    try palette.open();
    ts.refresh(&palette, .{ .shared_items = &.{
        .{ .id = "a", .name = "alpha", .text = "first" },
        .{ .id = "b", .name = "beta", .text = "second" },
    } });
    palette.operationButtons(true, false);
    try t.expectEqualStrings("a", palette.selectedRow().?.item.id);
    // Clicking the already highlighted row also makes it an explicit choice.
    // Post WM_LBUTTONUP first so SysListView32's DragDetect loop resolves immediately.
    const first_row_point = 4 | (4 << 16);
    _ = win.PostMessageW(palette.list, win.WM_LBUTTONUP, 0, first_row_point);
    _ = win.SendMessageW(palette.list, win.WM_LBUTTONDOWN, win.MK_LBUTTON, first_row_point);
    try t.expect(palette.selection_intent == .explicit);
    palette.setSelectedIndex(1);

    windows.setText(palette.search, "alpha");
    try t.expect(palette.selectedRow() == null);
    try t.expect(win.IsWindowEnabled(palette.insert_button) == 0);
    try t.expect(win.GetWindowTextLengthW(palette.preview) == 0);
    try h.expectWindowTextContains(palette.search_hint, "弾幕を選び直してください。");
    windows.setText(palette.search, "");
    try t.expect(palette.selectedRow() == null);

    palette.setSelectedIndex(0);
    try t.expectEqualStrings("a", palette.selectedRow().?.item.id);
    try t.expect(win.IsWindowEnabled(palette.insert_button) != 0);
}

test "desktop: palette sort preserves native preview and action identities in all five orders" {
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
            if (message == win.LVM_SETITEMCOUNT and self.switch_on_add) {
                self.switch_on_add = false;
                chooseOrder(self.palette, .key_desc);
                self.saw_pending = self.palette.refresh_state.items_coalescer.pending and self.palette.isRefreshing();
            }
            return win.DefSubclassProc(hwnd, message, wparam, lparam);
        }

        fn dispatch(ctx: *anyopaque, cmd: host_bridge.HostCommand) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (cmd) {
                .palette_insert => |index| {
                    self.inputs += 1;
                    self.input = if (index < self.palette.rows.len) self.palette.rows[index] else null;
                },
                .palette_manage => {
                    self.edits += 1;
                    self.edited = self.palette.selectedRow();
                },
                else => {},
            }
        }
    };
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
        .profiles = &.{.{ .id = "caster", .name = "配信者テスト", .items = &profile}},
        .shared_items = &shared,
        .preferences = .{ .auto_mode = false, .input_profile_id = "caster" },
    };
    var palette: Palette = .{};
    var probe: Probe = .{ .palette = &palette };
    palette.shell.host_port = .{ .context = &probe, .command_fn = Probe.dispatch };
    defer palette.close();
    var ts = TestSnap.init();
    defer ts.deinit(&palette);
    try palette.open();
    ts.refresh(&palette, data);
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
        try t.expectEqual(@as(win.LRESULT, 5), win.SendMessageW(palette.list, win.LVM_GETITEMCOUNT, 0, 0));
        for (positions, 0..) |fixture_index, index| {
            const fixture = fixtures[fixture_index];
            var native: [80]u16 = undefined;
            var lv_text = std.mem.zeroes(win.LVITEMW);
            lv_text.pszText = &native;
            lv_text.cchTextMax = native.len;
            const length = win.SendMessageW(palette.list, win.LVM_GETITEMTEXTW, index, @bitCast(@intFromPtr(&lv_text)));
            try t.expect(length > 0 and length < native.len);
            const caption = try std.unicode.utf16LeToUtf8Alloc(t.allocator, native[0..@intCast(length)]);
            defer t.allocator.free(caption);
            try t.expectEqualStrings(fixture.text, caption);
            palette.setSelectedIndex(index);
            try h.expectWindowText(palette.preview, fixture.row.text);
            Probe.command(&palette, .manage, win.BN_CLICKED);
            try t.expectEqualStrings(fixture.scope, probe.edited.?.profile_id);
            try t.expectEqualStrings(fixture.row.id, probe.edited.?.item.id);
            ts.refresh(&palette, data);
            try t.expectEqualStrings(fixture.row.id, palette.selectedRow().?.item.id);
            const before = probe.inputs;
            Probe.command(&palette, .insert, win.BN_CLICKED);
            try t.expectEqual(before + 1, probe.inputs);
            try t.expectEqualStrings(fixture.row.id, probe.input.?.item.id);
            try t.expectEqualStrings(fixture.row.text, probe.input.?.item.text);
        }
    }
    try t.expectEqual(@as(usize, 25), probe.edits);
    try t.expectEqualStrings("caster", palette.visibleProfileId());

    try t.expect(win.SetWindowSubclass(palette.list, Probe.observeList, 74, @intFromPtr(&probe)) != 0);
    defer _ = win.RemoveWindowSubclass(palette.list, Probe.observeList, 74);
    probe.switch_on_add = true;
    Probe.chooseOrder(&palette, .name_text_asc);
    try t.expect(probe.saw_pending and !probe.switch_on_add and !palette.hasRefreshFailure());
    try t.expectEqual(SortOrder.key_desc, palette.sort_order);
    try t.expectEqualStrings("shared-a", palette.rows[0].item.id);

    var alternate = data;
    alternate.profiles = &.{.{ .id = "caster", .name = "Alpha Caster", .items = &profile}};
    ts.refresh(&palette, alternate);
    Probe.chooseOrder(&palette, .scope_asc);
    try t.expectEqualStrings("profile-z", palette.rows[0].item.id);
    try t.expectEqualStrings("case-item", palette.rows[1].item.id);
    try t.expectEqualStrings("shared-a", palette.rows[2].item.id);
    Probe.chooseOrder(&palette, .saved);
    for (fixtures, palette.rows[0..palette.rows.len]) |fixture, row|
        try t.expectEqualStrings(fixture.row.id, row.item.id);
}

test "desktop: palette defers reentrant search and publishes matching native text and identity" {
    const Probe = struct {
        palette: *Palette,
        ts: *TestSnap,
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
            const actual = windows.text(hwnd, t.allocator) catch return false;
            defer t.allocator.free(actual);
            return std.mem.eql(u8, expected, actual);
        }

        fn observeList(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, _: win.UINT_PTR, reference: win.DWORD_PTR) callconv(.winapi) win.LRESULT {
            const self: *@This() = @ptrFromInt(reference);
            if (message == win.LVM_SETITEMCOUNT) {
                if (self.reject and wparam != 0) return 0;
                if (self.trigger != 0) {
                    self.appends += 1;
                    if (self.appends == self.trigger) {
                        self.trigger = 0;
                        self.calls += 1;
                        self.updating = self.palette.isRefreshing();
                        self.count_before = self.palette.rows.len;
                        if (self.replacement) |data| self.ts.refresh(self.palette, data);
                        windows.setText(self.palette.search, "intermediate");
                        windows.setText(self.palette.search, "latest");
                        command(self.palette, .insert, win.BN_CLICKED);
                        command(self.palette, .manage, win.BN_CLICKED);
                        self.palette.selectionChanged();
                        self.selected_during = self.palette.selectedRow() != null;
                        self.preview_unchanged = textMatches(self.palette.preview, "prior body");
                        self.count_after = self.palette.rows.len;
                        if (self.stale_failure) return 0;
                    }
                }
            }
            return win.DefSubclassProc(hwnd, message, wparam, lparam);
        }

        fn dispatch(ctx: *anyopaque, cmd: host_bridge.HostCommand) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (cmd) {
                .palette_insert => |index| {
                    self.inputs += 1;
                    if (index < self.palette.rows.len) self.input_id = self.palette.rows[index].item.id;
                },
                .palette_manage => {
                    self.edits += 1;
                    if (self.palette.selectedRow()) |row| self.edit_id = row.item.id;
                },
                else => {},
            }
        }
    };
    for ([_]struct { total: usize, trigger: usize, stale_failure: bool }{
        .{ .total = 4, .trigger = 1, .stale_failure = false },
        .{ .total = 504, .trigger = 1, .stale_failure = true },
    }) |sample| {
        var palette: Palette = .{};
        var ts = TestSnap.init();
        defer ts.deinit(&palette);
        var probe: Probe = .{ .palette = &palette, .ts = &ts, .stale_failure = sample.stale_failure };
        palette.shell.host_port = .{ .context = &probe, .command_fn = Probe.dispatch };
        defer palette.close();
        try palette.open();
        try t.expect(win.SetWindowSubclass(palette.list, Probe.observeList, 63, @intFromPtr(&probe)) != 0);
        defer _ = win.RemoveWindowSubclass(palette.list, Probe.observeList, 63);
        var ids = std.heap.ArenaAllocator.init(t.allocator);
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
            probe.replacement = .{ .shared_items = &replacement};
        }
        ts.refresh(&palette, .{ .shared_items = items[0..sample.total]});
        try t.expectEqual(@min(sample.total, 500), palette.rows.len);
        try t.expectEqual(@as(win.LRESULT, @intCast(palette.rows.len)), win.SendMessageW(palette.list, win.LVM_GETITEMCOUNT, 0, 0));
        windows.setText(palette.search, "prior");
        try t.expect(Probe.textMatches(palette.preview, "prior body"));
        probe.trigger = sample.trigger;
        windows.setText(palette.search, "earlier");
        try t.expectEqual(@as(usize, 1), probe.calls);
        try t.expect(probe.updating and !probe.selected_during and probe.preview_unchanged);
        try t.expect(probe.count_before == 1 and probe.count_after == 1);
        try t.expect(probe.inputs == 0 and probe.edits == 0);
        try t.expect(!palette.hasRefreshFailure() and !palette.isRefreshing());
        try t.expectEqual(@as(usize, 1), palette.rows.len);
        try t.expectEqual(@as(win.LRESULT, 1), win.SendMessageW(palette.list, win.LVM_GETITEMCOUNT, 0, 0));
        var label: [80]u16 = undefined;
        var lv_label = std.mem.zeroes(win.LVITEMW);
        lv_label.pszText = &label;
        lv_label.cchTextMax = label.len;
        const length = win.SendMessageW(palette.list, win.LVM_GETITEMTEXTW, 0, @bitCast(@intFromPtr(&lv_label)));
        try t.expect(length > 0 and length < label.len);
        try t.expectEqualSlices(u16, windows.wide("共通　latest"), label[0..@intCast(length)]);
        try t.expectEqualStrings("latest-id", palette.selectedRow().?.item.id);
        try t.expect(Probe.textMatches(palette.preview, "same body"));
        Probe.command(&palette, .insert, win.BN_CLICKED);
        Probe.command(&palette, .manage, win.BN_CLICKED);
        try t.expect(probe.inputs == 1 and probe.edits == 1);
        try t.expectEqualStrings("latest-id", probe.input_id);
        try t.expectEqualStrings("latest-id", probe.edit_id);

        probe.reject = true;
        windows.setText(palette.search, "earlier");
        try t.expect(palette.hasRefreshFailure() and !palette.isRefreshing() and palette.selectedRow() == null);
        try t.expectEqual(@as(win.LRESULT, 0), win.SendMessageW(palette.list, win.LVM_GETITEMCOUNT, 0, 0));
        Probe.command(&palette, .insert, win.BN_CLICKED);
        try t.expectEqual(@as(usize, 1), probe.inputs);
        probe.reject = false;
        windows.setText(palette.search, "latest");
        try t.expect(!palette.hasRefreshFailure() and win.IsWindowEnabled(palette.insert_button) != 0);
        Probe.command(&palette, .insert, win.BN_CLICKED);
        try t.expectEqual(@as(usize, 2), probe.inputs);
        try t.expectEqualStrings("latest-id", probe.input_id);
    }
}

test "desktop: resetting the imported library clears the native search and drops the old selection" {
    var palette: Palette = .{};
    defer palette.close();
    try palette.open();
    var old = try storage.Snapshot.clone(allocator, .{ .shared_items = &.{.{ .id = "old-item", .name = "old", .text = "old text" }} });
    palette.refreshSnapshot(&old, "");
    windows.setText(palette.search, "stale search");
    old.deinit();
    palette.selected_id.clearRetainingCapacity();
    try palette.selected_id.appendSlice(allocator, "old-item");
    palette.resetSearch();
    try t.expectEqual(@as(c_int, 0), win.GetWindowTextLengthW(palette.search));
    try t.expect(palette.selected_id.items.len == 0);
}

test "desktop: palette keeps dropdown open Escape scoped, matches visual Tab order, and updates on WM_DPICHANGED" {
    var palette: Palette = .{};
    defer palette.close();
    try palette.open();
    palette.show();
    _ = win.EnableWindow(palette.stop_button, 1);

    // Visual Tab order: manage_button -> reaction_menu_button -> reaction_kind ... start_button -> stop_button
    try t.expectEqual(palette.reaction_menu_button, win.GetNextDlgTabItem(palette.window, palette.manage_button, 0));
    try t.expectEqual(palette.reaction_kind, win.GetNextDlgTabItem(palette.window, palette.reaction_menu_button, 0));
    try t.expectEqual(palette.stop_button, win.GetNextDlgTabItem(palette.window, palette.start_button, 0));

    // Read-only multiline preview must not trap Tab under ComCtl32 v6.
    var tab_msg = h.keyDownMsg(palette.preview, win.VK_TAB);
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
    h.sendDpiChanged(palette.window, 192, 1160, 1330);
    try t.expectEqual(@as(u32, 192), palette.shell.dpi.value);
    try t.expect(palette.shell.font.handle != null and palette.shell.font.handle != old_font);

    // Escape closes dropdown instead of the palette window when a ComboBox is dropped down
    _ = win.SetFocus(palette.mode);
    _ = win.SendMessageW(palette.mode, win.CB_SHOWDROPDOWN, 1, 0);
    var escape = h.keyDownMsg(palette.mode, win.VK_ESCAPE);
    try t.expect(win.SendMessageW(palette.mode, win.CB_GETDROPPEDSTATE, 0, 0) != 0);
    try t.expect(!windows.shouldCloseOnEscape(&escape));
    try t.expect(!palette.filterMessageForRoot(palette.window, &escape));
    try t.expect(win.IsWindowVisible(palette.window) != 0);
    _ = win.SendMessageW(palette.mode, win.CB_SHOWDROPDOWN, 0, 0);
    try t.expect(windows.shouldCloseOnEscape(&escape));
    try t.expect(palette.filterMessageForRoot(palette.window, &escape));
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowVisible(palette.window));
}

test "desktop: palette executes primary insert on Enter from search and clears settings notice on close" {
    var sink: TestSink = .{};

    var palette: Palette = .{ .shell = .{ .host_port = sink.hostPort() } };
    defer palette.close();
    var ts = TestSnap.init();
    defer ts.deinit(&palette);
    try palette.open();
    const items = [_]storage.Item{.{ .id = "i1", .name = "拍手", .text = "👏👏👏" }};
    ts.refresh(&palette, .{ .shared_items = &items});
    palette.show();

    try t.expectEqual(windows.defaultButtonResult(@intFromEnum(Id.insert)), win.SendMessageW(palette.window, win.DM_GETDEFID, 0, 0));
    var enter = h.keyDownMsg(palette.search, windows.core.VK_RETURN);
    try t.expect(palette.filterMessageForRoot(palette.window, &enter));
    try t.expectEqual(@as(usize, 1), sink.insert_count);
    try t.expectEqual(@as(?usize, 0), sink.last_insert_index);

    // Double-clicking a virtual ListView row triggers NM_DBLCLK -> insert.
    const row_point: win.LPARAM = 8 | (8 << 16);
    _ = win.PostMessageW(palette.list, win.WM_LBUTTONUP, 0, row_point);
    _ = win.SendMessageW(palette.list, win.WM_LBUTTONDBLCLK, win.MK_LBUTTON, row_point);
    try t.expectEqual(@as(usize, 2), sink.insert_count);
    try t.expectEqual(@as(?usize, 0), sink.last_insert_index);

    // Normal SysListView32 native LVM_FINDITEMW matches displayed row text and returns -1 on mismatch.
    const find_items = [_]storage.Item{
        .{ .id = "f1", .name = "Alpha", .text = "a" },
        .{ .id = "f2", .name = "Beta", .text = "b" },
    };
    ts.refresh(&palette, .{ .shared_items = &find_items});
    var find_info = std.mem.zeroes(win.LVFINDINFOW);
    find_info.flags = win.LVFI_STRING | win.LVFI_PARTIAL | win.LVFI_WRAP;
    find_info.psz = windows.wide("共通　Be").ptr;
    try t.expectEqual(@as(win.LRESULT, 1), win.SendMessageW(palette.list, win.LVM_FINDITEMW, @bitCast(@as(isize, -1)), @bitCast(@intFromPtr(&find_info))));
    find_info.psz = windows.wide("nonexistent").ptr;
    try t.expectEqual(@as(win.LRESULT, -1), win.SendMessageW(palette.list, win.LVM_FINDITEMW, @bitCast(@as(isize, -1)), @bitCast(@intFromPtr(&find_info))));

    palette.loadReactionDefaults(.{});
    try t.expect(palette.settings_banner.isVisible());
    _ = win.SendMessageW(palette.window, win.WM_CLOSE, 0, 0);
    try t.expect(!palette.settings_banner.isVisible());
}

test "desktop: newly opened Palette disables stop_button while idle and syncs deferred button state on show" {
    var palette: Palette = .{};
    defer palette.close();
    try palette.open();
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowEnabled(palette.stop_button));
    try t.expect(!palette.stop_active);
    // While hidden, operationButtons records desired state without touching hidden Win32 controls.
    palette.operationButtons(true, true);
    try t.expect(palette.stop_active);
    try t.expect(palette.refresh_state.buttons_sync_pending);
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowEnabled(palette.stop_button));
    // Showing flushes deferred button state immediately on the show edge.
    palette.show();
    try t.expect(!palette.refresh_state.buttons_sync_pending);
    try t.expect(win.IsWindowEnabled(palette.stop_button) != 0);
    // While visible, operationButtons applies immediately.
    palette.operationButtons(true, false);
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowEnabled(palette.stop_button));
    try t.expect(!palette.stop_active);
}

test "desktop: external WM_NCDESTROY on Palette resets state, releases shell/rows, and allows reopen" {
    var palette: Palette = .{};
    defer palette.close();
    var ts = TestSnap.init();
    defer ts.deinit(&palette);
    try palette.open();
    const items = [_]storage.Item{.{ .id = "ext-1", .name = "外部破棄", .text = "本文" }};
    ts.refresh(&palette, .{ .shared_items = &items});
    try t.expect(palette.window != null and palette.shell.font.handle != null and palette.rows_storage != null);
    _ = win.DestroyWindow(palette.window);
    try t.expect(palette.window == null);
    try t.expect(palette.shell.font.handle == null);
    try t.expect(palette.rows_storage == null);
    try palette.open();
    try t.expect(palette.window != null and win.IsWindow(palette.window) != 0);
}
