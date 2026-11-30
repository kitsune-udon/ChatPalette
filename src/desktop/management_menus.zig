//! Popup menus and display-text formatting extracted from `management.zig`.
const std = @import("std");
const storage = @import("storage");
const windows = @import("desktop_win");
const win = windows.api;
const allocator = windows.heap;
const wide = windows.wide;

pub fn confirmationName(name: []const u8, buffer: []u8) []const u8 {
    var codepoints = (std.unicode.Utf8View.init(name) catch return "（表示できない名前）").iterator();
    var end: usize = 0;
    for (0..(buffer.len - "…".len) / 4) |_| {
        const part = codepoints.nextCodepointSlice() orelse return buffer[0..end];
        const point = std.unicode.utf8Decode(part) catch unreachable;
        if (point < 0x20 or point == 0x7f or point == 0x85 or point == 0x2028 or point == 0x2029) {
            buffer[end] = ' ';
            end += 1;
        } else {
            @memcpy(buffer[end..][0..part.len], part);
            end += part.len;
        }
    }
    if (codepoints.nextCodepointSlice() != null) {
        @memcpy(buffer[end..][0.."…".len], "…");
        end += "…".len;
    }
    return buffer[0..end];
}

pub fn undoDescription(change: storage.UndoDescription, buffer: []u8) []const u8 {
    const operation: []const u8 = switch (change.operation) {
        .item => |item| switch (item) {
            .add => "弾幕の追加",
            .edit => "弾幕の編集",
            .delete => "弾幕の削除",
            .duplicate => "弾幕の複製",
            .up, .down => "弾幕の並べ替え",
            .move => "弾幕の移動",
        },
        .profile => |profile| switch (profile) {
            .add => "配信者の追加",
            .rename => "配信者名の変更",
            .bind => "チャンネル連携",
            .unbind => "チャンネル連携の解除",
            .delete => "配信者の削除",
        },
        .assignment => "弾幕キーの割当",
    };
    var name_buffer: [99]u8 = undefined;
    const target = if (change.target) |name| confirmationName(name, &name_buffer) else "共通の弾幕";
    return std.fmt.bufPrint(buffer, "{s}の「{s}」", .{ target, operation }) catch operation;
}

pub fn runProfileMenu(mgmt: anytype) !void {
    const snapshot_version = mgmt.snapshot.version;
    const target_scope = try allocator.dupe(u8, mgmt.editingId());
    defer allocator.free(target_scope);
    const menu = win.CreatePopupMenu() orelse return error.ManagementMenu;
    defer _ = win.DestroyMenu(menu);
    const enabled: u32 = if (target_scope.len != 0) win.MF_STRING else win.MF_STRING | win.MF_GRAYED;
    _ = win.AppendMenuW(menu, enabled, 1, wide("名前を変更…"));
    _ = win.AppendMenuW(menu, win.MF_STRING, 2, wide("現在のチャンネルと連携…"));
    _ = win.AppendMenuW(menu, enabled, 3, wide("チャンネル連携を解除"));
    _ = win.AppendMenuW(menu, enabled, 4, wide("配信者と弾幕を削除…"));
    const choice = mgmt.trackMenu(mgmt.profile_menu, menu);
    if (choice == 0 or !mgmt.editAllowed() or mgmt.isEditing() or mgmt.refreshFailed() or
        mgmt.snapshot.version != snapshot_version or !std.mem.eql(u8, mgmt.editingId(), target_scope)) return;
    switch (choice) {
        1 => try mgmt.dialog.openAt(mgmt.editorHost(), .rename_profile, null, target_scope),
        2 => {
            if (mgmt.host_sink) |sink| sink.managementStartChannelLookup(target_scope, false);
        },
        3 => {
            _ = try mgmt.history.profile(mgmt.db, mgmt.snapshot, .{ .unbind = target_scope });
            mgmt.changed(null);
        },
        4 => {
            const profile = mgmt.snapshot.data.findProfile(target_scope) orelse return error.ProfileMissing;
            const id = try allocator.dupe(u8, profile.id);
            defer allocator.free(id);
            const item_count = (mgmt.snapshot.itemsFor(profile.id) catch storage.ScopeItems.empty).len();
            var name_buffer: [323]u8 = undefined;
            var msg_stack = std.heap.stackFallback(512, allocator);
            const msg_alloc = msg_stack.get();
            const message = try std.fmt.allocPrint(msg_alloc, "配信者：{s}\n削除する弾幕：{d}件\n\nこの配信者と配信者別の弾幕を削除します。元に戻すことができます。", .{
                confirmationName(profile.name, &name_buffer), item_count,
            });
            defer msg_alloc.free(message);
            if (try mgmt.confirmMessage(message, wide("配信者を削除")) and mgmt.editAllowed() and
                !mgmt.isEditing() and !mgmt.refreshFailed() and mgmt.snapshot.version == snapshot_version)
            {
                _ = try mgmt.history.profile(mgmt.db, mgmt.snapshot, .{ .delete = id });
                mgmt.changed(null);
            }
        },
        else => {},
    }
}

pub fn runAssignmentMenu(mgmt: anytype, scope: []const u8, item: storage.Item) !void {
    const library = try mgmt.snapshot.retainLibrary();
    defer library.release();
    const slots = [2]?storage.Item{
        if (mgmt.slotOwner(1)) |owner| owner.* else null,
        if (mgmt.slotOwner(2)) |owner| owner.* else null,
    };
    const menu = win.CreatePopupMenu() orelse return error.ManagementMenu;
    defer _ = win.DestroyMenu(menu);
    for (slots, 1..) |current, key| {
        var row_stack = std.heap.stackFallback(1024, allocator);
        const row_alloc = row_stack.get();
        var name_buffer: [131]u8 = undefined;
        const name = if (current) |row| confirmationName(row.name, &name_buffer) else "未割当";
        const escaped = try std.mem.replaceOwned(u8, row_alloc, name, "&", "&&");
        defer row_alloc.free(escaped);
        var move_buffer: [64]u8 = undefined;
        const move_hint = if (item.slot != 0 and item.slot != key)
            try std.fmt.bufPrint(&move_buffer, "（キー{d}が空きます）", .{item.slot})
        else
            "";
        const label = try std.fmt.allocPrint(row_alloc, "弾幕キー {d} に割当{s}\t現在：{s}", .{ key, move_hint, escaped });
        defer row_alloc.free(label);
        const utf16 = try std.unicode.utf8ToUtf16LeAllocZ(row_alloc, label);
        defer row_alloc.free(utf16);
        if (win.AppendMenuW(menu, win.MF_STRING, key, utf16) == 0) return error.ManagementMenu;
    }
    const remove_flags: win.UINT = if (item.slot == 0) win.MF_STRING | win.MF_GRAYED else win.MF_STRING;
    if (win.AppendMenuW(menu, remove_flags, 3, wide("この弾幕の割当を解除")) == 0)
        return error.ManagementMenu;
    _ = win.AppendMenuW(menu, win.MF_SEPARATOR, 0, null);
    if (win.AppendMenuW(menu, win.MF_STRING, 4, wide("ショートカットキーを変更…")) == 0)
        return error.ManagementMenu;
    const choice = mgmt.trackMenu(mgmt.item_buttons[7], menu);
    if (choice == 4) {
        if (mgmt.host_sink) |sink| sink.managementShortcuts();
        return;
    }
    if (choice == 0 or choice == item.slot or !mgmt.editAllowed() or mgmt.isEditing() or mgmt.refreshFailed() or
        !library.matches(mgmt.snapshot) or !std.mem.eql(u8, mgmt.editingId(), scope)) return;
    if (choice <= 2) if (slots[choice - 1]) |current| {
        var old_buffer: [323]u8 = undefined;
        var new_buffer: [323]u8 = undefined;
        var move_buffer: [96]u8 = undefined;
        const move_hint = if (item.slot != 0) try std.fmt.bufPrint(&move_buffer, "\r\nキー{d}は未割当になります。", .{item.slot}) else "";
        const message = try std.fmt.allocPrint(allocator, "弾幕キー {d} の割当を変更します。\r\n現在：{s}\r\n変更後：{s}\r\n現在の弾幕の割当は解除されます。{s}", .{
            choice, confirmationName(current.name, &old_buffer), confirmationName(item.name, &new_buffer), move_hint,
        });
        defer allocator.free(message);
        if (!try mgmt.confirmMessage(message, wide("キー割当の変更")) or !mgmt.editAllowed() or mgmt.isEditing() or mgmt.refreshFailed() or
            !library.matches(mgmt.snapshot) or !std.mem.eql(u8, mgmt.editingId(), scope)) return;
    };
    var ids: [2][]const u8 = .{ "", "" };
    for (slots, &ids) |current, *id| {
        if (current) |row| {
            if (row.slot != item.slot) id.* = row.id;
        }
    }
    if (choice <= 2) ids[choice - 1] = item.id;
    if (try mgmt.history.assign(mgmt.db, mgmt.snapshot, scope, ids[0], ids[1])) {
        mgmt.restoreEditing(scope);
        mgmt.changed(item.id);
    }
}
