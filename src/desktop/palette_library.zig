//! Palette-hosted library management operations (item/profile CRUD, slot assignment,
//! context menus, confirmation dialogs, and modal `Editor` lifecycle).
const std = @import("std");
const editor_ui = @import("management_editor.zig");
const storage = @import("storage");
const windows = @import("desktop_win");
const library_view = @import("desktop_core").library_view;
const host_bridge = @import("host_bridge.zig");
const modal_shell = @import("modal_shell.zig");
const messages = @import("messages.zig");
const win = windows.api;
const allocator = windows.heap;
const wide = windows.wide;

pub const Editor = editor_ui.Editor;
pub const StorageContext = editor_ui.StorageContext;
pub const ChannelRequest = editor_ui.ChannelRequest;
pub const ParentRestore = editor_ui.ParentRestore;
pub const editor_class = editor_ui.class_name;

pub const parent_restore_notice = "親画面を有効にできませんでした。操作をやり直してください。";
pub const channel_lookup_notice = "チャンネルを確認しています…";
pub const confirmationName = library_view.confirmationName;
pub const savedViewWarning = library_view.savedViewWarning;

pub const LibraryEvent = union(enum) {
    status: []const u8,
    operation_error: []const u8,
    parent_restore_fault: []const u8,
    refresh_warning: []const u8,
    channel_lookup: []const u8,
    save_success: []const u8,
    select_item: []const u8,
    select_profile: []const u8,
    focus_list,
    open_shortcuts,
    insert_selected,
    update_actions,
};

pub const LibraryHost = struct {
    port: host_bridge.EventPort(LibraryEvent),
    parent_ptr: *const win.HWND,
    host_port_ptr: *const ?host_bridge.HostPort,

    pub fn parent(self: LibraryHost) win.HWND {
        return self.parent_ptr.*;
    }

    pub fn hostPort(self: LibraryHost) ?host_bridge.HostPort {
        return self.host_port_ptr.*;
    }

    pub fn send(self: LibraryHost, event: LibraryEvent) void {
        self.port.send(event);
    }
};

pub const PaletteLibrary = struct {
    storage: ?StorageContext = null,
    dialog: Editor = .{},
    confirm_depth: u8 = 0,
    parent_restore: ?ParentRestore = null,
    restoring_parent: bool = false,
    lookup_notice_active: bool = false,
    host: ?LibraryHost = null,

    pub fn registerEditorClass() !void {
        if (!windows.registerClass(editor_class, editor_ui.procedure)) return error.RegisterEditorWindow;
    }

    pub fn bindHost(self: *PaletteLibrary, host: LibraryHost) void {
        self.host = host;
    }

    pub fn attachStorage(self: *PaletteLibrary, db: *storage.Store, snapshot: *storage.Snapshot) void {
        self.storage = .{ .db = db, .snapshot = snapshot };
    }

    pub fn clearStorage(self: *PaletteLibrary) void {
        self.storage = null;
    }

    pub fn close(self: *PaletteLibrary) void {
        self.dialog.close();
        self.confirm_depth = 0;
        self.parent_restore = null;
        self.restoring_parent = false;
        self.lookup_notice_active = false;
        self.host = null;
    }

    fn send(self: *const PaletteLibrary, event: LibraryEvent) void {
        if (self.host) |h| h.send(event);
    }

    fn parentHwnd(self: *const PaletteLibrary) win.HWND {
        return if (self.host) |h| h.parent() else null;
    }

    fn hostPort(self: *const PaletteLibrary) ?host_bridge.HostPort {
        return if (self.host) |h| h.hostPort() else null;
    }

    pub fn editorGeneration(self: *const PaletteLibrary) u64 {
        return self.dialog.lifecycle.generation;
    }

    pub fn finishAsyncLinkSave(
        self: *PaletteLibrary,
        request_window: win.HWND,
        request_generation: u64,
        target: []const u8,
        display_name: []const u8,
        result: anyerror!*const ChannelRequest,
    ) void {
        self.dialog.finishAsyncLinkSave(request_window, request_generation, target, display_name, result);
    }

    pub fn isConfirming(self: *const PaletteLibrary) bool {
        return self.confirm_depth != 0;
    }

    pub fn isEditing(self: *const PaletteLibrary) bool {
        return self.dialog.isActive() or self.confirm_depth != 0;
    }

    pub fn activeDialogWindow(self: *const PaletteLibrary) win.HWND {
        return self.dialog.hwnd();
    }

    pub fn filterMessageForRoot(self: *PaletteLibrary, root: win.HWND, message: *win.MSG) bool {
        if (self.dialog.hwnd() != null and self.dialog.hwnd() == root) {
            return self.dialog.filterMessageForRoot(root, message);
        }
        return false;
    }

    pub fn raiseEditor(self: *const PaletteLibrary, parent: win.HWND) bool {
        const owner = self.dialog.hwnd() orelse if (self.isConfirming()) parent else return false;
        windows.recallOwnedWindow(owner);
        return true;
    }

    pub fn retryParentRestore(self: *PaletteLibrary) bool {
        const request = self.parent_restore orelse return true;
        if (request.parent != self.parentHwnd() or self.dialog.lifecycle.generation != request.generation) {
            self.parent_restore = null;
            return true;
        }
        if (self.restoring_parent) return false;
        self.restoring_parent = true;
        defer self.restoring_parent = false;
        if (!modal_shell.ModalDialogShell.tryEnableParent(request.parent)) {
            self.send(.{ .parent_restore_fault = parent_restore_notice });
            return false;
        }
        self.parent_restore = null;
        self.send(.{ .parent_restore_fault = "" });
        return true;
    }

    pub fn editAllowed(self: *const PaletteLibrary) bool {
        if (self.storage == null) return false;
        if (self.hostPort()) |port| return port.query(.library_edit_allowed);
        return true;
    }

    pub fn editorHost(self: *PaletteLibrary) editor_ui.EditorHost {
        const dispatch = struct {
            fn call(raw: *anyopaque, action: editor_ui.EditorAction) bool {
                const lib: *PaletteLibrary = @ptrCast(@alignCast(raw));
                switch (action) {
                    .is_confirming => return lib.isConfirming(),
                    .edit_allowed => return lib.editAllowed(),
                    .confirm => |c| return lib.confirm(c.owner, c.message, c.title),
                    .update_actions => lib.send(.update_actions),
                    .show_error => |err| lib.showError(err),
                    .parent_restore_needed => |req| {
                        if (req.parent == lib.parentHwnd() and lib.dialog.lifecycle.generation == req.generation) {
                            lib.parent_restore = req;
                            lib.send(.{ .parent_restore_fault = parent_restore_notice });
                        }
                    },
                    .cancelled => {
                        lib.clearChannelLookupNotice();
                        lib.send(.update_actions);
                    },
                    .focus_returned => lib.send(.focus_list),
                    .committed => |c| {
                        lib.clearChannelLookupNotice();
                        if (c.selection.len != 0) lib.send(.{ .select_item = c.selection });
                        lib.publishChange("保存しました。");
                        if (c.editing_scope) |scope| {
                            if (scope.len != 0 and c.selection.len == 0) {
                                lib.send(.{ .select_profile = scope });
                            }
                        }
                    },
                }
                return false;
            }
        }.call;
        return .{
            .port = .{ .ctx = self, .dispatch = dispatch },
            .parent = self.parentHwnd(),
            .storage = self.storage,
            .host_port = self.hostPort(),
        };
    }

    pub fn showError(self: *PaletteLibrary, failure: anyerror) void {
        self.clearChannelLookupNotice();
        const msg = switch (failure) {
            error.ChannelMissing => "先にYouTubeの動画を開いたブラウザーを前面にしてください。",
            else => messages.managementChannelError(failure) orelse messages.managementSaveError(failure),
        };
        if (self.dialog.hwnd() != null) {
            self.dialog.setStatus(msg);
        } else {
            self.send(.{ .operation_error = msg });
        }
    }

    pub fn confirm(self: *PaletteLibrary, owner: win.HWND, message: [:0]const u16, title: [:0]const u16) bool {
        self.confirm_depth +|= 1;
        defer if (self.confirm_depth > 0) {
            self.confirm_depth -= 1;
        };
        return modal_shell.ModalDialogShell.confirmWithPort(
            self.hostPort(),
            .library_confirm,
            owner,
            message,
            title,
            win.MB_YESNO | win.MB_DEFBUTTON2 | win.MB_ICONQUESTION,
        );
    }

    fn confirmMessage(self: *PaletteLibrary, message: []const u8, title: [:0]const u16) !bool {
        var stack = std.heap.stackFallback(512, allocator);
        const scratch = stack.get();
        const utf16 = try std.unicode.utf8ToUtf16LeAllocZ(scratch, message);
        defer scratch.free(utf16);
        return self.confirm(self.parentHwnd(), utf16, title);
    }

    fn trackMenu(self: *PaletteLibrary, anchor: win.HWND, menu: win.HMENU) usize {
        const port = self.hostPort();
        if (port) |p| p.send(.{ .library_popup = true });
        defer if (port) |p| p.send(.{ .library_popup = false });
        return windows.trackAnchoredPopupMenu(self.parentHwnd(), anchor, menu, 0);
    }

    fn publishChange(self: *PaletteLibrary, success: []const u8) void {
        const palette_failed = if (self.hostPort()) |port| port.query(.library_changed) else false;
        self.send(.{ .refresh_warning = savedViewWarning(palette_failed) orelse "" });
        self.send(.{ .save_success = success });
        self.send(.update_actions);
    }

    fn canStartMutation(self: *PaletteLibrary) bool {
        if (!self.retryParentRestore()) return false;
        if (self.isEditing() or !self.editAllowed()) return false;
        return self.storage != null;
    }

    pub fn addItem(self: *PaletteLibrary, target_scope: []const u8) void {
        if (!self.canStartMutation()) return;
        self.dialog.openAt(self.editorHost(), .add_item, null, target_scope) catch |err| self.showError(err);
    }

    pub fn editItem(self: *PaletteLibrary, scope: []const u8, item: storage.Item) void {
        if (!self.canStartMutation()) return;
        self.dialog.openAt(self.editorHost(), .edit_item, item, scope) catch |err| self.showError(err);
    }

    pub fn openMoveDialog(self: *PaletteLibrary, scope: []const u8, item: storage.Item) void {
        if (!self.canStartMutation()) return;
        self.dialog.openAt(self.editorHost(), .move_item, item, scope) catch |err| self.showError(err);
    }

    pub fn duplicateItem(self: *PaletteLibrary, scope: []const u8, item: storage.Item) void {
        if (!self.canStartMutation()) return;
        self.runItemCommand(scope, .{ .duplicate = item.id }) catch |err| self.showError(err);
    }

    pub fn moveItemOrder(self: *PaletteLibrary, scope: []const u8, item: storage.Item, up: bool) void {
        if (!self.canStartMutation()) return;
        const cmd: storage.ItemCommand = if (up) .{ .up = item.id } else .{ .down = item.id };
        self.runItemCommand(scope, cmd) catch |err| self.showError(err);
    }

    pub fn deleteItem(self: *PaletteLibrary, scope: []const u8, item: storage.Item) void {
        if (!self.canStartMutation()) return;
        self.deleteItemImpl(scope, item) catch |err| self.showError(err);
    }

    fn deleteItemImpl(self: *PaletteLibrary, scope: []const u8, item: storage.Item) !void {
        const st = self.storage orelse return;
        const snapshot_version = st.snapshot.version;
        const target_scope = try allocator.dupe(u8, scope);
        defer allocator.free(target_scope);
        const target_id = try allocator.dupe(u8, item.id);
        defer allocator.free(target_id);
        const profile = st.snapshot.data.findProfile(target_scope);
        var name_buffer: [323]u8 = undefined;
        var scope_buffer: [323]u8 = undefined;
        const message = try std.fmt.allocPrint(allocator, "弾幕名：{s}\n対象：{s}{s}\n\nこの弾幕を削除します。", .{
            confirmationName(item.name, &name_buffer),
            if (profile == null) "共通の弾幕" else "配信者 — ",
            if (profile) |value| confirmationName(value.name, &scope_buffer) else "",
        });
        defer allocator.free(message);
        if (try self.confirmMessage(message, wide("弾幕を削除")) and
            self.editAllowed() and !self.isEditing() and
            self.storage != null and self.storage.?.snapshot.version == snapshot_version)
        {
            try self.runItemCommand(target_scope, .{ .delete = target_id });
        }
    }

    fn runItemCommand(self: *PaletteLibrary, scope: []const u8, value: storage.ItemCommand) !void {
        const st = self.storage orelse return;
        const selected_id = st.db.applyItem(st.snapshot, scope, value) catch |err| {
            if (err == error.CannotMoveItem and (value == .up or value == .down)) return;
            return err;
        };
        if (selected_id.len != 0) self.send(.{ .select_item = selected_id.slice() });
        self.publishChange(if (value == .delete) "削除しました。" else "保存しました。");
    }

    fn slotOwner(items: []const storage.Item, slot: u8) ?storage.Item {
        const idx = storage.findItemSlot(items, slot) orelse return null;
        return items[idx];
    }

    pub fn runAssignmentMenu(self: *PaletteLibrary, anchor: win.HWND, scope: []const u8, item: storage.Item) void {
        if (!self.canStartMutation()) return;
        self.runAssignmentMenuImpl(anchor, scope, item) catch |err| self.showError(err);
    }

    fn runAssignmentMenuImpl(self: *PaletteLibrary, anchor: win.HWND, scope: []const u8, item: storage.Item) !void {
        const st0 = self.storage orelse return;
        const library = st0.snapshot.acquireLease();
        defer library.release();
        const target_scope = try allocator.dupe(u8, scope);
        defer allocator.free(target_scope);
        const item_id = try allocator.dupe(u8, item.id);
        defer allocator.free(item_id);
        const item_name = try allocator.dupe(u8, item.name);
        defer allocator.free(item_name);
        const item_slot = item.slot;
        const items = try library.itemsFor(target_scope);
        const slots = [2]?storage.Item{
            slotOwner(items, 1),
            slotOwner(items, 2),
        };
        const menu = win.CreatePopupMenu() orelse return error.ManagementMenu;
        defer _ = win.DestroyMenu(menu);
        for (slots, 1..) |current, key| {
            var row_stack = std.heap.stackFallback(1024, allocator);
            const row_alloc = row_stack.get();
            var name_buffer: [131]u8 = undefined;
            const name = if (current) |r| confirmationName(r.name, &name_buffer) else "未割当";
            const escaped = try std.mem.replaceOwned(u8, row_alloc, name, "&", "&&");
            defer row_alloc.free(escaped);
            var move_buffer: [64]u8 = undefined;
            const move_hint = if (item_slot != 0 and item_slot != key)
                try std.fmt.bufPrint(&move_buffer, "（キー{d}が空きます）", .{item_slot})
            else
                "";
            const label = try std.fmt.allocPrint(row_alloc, "弾幕キー {d} に割当{s}\t現在：{s}", .{ key, move_hint, escaped });
            defer row_alloc.free(label);
            const utf16 = try std.unicode.utf8ToUtf16LeAllocZ(row_alloc, label);
            defer row_alloc.free(utf16);
            if (win.AppendMenuW(menu, win.MF_STRING, key, utf16) == 0) return error.ManagementMenu;
        }
        const remove_flags: win.UINT = if (item_slot == 0) win.MF_STRING | win.MF_GRAYED else win.MF_STRING;
        if (win.AppendMenuW(menu, remove_flags, 3, wide("この弾幕の割当を解除")) == 0)
            return error.ManagementMenu;
        _ = win.AppendMenuW(menu, win.MF_SEPARATOR, 0, null);
        if (win.AppendMenuW(menu, win.MF_STRING, 4, wide("キー設定タブを開く")) == 0)
            return error.ManagementMenu;
        const choice = self.trackMenu(anchor, menu);
        if (choice == 4) {
            self.send(.open_shortcuts);
            return;
        }
        const st = self.storage orelse return;
        if (choice == 0 or choice == item_slot or !self.editAllowed() or self.isEditing() or !library.matches(st.snapshot)) return;
        if (choice <= 2) if (slots[choice - 1]) |current| {
            var old_buffer: [323]u8 = undefined;
            var new_buffer: [323]u8 = undefined;
            var move_buffer: [96]u8 = undefined;
            const move_hint = if (item_slot != 0) try std.fmt.bufPrint(&move_buffer, "\r\nキー{d}は未割当になります。", .{item_slot}) else "";
            const message = try std.fmt.allocPrint(allocator, "弾幕キー {d} の割当を変更します。\r\n現在：{s}\r\n変更後：{s}\r\n現在の弾幕の割当は解除されます。{s}", .{
                choice, confirmationName(current.name, &old_buffer), confirmationName(item_name, &new_buffer), move_hint,
            });
            defer allocator.free(message);
            if (!try self.confirmMessage(message, wide("キー割当の変更")) or !self.editAllowed() or self.isEditing() or
                self.storage == null or !library.matches(self.storage.?.snapshot)) return;
        };
        const live = self.storage orelse return;
        const plan = library_view.planSlotAssignment(
            if (slots[0]) |r| r.id else null,
            if (slots[1]) |r| r.id else null,
            item_id,
            item_slot,
            choice,
        );
        if (try live.db.assignSlots(live.snapshot, target_scope, plan.slot1, plan.slot2)) {
            self.send(.{ .select_item = item_id });
            self.publishChange("保存しました。");
        }
    }

    pub fn runItemMenu(
        self: *PaletteLibrary,
        anchor: win.HWND,
        scope: []const u8,
        item: storage.Item,
        can_up: bool,
        can_down: bool,
        can_move: bool,
    ) void {
        if (!self.canStartMutation()) return;
        self.runItemActionPopup(anchor, scope, item, false, false, can_up, can_down, can_move) catch |err| self.showError(err);
    }

    pub fn runCardContextMenu(
        self: *PaletteLibrary,
        scope: []const u8,
        item: storage.Item,
        can_insert: bool,
        can_up: bool,
        can_down: bool,
        can_move: bool,
    ) void {
        if (!self.canStartMutation()) return;
        self.runItemActionPopup(null, scope, item, true, can_insert, can_up, can_down, can_move) catch |err| self.showError(err);
    }

    fn runItemActionPopup(
        self: *PaletteLibrary,
        anchor: win.HWND,
        scope: []const u8,
        item: storage.Item,
        full_context: bool,
        can_insert: bool,
        can_up: bool,
        can_down: bool,
        can_move: bool,
    ) !void {
        const st0 = self.storage orelse return;
        const snapshot_version = st0.snapshot.version;
        const target_scope = try allocator.dupe(u8, scope);
        defer allocator.free(target_scope);
        const item_id = try allocator.dupe(u8, item.id);
        defer allocator.free(item_id);

        const menu = win.CreatePopupMenu() orelse return error.ManagementMenu;
        defer _ = win.DestroyMenu(menu);
        if (full_context) {
            const insert_flags: u32 = if (can_insert) win.MF_STRING else win.MF_STRING | win.MF_GRAYED;
            _ = win.AppendMenuW(menu, insert_flags, 1, wide("チャット欄へ入力"));
            _ = win.AppendMenuW(menu, win.MF_SEPARATOR, 0, null);
            _ = win.AppendMenuW(menu, win.MF_STRING, 2, wide("編集…"));
            _ = win.AppendMenuW(menu, win.MF_STRING, 3, wide("枠に割当…"));
            _ = win.AppendMenuW(menu, win.MF_SEPARATOR, 0, null);
        }
        _ = win.AppendMenuW(menu, win.MF_STRING, 4, wide("複製"));
        _ = win.AppendMenuW(menu, if (can_up) win.MF_STRING else win.MF_STRING | win.MF_GRAYED, 5, wide("上へ"));
        _ = win.AppendMenuW(menu, if (can_down) win.MF_STRING else win.MF_STRING | win.MF_GRAYED, 6, wide("下へ"));
        _ = win.AppendMenuW(menu, if (can_move) win.MF_STRING else win.MF_STRING | win.MF_GRAYED, 7, wide("別の対象へ移動…"));
        _ = win.AppendMenuW(menu, win.MF_SEPARATOR, 0, null);
        _ = win.AppendMenuW(menu, win.MF_STRING, 8, wide("削除…"));

        const choice = self.trackMenu(anchor, menu);
        if (choice == 0) return;
        if (choice == 1) {
            self.send(.insert_selected);
            return;
        }
        const st = self.storage orelse return;
        if (!self.editAllowed() or self.isEditing() or st.snapshot.version != snapshot_version) return;
        const current_items = st.snapshot.data.itemsFor(target_scope) catch return;
        const idx = storage.findItemId(current_items, item_id) orelse return;
        const live_item = current_items[idx];
        switch (choice) {
            2 => try self.dialog.openAt(self.editorHost(), .edit_item, live_item, target_scope),
            3 => try self.runAssignmentMenuImpl(anchor, target_scope, live_item),
            4 => try self.runItemCommand(target_scope, .{ .duplicate = live_item.id }),
            5 => try self.runItemCommand(target_scope, .{ .up = live_item.id }),
            6 => try self.runItemCommand(target_scope, .{ .down = live_item.id }),
            7 => try self.dialog.openAt(self.editorHost(), .move_item, live_item, target_scope),
            8 => try self.deleteItemImpl(target_scope, live_item),
            else => {},
        }
    }

    pub fn runProfileMenu(self: *PaletteLibrary, anchor: win.HWND, active_profile_id: []const u8) void {
        if (!self.canStartMutation()) return;
        self.runProfileMenuImpl(anchor, active_profile_id) catch |err| self.showError(err);
    }

    fn runProfileMenuImpl(self: *PaletteLibrary, anchor: win.HWND, active_profile_id: []const u8) !void {
        const st0 = self.storage orelse return;
        const snapshot_version = st0.snapshot.version;
        const target_scope = try allocator.dupe(u8, active_profile_id);
        defer allocator.free(target_scope);
        const active_profile = if (target_scope.len != 0) st0.snapshot.data.findProfile(target_scope) else null;
        const has_profile = active_profile != null;
        const has_channel = if (active_profile) |p| p.channel.len != 0 else false;

        const menu = win.CreatePopupMenu() orelse return error.ManagementMenu;
        defer _ = win.DestroyMenu(menu);
        _ = win.AppendMenuW(menu, win.MF_STRING, 1, wide("現在のチャンネルと連携…"));
        _ = win.AppendMenuW(menu, win.MF_STRING, 2, wide("配信者を追加…"));
        _ = win.AppendMenuW(menu, win.MF_SEPARATOR, 0, null);
        const prof_flags: u32 = if (has_profile) win.MF_STRING else win.MF_STRING | win.MF_GRAYED;
        const unbind_flags: u32 = if (has_channel) win.MF_STRING else win.MF_STRING | win.MF_GRAYED;
        _ = win.AppendMenuW(menu, prof_flags, 3, wide("名前を変更…"));
        _ = win.AppendMenuW(menu, unbind_flags, 4, wide("チャンネル連携を解除"));
        _ = win.AppendMenuW(menu, prof_flags, 5, wide("配信者と弾幕を削除…"));

        const choice = self.trackMenu(anchor, menu);
        const st = self.storage orelse return;
        if (choice == 0 or !self.editAllowed() or self.isEditing() or st.snapshot.version != snapshot_version) return;
        switch (choice) {
            1 => {
                self.startChannelLookup(target_scope);
            },
            2 => try self.dialog.openAt(self.editorHost(), .add_profile, null, target_scope),
            3 => if (has_profile) try self.dialog.openAt(self.editorHost(), .rename_profile, null, target_scope),
            4 => if (has_channel) {
                _ = try st.db.applyProfile(st.snapshot, .{ .unbind = target_scope });
                self.publishChange("チャンネル連携を解除しました。");
            },
            5 => if (has_profile) {
                const profile = st.snapshot.data.findProfile(target_scope) orelse return error.ProfileMissing;
                const id = try allocator.dupe(u8, profile.id);
                defer allocator.free(id);
                const item_count = (st.snapshot.data.itemsFor(profile.id) catch &[_]storage.Item{}).len;
                var name_buffer: [323]u8 = undefined;
                var msg_stack = std.heap.stackFallback(512, allocator);
                const msg_alloc = msg_stack.get();
                const message = try std.fmt.allocPrint(msg_alloc, "配信者：{s}\n削除する弾幕：{d}件\n\nこの配信者と配信者別の弾幕を削除します。", .{
                    confirmationName(profile.name, &name_buffer), item_count,
                });
                defer msg_alloc.free(message);
                if (try self.confirmMessage(message, wide("配信者を削除")) and
                    self.editAllowed() and !self.isEditing() and self.storage != null and
                    self.storage.?.snapshot.version == snapshot_version)
                {
                    const live = self.storage.?;
                    _ = try live.db.applyProfile(live.snapshot, .{ .delete = id });
                    self.publishChange("配信者を削除しました。");
                }
            },
            else => {},
        }
    }

    pub fn startChannelLookup(self: *PaletteLibrary, origin_scope: []const u8) void {
        if (!self.canStartMutation()) return;
        if (self.hostPort()) |port| {
            port.send(.{ .library_start_channel_lookup = origin_scope });
        }
    }

    pub fn setChannelLookupNotice(self: *PaletteLibrary) void {
        self.lookup_notice_active = true;
        self.send(.{ .operation_error = "" });
        self.send(.{ .channel_lookup = channel_lookup_notice });
    }

    pub fn clearChannelLookupNotice(self: *PaletteLibrary) void {
        if (self.lookup_notice_active) {
            self.lookup_notice_active = false;
            self.send(.{ .channel_lookup = "" });
        }
    }

    pub fn openResolvedLink(self: *PaletteLibrary, origin: []const u8, candidate: *const ChannelRequest) void {
        self.clearChannelLookupNotice();
        self.dialog.openLinkWithCandidate(self.editorHost(), origin, candidate) catch |failure| {
            self.showError(failure);
        };
    }

    pub fn failChannelLookup(self: *PaletteLibrary, failure: anyerror) void {
        self.showError(failure);
        self.send(.update_actions);
    }
};
