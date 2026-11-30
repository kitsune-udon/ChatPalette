const std = @import("std");
const PublishedList = @import("management_list.zig").PublishedList;
const editor_ui = @import("management_editor.zig");
const menus = @import("management_menus.zig");
const storage = @import("storage");
const windows = @import("desktop_win");
const shortcuts = @import("shortcuts.zig");
const ResolveFailure = @import("diagnostics.zig").ResolveFailure;
const messages = @import("app_messages.zig");
const host_bridge = @import("host_bridge.zig");
const interaction = @import("interaction_state.zig");
const viewport = @import("viewport.zig");
const layout_ui = @import("layout.zig");
const window_shell = @import("window_shell.zig");
const WindowShell = window_shell.WindowShell;
const NoticeBanner = window_shell.NoticeBanner;
const virtual_list = @import("virtual_list.zig");
const win = windows.api;
const allocator = windows.heap;
const wide = windows.wide;

pub const wm_back = windows.app_msg.management_back;
pub const wm_edit_allowed = windows.app_msg.management_edit_allowed;
const wm_selection_sync = windows.app_msg.management_selection_sync;
pub const notice_control_id: c_int = @intFromEnum(Id.notice);
pub const confirmationName = menus.confirmationName;
pub const undoDescription = menus.undoDescription;

pub fn savedViewWarning(management_failed: bool, palette_failed: bool) ?[]const u8 {
    if (management_failed and palette_failed) return "保存済みです。管理画面とパレットを更新できませんでした。両方の画面を開き直してください。";
    if (management_failed) return "保存済みです。管理画面を更新できませんでした。管理画面を開き直してください。";
    if (palette_failed) return "保存済みです。パレットを更新できませんでした。パレットを開き直してください。";
    return null;
}

pub const ChannelRequest = editor_ui.ChannelRequest;
pub const view_class = @import("ui_contract").management_class;
pub const editor_class = editor_ui.class_name;

const Button = struct { id: Id, text: [:0]const u16 };
const buttons = [_]Button{
    .{ .id = .add, .text = wide("追加…") },
    .{ .id = .edit, .text = wide("編集…") },
    .{ .id = .duplicate, .text = wide("複製") },
    .{ .id = .delete, .text = wide("削除…") },
    .{ .id = .up, .text = wide("上へ") },
    .{ .id = .down, .text = wide("下へ") },
    .{ .id = .move, .text = wide("別の対象へ移動…") },
    .{ .id = .assignment, .text = wide("枠に割当…") },
};

pub const Id = @import("ui_contract").ManagementId;

const ParentRestore = editor_ui.ParentRestore;
pub const parent_restore_notice = "親画面を有効にできませんでした。管理画面を開き直して再試行してください。";
const Editor = editor_ui.Editor;

pub const Management = struct {
    window: win.HWND = null,
    shell: WindowShell = .{},
    host_sink: ?host_bridge.ManagementSink = null,
    db: *storage.Store = undefined,
    snapshot: *storage.Snapshot = undefined,
    history: *storage.LibraryHistory = undefined,
    editing: ?[]u8 = null,
    selection: ?[]u8 = null,
    published_list: ?*PublishedList = null,
    list_update_failed: bool = false,
    scope_update_failed: bool = false,
    refreshing: bool = false,
    refresh_pending: bool = false,
    publishing_change: bool = false,
    loop_scope: interaction.LoopScope = .{},
    scope: win.HWND = null,
    scope_choices: @import("profile_choices.zig") = .{},
    profile_add: win.HWND = null,
    profile_menu: win.HWND = null,
    list: win.HWND = null,
    manual: win.HWND = null,
    channel: win.HWND = null,
    last_channel_text: windows.CachedText = .{},
    last_channel_buf: [256]u8 = undefined,
    undo_button: win.HWND = null,
    undo_hint: win.HWND = null,
    last_undo_hint: windows.CachedText = .{},
    last_undo_hint_buf: [384]u8 = undefined,
    last_history_revision: ?u64 = null,
    last_applied_edit_allowed: ?bool = null,
    selection_sync_pending: bool = false,
    last_list_width: i32 = 0,
    last_list_dpi: u32 = 0,
    support: win.HWND = null,
    back: win.HWND = null,
    notice: win.HWND = null,
    notice_banner: NoticeBanner = .{},
    notice_buf: [512]u8 = undefined,
    base_notice: ?[]u8 = null,
    notice_base_is_error: bool = false,
    lookup_notice_active: bool = false,
    item_buttons: [buttons.len]win.HWND = @splat(null),
    dialog: Editor = .{},
    parent_restore: ?ParentRestore = null,
    restoring_parent: bool = false,

    const editor_host_vtable: editor_ui.EditorHost.VTable = .{
        .editAllowed = struct {
            fn call(ctx: *anyopaque) bool {
                return @as(*Management, @ptrCast(@alignCast(ctx))).editAllowed();
            }
        }.call,
        .slotOwner = struct {
            fn call(ctx: *anyopaque, slot: u8) ?*const storage.Item {
                return @as(*Management, @ptrCast(@alignCast(ctx))).slotOwner(slot);
            }
        }.call,
        .updateActions = struct {
            fn call(ctx: *anyopaque) void {
                @as(*Management, @ptrCast(@alignCast(ctx))).updateActions();
            }
        }.call,
        .confirm = struct {
            fn call(ctx: *anyopaque, owner: win.HWND, message: [:0]const u16, title: [:0]const u16) bool {
                return @as(*Management, @ptrCast(@alignCast(ctx))).confirmWide(owner, message, title);
            }
        }.call,
        .showError = struct {
            fn call(ctx: *anyopaque, err: anyerror) void {
                @as(*Management, @ptrCast(@alignCast(ctx))).showError(err);
            }
        }.call,
        .noteParentRestoreNeeded = struct {
            fn call(ctx: *anyopaque, request: ParentRestore) void {
                @as(*Management, @ptrCast(@alignCast(ctx))).noteParentRestoreNeeded(request);
            }
        }.call,
        .onEditorFocusReturned = struct {
            fn call(ctx: *anyopaque) void {
                @as(*Management, @ptrCast(@alignCast(ctx))).onEditorFocusReturned();
            }
        }.call,
        .onEditorCommitted = struct {
            fn call(ctx: *anyopaque, editing_scope: ?[]const u8, sel: []const u8, return_to_palette: bool) void {
                @as(*Management, @ptrCast(@alignCast(ctx))).onEditorCommitted(editing_scope, sel, return_to_palette);
            }
        }.call,
        .onEditorCancelled = struct {
            fn call(ctx: *anyopaque, return_to_palette: bool) void {
                @as(*Management, @ptrCast(@alignCast(ctx))).onEditorCancelled(return_to_palette);
            }
        }.call,
    };

    pub fn editorHost(self: *Management) editor_ui.EditorHost {
        return .{
            .ctx = self,
            .storage = .{
                .db = self.db,
                .snapshot = self.snapshot,
                .history = self.history,
            },
            .window_ptr = &self.window,
            .host_sink = self.host_sink,
            .loop_scope = &self.loop_scope,
            .editing_ptr = &self.editing,
            .selection_ptr = &self.selection,
            .vtable = &editor_host_vtable,
        };
    }

    pub fn slotOwner(self: *Management, slot: u8) ?*const storage.Item {
        if (self.published_list) |published| return published.slotOwner(slot);
        const rows = self.items();
        const idx = rows.findSlot(slot) orelse return null;
        return rows.atPtr(idx);
    }

    pub fn open(self: *Management, host: win.HWND, db: *storage.Store, snapshot: *storage.Snapshot, history: *storage.LibraryHistory) !void {
        try self.create(host, db, snapshot, history);
        self.refresh();
    }

    pub fn create(self: *Management, _: win.HWND, db: *storage.Store, snapshot: *storage.Snapshot, history: *storage.LibraryHistory) !void {
        self.db = db;
        self.snapshot = snapshot;
        self.history = history;
        if (!virtual_list.ensureListViewControls()) return error.ManagementControls;
        try register(view_class, viewProcedure);
        try register(editor_class, editor_ui.procedure);
        self.window = self.shell.createTopLevel(view_class, wide("ChatPalette — 弾幕と配信者の管理"), 760, 620, self) catch |err|
            return if (err == error.CreateWindowFailed) error.CreateManagementWindow else err;
        errdefer self.close();
        self.manual = try viewport.createControl(self.window, "STATIC", "表示・編集する対象", 0, null);
        self.scope = try viewport.createControl(self.window, "COMBOBOX", "", win.CBS_DROPDOWNLIST | win.WS_TABSTOP | win.WS_VSCROLL, Id.scope);
        self.profile_add = try viewport.createControl(self.window, "BUTTON", "配信者を追加…", win.WS_TABSTOP, Id.add_profile);
        self.profile_menu = try viewport.createControl(self.window, "BUTTON", "配信者の設定…", win.WS_TABSTOP, Id.profile_menu);
        self.channel = try viewport.createControl(self.window, "STATIC", "", win.SS_NOPREFIX, null);
        self.list = virtual_list.createOwnerDataListView(self.window, windows.LVS_NOSORTHEADER, Id.list, &.{
            .{ .title = wide("弾幕名"), .width_px = 100 },
            .{ .title = wide("本文"), .width_px = 100 },
            .{ .title = wide("キー"), .width_px = 100 },
        }) catch |err| return if (err == error.CreateListViewColumn) error.ManagementColumns else err;
        for (buttons, &self.item_buttons) |button, *hwnd| {
            const extra: u32 = if (button.id == .edit) @intCast(win.BS_DEFPUSHBUTTON) else 0;
            hwnd.* = try viewport.createControlWide(self.window, wide("BUTTON"), button.text, @as(u32, @intCast(win.WS_TABSTOP)) | extra, button.id);
        }
        self.undo_button = try viewport.createControl(self.window, "BUTTON", "直前の変更を元に戻す", win.WS_TABSTOP, Id.undo);
        self.undo_hint = try viewport.createControl(self.window, "STATIC", "", win.SS_NOPREFIX, null);
        self.notice = try viewport.createControlHidden(self.window, "EDIT", "", win.WS_TABSTOP | win.WS_BORDER | win.WS_VSCROLL | win.ES_MULTILINE | win.ES_AUTOVSCROLL | win.ES_READONLY, Id.notice);
        self.back = try viewport.createControl(self.window, "BUTTON", "パレットへ戻る", win.WS_TABSTOP, Id.back);
        self.support = try viewport.createControl(self.window, "BUTTON", "設定・ヘルプ…", win.WS_TABSTOP, Id.support);
        self.applyFonts();
        self.resize();
    }

    fn applyFonts(self: *Management) void {
        self.shell.font.applyHierarchy(self.window, &.{}, &.{ self.channel, self.undo_hint });
    }

    pub fn close(self: *Management) void {
        self.dialog.close();
        self.shell.closeWindow(&self.window);
        self.scope_choices.clear();
        if (self.published_list) |previous| previous.release();
        if (self.base_notice) |note| allocator.free(note);
        self.resetSelection();
        self.* = .{};
    }

    pub fn resetSelection(self: *Management) void {
        if (self.editing) |id| allocator.free(id);
        if (self.selection) |id| allocator.free(id);
        self.editing = null;
        self.selection = null;
    }

    pub fn show(self: *Management) void {
        if (self.window == null) return;
        if (self.raiseEditor()) return;
        if (!self.retryParentRestore()) return;
        self.refresh();
        self.shell.presentWindow(self.window, self.list, self, resizeErased);
    }

    pub fn selectForEditing(self: *Management, profile_id: []const u8, item_id: []const u8) !void {
        _ = try self.snapshot.itemsFor(profile_id);
        try setIdentity(&self.editing, profile_id);
        try setIdentity(&self.selection, item_id);
    }

    pub fn isPopupMenu(self: *const Management) bool {
        return self.loop_scope.isPopupMenu();
    }

    pub fn isConfirming(self: *const Management) bool {
        return self.loop_scope.isConfirming();
    }

    pub fn isEditing(self: *const Management) bool {
        return self.dialog.window != null or self.dialog.lifecycle != .idle or self.loop_scope.isConfirming();
    }

    pub fn activeDialogWindow(self: *const Management) win.HWND {
        return self.dialog.window;
    }

    pub fn isRefreshing(self: *const Management) bool {
        return self.refreshing;
    }

    fn closeOnEscapeErased(ctx: *anyopaque) void {
        const self: *Management = @ptrCast(@alignCast(ctx));
        _ = win.SendMessageW(self.window, win.WM_CLOSE, 0, 0);
    }

    fn applyFontsErased(ctx: *anyopaque) void {
        @as(*Management, @ptrCast(@alignCast(ctx))).applyFonts();
    }

    fn resizeErased(ctx: *anyopaque) void {
        @as(*Management, @ptrCast(@alignCast(ctx))).resize();
    }

    pub fn filterMessage(self: *Management, message: *win.MSG) bool {
        if (self.dialog.window != null) {
            return self.dialog.shell.filterMessage(self.dialog.window, message, false, &self.dialog, null, Editor.resizeErased);
        }
        // Dialog navigation leaves ListView arrows and incremental search to the control.
        return self.shell.filterMessage(self.window, message, true, self, closeOnEscapeErased, resizeErased);
    }

    /// Routes dialog navigation strictly to the window matching `root`, preventing messages aimed
    /// at `Management.window` from being misrouted into `Editor` while the modal editor is open.
    pub fn filterMessageForRoot(self: *Management, root: win.HWND, message: *win.MSG) bool {
        if (self.dialog.window != null and self.dialog.window == root) {
            return self.dialog.shell.filterMessageVerified(self.dialog.window, message, false, &self.dialog, null, Editor.resizeErased);
        }
        if (self.window != null and self.window == root) {
            return self.shell.filterMessageVerified(self.window, message, true, self, closeOnEscapeErased, resizeErased);
        }
        return false;
    }

    fn raiseEditor(self: Management) bool {
        const owner = self.dialog.window orelse if (self.loop_scope.isConfirming()) self.window else return false;
        windows.recallOwnedWindow(owner);
        return true;
    }

    pub fn editAllowed(self: Management) bool {
        if (self.host_sink) |sink| return sink.managementEditAllowed();
        return false;
    }

    pub fn editingId(self: Management) []const u8 {
        return self.editing orelse "";
    }

    pub fn items(self: Management) storage.ScopeItems {
        return if (self.published_list) |content| content.rows else .empty;
    }

    fn setSelectionIdentity(self: *Management, value: []const u8) void {
        setIdentity(&self.selection, value) catch {};
    }

    pub fn selectedIndex(self: Management) ?usize {
        const selected = virtual_list.selectedIndex(self.list) orelse return null;
        return if (selected < self.items().len()) selected else null;
    }

    fn setIdentity(existing: *?[]u8, value: []const u8) !void {
        const copy = if (value.len == 0) null else try allocator.dupe(u8, value);
        if (existing.*) |old| allocator.free(old);
        existing.* = copy;
    }

    pub fn refresh(self: *Management) void {
        if (self.list == null) return;
        self.refresh_pending = true;
        if (self.refreshing) return;
        self.refreshing = true;
        defer {
            self.refreshing = false;
            self.updateActions();
        }
        while (self.refresh_pending) {
            self.refresh_pending = false;
            self.refreshView();
        }
    }

    fn refreshView(self: *Management) void {
        const current = self.editingId();
        const data = self.snapshot.data;
        var choice: usize = 0;
        for (data.profiles, 1..) |profile, i| {
            if (std.mem.eql(u8, current, profile.id)) {
                choice = i;
                break;
            }
        }
        if (current.len != 0 and choice == 0) {
            setIdentity(&self.editing, "") catch {};
            setIdentity(&self.selection, "") catch {};
        }
        var text: []const u8 = "共通の弾幕はすべてのチャンネルで使えます。";
        if (choice != 0) {
            const profile = data.profiles[choice - 1];
            text = if (profile.channel.len == 0) "チャンネル未連携" else profile.channel;
        }
        self.setChannelText(text);
        const scope_was_failed = self.scope_update_failed;
        self.scope_update_failed = false;
        self.scope_choices.syncCombo(self.scope, "共通の弾幕", data.profiles, self.snapshot.version, scope_was_failed) catch {
            self.scope_update_failed = true;
        };
        const scope_enabled = !self.scope_update_failed;
        if ((win.IsWindowEnabled(self.scope) != 0) != scope_enabled)
            _ = win.EnableWindow(self.scope, @intFromBool(scope_enabled));
        if (!self.scope_update_failed and windows.getComboChoice(self.scope) != choice)
            windows.setComboChoice(self.scope, choice);
        self.refreshList();
        if (self.scope_update_failed) {
            self.setAlertNotice("配信者一覧を更新できませんでした。管理画面を開き直してください。");
        } else if (scope_was_failed and !self.list_update_failed) {
            self.setNotice("");
        }
    }

    pub fn refreshFailed(self: *const Management) bool {
        return self.scope_update_failed or self.list_update_failed;
    }

    fn refreshList(self: *Management) void {
        if (self.list == null) return;
        self.publishList() catch {
            self.list_update_failed = true;
            self.setAlertNotice("管理一覧を更新できませんでした。管理画面を開き直してください。");
            return;
        };
        if (self.list_update_failed) self.setNotice("");
        self.list_update_failed = false;
    }

    fn publishList(self: *Management) !void {
        const scope = self.editingId();
        const data = self.snapshot.data;
        const source = try self.snapshot.itemsFor(scope);
        var key_buffers: [2][48]u8 = undefined;
        const labels = [2][]const u8{
            shortcuts.slotText(&key_buffers[0], data.preferences.shortcut_keys, scope.len != 0, 1),
            shortcuts.slotText(&key_buffers[1], data.preferences.shortcut_keys, scope.len != 0, 2),
        };
        const previous = self.published_list;
        const replacement = if (previous == null or !previous.?.matches(scope, source, labels))
            try PublishedList.capture(allocator, self.snapshot, scope, labels)
        else
            null;
        errdefer if (replacement) |content| content.release();

        const native_count = win.SendMessageW(self.list, windows.LVM_GETITEMCOUNT, 0, 0);
        if (replacement == null) {
            const rows = self.items();
            if (native_count == @as(win.LRESULT, @intCast(rows.len()))) {
                const selected = self.selectedIndex();
                const displayed = if (selected) |index| rows.at(index).id else "";
                if (!std.mem.eql(u8, self.selection orelse "", displayed)) self.paintSelection(rows);
                return;
            }
        }

        const next_rows = if (replacement) |content| content.rows else self.items();
        const count_unchanged = native_count == @as(win.LRESULT, @intCast(next_rows.len()));
        if (!count_unchanged) _ = win.SendMessageW(self.list, win.WM_SETREDRAW, 0, 0);
        defer if (!count_unchanged) {
            _ = win.SendMessageW(self.list, win.WM_SETREDRAW, 1, 0);
            _ = win.InvalidateRect(self.list, null, 0);
        };
        // Count changes can call back into the ListView owner. Give that call
        // one complete generation and keep the preceding owner on refusal.
        if (replacement) |content| self.published_list = content;
        const rows = self.items();
        if (!virtual_list.syncItemCount(self.list, rows.len(), true)) {
            self.published_list = previous;
            return error.UpdateManagementListCount;
        }
        if (replacement != null) {
            if (previous) |content| {
                // Returning to a populated list is distinct from clearing a selection in it.
                if (self.selection == null and content.rows.len() == 0 and rows.len() != 0 and
                    std.mem.eql(u8, content.scope_id, scope))
                    setIdentity(&self.selection, rows.at(0).id) catch {};
                content.release();
            }
        }
        self.paintSelection(rows);
        if (count_unchanged) virtual_list.redrawVisible(self.list, rows.len());
    }

    fn paintSelection(self: *Management, rows: storage.ScopeItems) void {
        const current_sel = virtual_list.selectedIndex(self.list);
        const previous_selection = self.selection orelse {
            virtual_list.setSingleSelectionFrom(self.list, current_sel, null, false);
            return;
        };
        if (rows.len() == 0) {
            virtual_list.setSingleSelectionFrom(self.list, current_sel, null, false);
            return setIdentity(&self.selection, "") catch {};
        }
        const retained = rows.findId(previous_selection);
        // An explicitly cleared selection stays empty. A row that disappeared
        // on refresh falls back to the first row of the current nonempty scope.
        if (retained == null) setIdentity(&self.selection, rows.at(0).id) catch {
            virtual_list.setSingleSelectionFrom(self.list, current_sel, null, false);
            setIdentity(&self.selection, "") catch {};
            return;
        };
        const target = retained orelse 0;
        virtual_list.setSingleSelectionFrom(self.list, current_sel, target, true);
    }

    fn reconcileSelection(self: *Management) void {
        if (self.refreshFailed()) return;
        const display = (self.published_list orelse return).retain();
        defer display.release();
        const selected = self.selectedIndex();
        if (self.published_list != display or self.refreshFailed()) return;
        const displayed = if (selected) |index| display.rows.at(index).id else "";
        if (!std.mem.eql(u8, self.selection orelse "", displayed)) self.paintSelection(display.rows);
    }

    fn setChannelText(self: *Management, value: []const u8) void {
        _ = self.last_channel_text.set(&self.last_channel_buf, self.channel, value);
    }

    fn setControlEnabled(hwnd: win.HWND, enabled: bool) void {
        if ((win.IsWindowEnabled(hwnd) != 0) != enabled) _ = win.EnableWindow(hwnd, @intFromBool(enabled));
    }

    pub fn updateActions(self: *Management) void {
        if (self.list == null or self.refreshing) return;
        self.updateActionsFor(self.editAllowed());
    }

    pub fn updateActionsFor(self: *Management, edit_allowed: bool) void {
        if (self.list == null or self.refreshing) return;
        self.last_applied_edit_allowed = edit_allowed;
        self.selection_sync_pending = false;
        const permission = edit_allowed and !self.isEditing();
        const ready = permission and !self.refreshFailed();
        const selected = self.selectedIndex();
        const count = self.items().len();
        for (buttons, self.item_buttons) |button, hwnd| {
            const enabled = permission and switch (button.id) {
                .add => ready,
                .up => selected != null and selected.? > 0,
                .down => selected != null and selected.? + 1 < count,
                .move => selected != null and (self.editingId().len != 0 or self.snapshot.data.profiles.len != 0),
                else => selected != null,
            };
            setControlEnabled(hwnd, enabled);
        }
        setControlEnabled(self.undo_button, ready and self.history.length != 0);
        if (self.last_history_revision != self.history.revision) {
            var summary: [256]u8 = undefined;
            var hint_buffer: [384]u8 = undefined;
            const hint = if (self.history.latest()) |latest|
                std.fmt.bufPrint(&hint_buffer, "全対象共通の履歴\r\n次：{s}", .{undoDescription(latest, &summary)}) catch "取り消し履歴は全対象で共通です。"
            else
                "取り消し履歴は全対象で共通です。";
            _ = self.last_undo_hint.set(&self.last_undo_hint_buf, self.undo_hint, hint);
            self.last_history_revision = self.history.revision;
        }
        setControlEnabled(self.profile_add, ready);
        setControlEnabled(self.profile_menu, ready);
    }

    pub fn selectScope(self: *Management) !void {
        const i = windows.getComboChoice(self.scope) orelse return error.ProfileMissing;
        const id = self.scope_choices.resolve(self.snapshot.data, i) orelse return error.ProfileMissing;
        try setIdentity(&self.editing, id);
        try setIdentity(&self.selection, "");
        const current_channel = if (self.snapshot.data.findProfile(self.editingId())) |profile|
            (if (profile.channel.len == 0) "チャンネル未連携" else profile.channel)
        else
            "共通の弾幕はすべてのチャンネルで使えます。";
        self.refreshing = true;
        self.setChannelText(current_channel);
        self.refreshList();
        self.refreshing = false;
        if (self.refresh_pending) self.refresh() else self.updateActions();
    }

    fn hide(self: *Management) void {
        if (!self.isEditing()) _ = win.ShowWindow(self.window, win.SW_HIDE);
    }

    fn returnToPalette(self: *Management) void {
        if (self.raiseEditor() or self.isEditing()) return;
        if (self.host_sink) |sink| sink.managementBack();
    }

    pub fn changed(self: *Management, new_selection: ?[]const u8) void {
        self.changedWithNotice(new_selection, "保存しました。");
    }

    pub fn changedWithNotice(self: *Management, new_selection: ?[]const u8, success: []const u8) void {
        setIdentity(&self.selection, new_selection orelse "") catch {};
        self.publishChange(success);
    }

    fn publishChange(self: *Management, success: []const u8) void {
        self.publishing_change = true;
        defer self.publishing_change = false;
        self.refresh();
        const palette_failed = if (self.host_sink) |sink| sink.managementChanged() else false;
        if (savedViewWarning(self.refreshFailed(), palette_failed)) |warning| {
            self.setAlertNotice(warning);
        } else {
            self.setNotice(success);
        }
        // A synchronous callback can change the control even when its notification is ignored.
        self.reconcileSelection();
    }

    fn recoverSelection(self: *Management) void {
        self.publishing_change = true;
        defer self.publishing_change = false;
        setIdentity(&self.selection, "") catch unreachable;
        self.refresh();
        if (!self.refreshFailed()) self.setNotice("一覧を更新しました。対象を選び直してください。");
        self.reconcileSelection();
    }

    pub fn restoreEditing(self: *Management, scope: []const u8) void {
        if (!std.mem.eql(u8, self.editingId(), scope)) setIdentity(&self.editing, scope) catch {};
    }

    pub fn setNotice(self: *Management, value: []const u8) void {
        self.setNoticeKind(value, false);
    }

    pub fn setAlertNotice(self: *Management, value: []const u8) void {
        self.setNoticeKind(value, true);
    }

    pub const channel_lookup_notice = "チャンネルを確認しています…";

    fn setNoticeKind(self: *Management, value: []const u8, is_error: bool) void {
        self.lookup_notice_active = !is_error and std.mem.eql(u8, value, channel_lookup_notice);
        const warning = if (self.parent_restore != null) parent_restore_notice else "";
        const separator = if (value.len != 0 and warning.len != 0) "\r\n" else "";
        var stack = std.heap.stackFallback(512, allocator);
        const scratch = stack.get();
        const labelled = if (value.len != 0 or warning.len != 0)
            std.fmt.allocPrint(scratch, "通知：{s}{s}{s}", .{ value, separator, warning }) catch null
        else
            null;
        defer if (labelled) |text| scratch.free(text);
        const base_error = is_error and value.len != 0;
        const effective_error = base_error or warning.len != 0;
        const text = labelled orelse if (value.len != 0) value else warning;
        const toggled = self.notice_banner.setCheckedCached(&self.notice_buf, self.notice, text, effective_error) orelse return;
        self.notice_base_is_error = base_error;
        const is_self_base = if (self.base_notice) |cur| (value.len == cur.len and value.ptr == cur.ptr) else false;
        if (!is_self_base) {
            if (value.len == 0) {
                if (self.base_notice) |old| allocator.free(old);
                self.base_notice = null;
            } else if (allocator.dupe(u8, value)) |duped| {
                if (self.base_notice) |old| allocator.free(old);
                self.base_notice = duped;
            } else |_| {}
        }
        if (toggled) self.resize();
    }

    pub fn updateParentRestoreNotice(self: *Management) void {
        const value = self.base_notice orelse "";
        self.setNoticeKind(value, self.notice_base_is_error and value.len != 0);
    }

    fn ownsParentRestore(self: *const Management, request: ParentRestore) bool {
        return self.dialog.generation == request.generation and self.dialog.window == null and
            request.parent == self.window and win.IsWindow(request.parent) != 0;
    }

    pub fn retryParentRestore(self: *Management) bool {
        const request = self.parent_restore orelse return true;
        if (self.restoring_parent) return false;
        if (!self.ownsParentRestore(request)) {
            self.parent_restore = null;
            return true;
        }
        self.restoring_parent = true;
        defer self.restoring_parent = false;
        if (win.IsWindowEnabled(request.parent) == 0) _ = win.EnableWindow(request.parent, 1);
        if (self.parent_restore == null or !std.meta.eql(self.parent_restore.?, request)) return false;
        if (!self.ownsParentRestore(request)) {
            self.parent_restore = null;
            return false;
        }
        if (win.IsWindowEnabled(request.parent) == 0) return false;
        self.parent_restore = null;
        self.updateParentRestoreNotice();
        return true;
    }

    fn showErrorText(self: *Management, message: []const u8) void {
        if (self.dialog.window != null) {
            self.dialog.setStatus(message);
        } else {
            self.setAlertNotice(message);
        }
    }

    pub fn showError(self: *Management, err: anyerror) void {
        if (err == error.ChannelMissing) {
            const key = self.snapshot.data.preferences.shortcut_keys[@intFromEnum(shortcuts.Action.palette)];
            const chord = shortcuts.parse(key) catch null;
            var key_buffer: [30]u8 = undefined;
            var message: [240]u8 = undefined;
            const details = windows.fmtTruncate(&message, "YouTubeを前面にし、{s} でパレットを開いて連携してください。", .{shortcuts.label(chord, &key_buffer)});
            self.showErrorText(details);
            return;
        }
        const channel_notice: ?[]const u8 = switch (err) {
            error.ChannelLookupDeadline => ResolveFailure.deadline.message(),
            error.ChannelLookupNetwork => ResolveFailure.network.message(),
            error.ChannelLookupMetadata => ResolveFailure.metadata.message(),
            error.ChannelLookupAutomation => ResolveFailure.automation.message(),
            error.ChannelLookupResult => "チャンネルを確認できませんでした。YouTubeの動画を開いてやり直してください。",
            error.ChannelLookupCommunication => "補助プロセスと通信できず、チャンネルを確認できませんでした。",
            error.ChannelLookupTimeout => "チャンネルを確認する補助プロセスの応答が時間内に届きませんでした。",
            error.ChannelLookupWorkerExit => "補助プロセスの終了を確認できず、チャンネルを確認できませんでした。原因は診断情報で確認できます。",
            error.ChannelLookupStale => "状態が変わったためチャンネル確認を中止しました。やり直してください。",
            else => null,
        };
        if (channel_notice) |message| return self.showErrorText(message);
        const failure = self.db.failureCodes();
        var buffer: [256]u8 = undefined;
        if (messages.formatRollbackNotice(&buffer, failure)) |status| {
            self.showErrorText(status);
            return;
        }
        self.showErrorText(switch (err) {
            error.InvalidText => "名前と1行の本文を入力してください。",
            error.DuplicateChannel => "このチャンネルはすでに別の配信者に連携されています。",
            error.DatabaseChanged => "設定が別の接続で変更されました。再起動して読み直してください。",
            error.DatabaseFull => "保存できませんでした。設定サイズまたは空き容量を確認してください。",
            error.ItemMissing, error.ProfileMissing => "対象が見つかりません。選び直してください。",
            error.ChannelChanged => "チャンネルが変わりました。画面を閉じてもう一度開いてください。",
            error.SameProfile => "別の移動先を選んでください。",
            else => "変更を保存できませんでした。",
        });
    }

    fn command(self: *Management, id: u16, notification: u16) !void {
        if (self.refreshing or self.publishing_change or self.dialog.isSaving()) return;
        if (id == @intFromEnum(Id.scope) and notification == win.CBN_SELCHANGE) {
            if (!self.isEditing() and self.editAllowed() and !self.scope_update_failed) {
                self.selectScope() catch |failure| {
                    self.refresh();
                    return failure;
                };
            } else self.refresh();
            return;
        }
        if (notification != win.BN_CLICKED) return;
        if (id == @intFromEnum(Id.cancel)) {
            self.hide();
            return;
        }
        if (id == @intFromEnum(Id.back)) {
            self.returnToPalette();
            return;
        }
        if (id == @intFromEnum(Id.support)) {
            if (!self.raiseEditor()) {
                if (self.host_sink) |sink| sink.managementSupport(self.support);
            }
            return;
        }
        if (self.dialog.isOpening() or self.loop_scope.isConfirming() or self.raiseEditor() or !self.editAllowed()) return;
        const row_command = id >= @intFromEnum(Id.edit) and id <= @intFromEnum(Id.assignment);
        if (self.refreshFailed()) {
            if (row_command) self.recoverSelection();
            return;
        }
        const display = if (self.published_list) |view| view.retain() else null;
        defer if (display) |view| view.release();
        const selected = self.selectedIndex();
        if (row_command) {
            if (self.refreshFailed()) return self.recoverSelection();
            if (self.published_list != display) return;
        }
        const row = if (display) |view| if (selected) |i| view.rows.at(i) else null else null;
        const scope = if (display) |view| view.scope_id else "";
        if (row_command) {
            _ = try self.snapshot.itemsFor(scope);
        } else if (id == @intFromEnum(Id.add)) {
            _ = try self.snapshot.itemsFor(self.editingId());
        }
        switch (id) {
            @intFromEnum(Id.add) => try self.dialog.openAt(self.editorHost(), .add_item, null, self.editingId()),
            @intFromEnum(Id.edit) => if (row) |item| try self.dialog.openAt(self.editorHost(), .edit_item, item, scope),
            @intFromEnum(Id.move) => if (row) |item| try self.dialog.openAt(self.editorHost(), .move_item, item, scope),
            @intFromEnum(Id.duplicate) => if (row) |item| try self.runItemCommand(scope, .{ .duplicate = item.id }),
            @intFromEnum(Id.up) => if (row) |item| try self.runItemCommand(scope, .{ .up = item.id }),
            @intFromEnum(Id.down) => if (row) |item| try self.runItemCommand(scope, .{ .down = item.id }),
            @intFromEnum(Id.delete) => if (row) |item| {
                const snapshot_version = self.snapshot.version;
                const target_scope = try allocator.dupe(u8, scope);
                defer allocator.free(target_scope);
                const target_id = try allocator.dupe(u8, item.id);
                defer allocator.free(target_id);
                const profile = self.snapshot.data.findProfile(target_scope);
                var name_buffer: [323]u8 = undefined;
                var scope_buffer: [323]u8 = undefined;
                const message = try std.fmt.allocPrint(allocator, "弾幕名：{s}\n対象：{s}{s}\n\nこの弾幕を削除します。元に戻すことができます。", .{
                    confirmationName(item.name, &name_buffer),
                    if (profile == null) "共通の弾幕" else "配信者 — ",
                    if (profile) |value| confirmationName(value.name, &scope_buffer) else "",
                });
                defer allocator.free(message);
                if (try self.confirmMessage(message, wide("弾幕を削除")) and self.editAllowed() and
                    !self.isEditing() and !self.refreshFailed() and self.snapshot.version == snapshot_version and
                    std.mem.eql(u8, self.editingId(), target_scope))
                    try self.runItemCommand(target_scope, .{ .delete = target_id });
            },
            @intFromEnum(Id.assignment) => if (row) |item| try menus.runAssignmentMenu(self, scope, item),
            @intFromEnum(Id.add_profile) => try self.dialog.openAt(self.editorHost(), .add_profile, null, self.editingId()),
            @intFromEnum(Id.profile_menu) => try menus.runProfileMenu(self),
            @intFromEnum(Id.undo) => {
                const latest = self.history.latest() orelse return;
                var summary: [256]u8 = undefined;
                const target = undoDescription(latest, &summary);
                var notice_buffer: [320]u8 = undefined;
                const notice = std.fmt.bufPrint(&notice_buffer, "{s}を元に戻しました。", .{target}) catch "変更を元に戻しました。";
                const previous = try allocator.dupe(u8, self.selection orelse "");
                defer allocator.free(previous);
                if (try self.history.undo(self.db, self.snapshot)) self.changedWithNotice(previous, notice);
            },
            else => {},
        }
    }

    fn runItemCommand(self: *Management, scope: []const u8, value: storage.ItemCommand) !void {
        const selected = try self.history.item(self.db, self.snapshot, scope, value);
        if (selected == null and (value == .up or value == .down)) return;
        self.restoreEditing(scope);
        self.changedWithNotice(selected, if (value == .delete) "削除しました。" else "保存しました。");
    }

    fn notifyLoopClosed(self: *Management) void {
        if (self.host_sink) |sink| sink.managementPopupClosed();
    }

    const NestedLoopGuard = struct {
        mgmt: *Management,
        scope: interaction.LoopScope.Guard,

        fn end(self: NestedLoopGuard) void {
            if (self.mgmt.host_sink) |sink| sink.managementNestedLoop(false, false);
            self.scope.end();
            self.mgmt.notifyLoopClosed();
        }
    };

    fn enterNestedLoop(self: *Management, kind: interaction.NestedLoop) NestedLoopGuard {
        const scope = self.loop_scope.enter(kind);
        if (self.host_sink) |sink| sink.managementNestedLoop(true, false);
        return .{ .mgmt = self, .scope = scope };
    }

    pub fn trackMenu(self: *Management, anchor: win.HWND, menu: win.HMENU) usize {
        const guard = self.enterNestedLoop(.popup_menu);
        defer guard.end();
        return windows.trackAnchoredPopupMenu(self.window, anchor, menu, 0);
    }

    pub fn linkFromPalette(self: *Management) void {
        if (self.host_sink) |sink| sink.managementStartChannelLookup("", true);
    }

    pub fn openResolvedLink(self: *Management, origin: []const u8, candidate: *const ChannelRequest, return_to_palette: bool) void {
        self.dialog.openLinkWithCandidate(self.editorHost(), origin, candidate, return_to_palette) catch |failure| {
            self.showError(failure);
        };
    }

    pub fn failChannelLookup(self: *Management, failure: anyerror) void {
        self.showError(failure);
        self.updateActions();
    }

    pub fn clearChannelLookupNotice(self: *Management) void {
        if (self.window != null and self.lookup_notice_active) {
            self.setNotice("");
            self.updateActions();
        }
    }

    pub fn noteParentRestoreNeeded(self: *Management, request: ParentRestore) void {
        if (self.ownsParentRestore(request)) {
            self.parent_restore = request;
            self.updateParentRestoreNotice();
        }
    }

    pub fn onEditorFocusReturned(self: *Management) void {
        _ = win.SetFocus(self.list);
        if (self.shell.viewport.revealFocus(self.window)) self.resize();
    }

    pub fn onEditorCommitted(self: *Management, editing_scope: ?[]const u8, selection: []const u8, return_to_palette: bool) void {
        if (editing_scope) |scope| self.restoreEditing(scope);
        self.setSelectionIdentity(selection);
        self.publishChange("保存しました。");
        if (return_to_palette and self.dialog.window == null and !self.isEditing()) self.returnToPalette();
    }

    pub fn onEditorCancelled(self: *Management, return_to_palette: bool) void {
        self.updateActions();
        if (return_to_palette and self.dialog.window == null and !self.isEditing()) self.returnToPalette();
    }

    pub fn confirmMessage(self: *Management, message: []const u8, title: [:0]const u16) !bool {
        var stack = std.heap.stackFallback(512, allocator);
        const scratch = stack.get();
        const utf16 = try std.unicode.utf8ToUtf16LeAllocZ(scratch, message);
        defer scratch.free(utf16);
        return self.confirm(self.window, utf16, title);
    }

    pub fn confirm(self: *Management, owner: win.HWND, message: [:0]const u16, title: [:0]const u16) bool {
        return self.confirmWide(owner, message, title);
    }

    fn confirmWide(self: *Management, owner: win.HWND, message: [:0]const u16, title: [:0]const u16) bool {
        const guard = self.enterNestedLoop(.confirm_box);
        defer guard.end();
        return windows.messageBoxW(owner, message, title, win.MB_YESNO | win.MB_DEFBUTTON2 | win.MB_ICONQUESTION) == win.IDYES;
    }

    pub fn resize(self: *Management) void {
        if (self.list == null or self.support == null) return;
        self.shell.arrangeWithCapacity(self.window, 20, self, placeControlsErased);
        var list_rect: win.RECT = undefined;
        if (win.GetClientRect(self.list, &list_rect) != 0) {
            const full_px = list_rect.right - list_rect.left;
            if (full_px > 0 and (full_px != self.last_list_width or self.shell.dpi.value != self.last_list_dpi)) {
                self.last_list_width = full_px;
                self.last_list_dpi = self.shell.dpi.value;
                _ = win.SendMessageW(self.list, windows.LVM_SETCOLUMNWIDTH, 0, @divTrunc(full_px * 3, 10));
                _ = win.SendMessageW(self.list, windows.LVM_SETCOLUMNWIDTH, 1, @max(@divTrunc(full_px * 7, 10) - self.shell.dpi.pixels(105), self.shell.dpi.pixels(90)));
                _ = win.SendMessageW(self.list, windows.LVM_SETCOLUMNWIDTH, 2, self.shell.dpi.pixels(90));
            }
        }
    }

    fn measureMinHeightErased(ctx: *anyopaque) i32 {
        const self: *Management = @ptrCast(@alignCast(ctx));
        return self.layoutPass(344, 0, self.notice_banner.isVisible(), false);
    }

    fn placeControlsErased(ctx: *anyopaque) void {
        const self: *Management = @ptrCast(@alignCast(ctx));
        const dpi = self.shell.dpi;
        const notice_visible = self.notice_banner.isVisible();
        const min_h = self.shell.cachedMinHeightSingle(@intFromBool(notice_visible), self, measureMinHeightErased);
        const content = self.shell.viewport.layout(self.window, dpi, .{ .width = 344, .height = min_h }, null) orelse return;
        _ = self.layoutPass(dpi.fittingUnits(content.width), dpi.fittingUnits(content.height), notice_visible, true);
    }

    fn layoutPass(self: *Management, width: i32, height: i32, notice_visible: bool, apply: bool) i32 {
        const dpi = self.shell.dpi;
        const Space = layout_ui.Space;
        const m = layout_ui.Metrics.fromFont(dpi, self.shell.font.line_height);
        const area = (layout_ui.Rect{
            .x = 0,
            .y = 0,
            .width = width,
            .height = height,
        }).inset(Space.md);
        var stack = if (apply) layout_ui.VStack.init(area, Space.xs) else layout_ui.VStack.measure(area.width, Space.xs);

        // Top scope & profile controls
        {
            const manual_rect = stack.row(m.label);
            const scope_rect = layout_ui.comboDropdown(stack.row(m.combo), 194);
            var profile_row = layout_ui.HStack.init(stack.row(m.button), Space.sm);
            const slots = profile_row.splitEqual(2);
            const channel_rect = stack.row(m.caption);
            if (apply) {
                self.shell.placeRect(self.manual, manual_rect);
                self.shell.placeRect(self.scope, scope_rect);
                self.shell.placeRect(self.profile_add, slots[0]);
                self.shell.placeRect(self.profile_menu, slots[1]);
                self.shell.placeRect(self.channel, channel_rect);
            }
        }

        // Bottom controls anchored from bottom up so the list fills remaining height
        {
            var nav_row = layout_ui.HStack.init(stack.bottomRow(m.button), Space.sm);
            const slots = nav_row.splitEqual(2);
            if (apply) {
                // Match creation/Tab order: back (left) -> support (right)
                self.shell.placeRect(self.back, slots[0]);
                self.shell.placeRect(self.support, slots[1]);
            }
        }
        if (stack.optionalBottomRow(notice_visible, @max(44, m.caption * 2 + Space.xs))) |notice_rect| {
            if (apply) self.shell.placeRect(self.notice, notice_rect);
        }
        {
            const undo_hint_rect = stack.bottomRow(@max(52, m.caption * 2 + Space.md));
            const undo_btn_rect = stack.bottomRow(m.button);
            if (apply) {
                self.shell.placeRect(self.undo_hint, undo_hint_rect);
                self.shell.placeRect(self.undo_button, undo_btn_rect);
            }
        }
        {
            var lower_row = layout_ui.HStack.init(stack.bottomRow(m.button), Space.xs);
            if (apply) {
                const button_space = lower_row.remainingWidth() - Space.xs * 3;
                for (self.item_buttons[4..], lowerButtonWidthsUnits(button_space)) |button, button_width| {
                    self.shell.placeRect(button, lower_row.fixed(button_width));
                }
            }
        }
        {
            // Separate destructive delete action from regular editing actions with extra visual space.
            const row_rect = stack.bottomRow(m.button);
            if (apply) {
                var upper_row = layout_ui.HStack.init(row_rect, Space.xs);
                const delete_width = @max(68, @divTrunc(row_rect.width - Space.lg - 2 * Space.xs, 4));
                self.shell.placeRect(self.item_buttons[3], upper_row.fixedRight(delete_width));
                upper_row.spacerRight(Space.lg - Space.xs);
                const edit_slots = upper_row.splitEqual(3);
                for (self.item_buttons[0..3], edit_slots) |button, rect| {
                    self.shell.placeRect(button, rect);
                }
            }
        }

        // Virtual ListView fills remaining middle space
        const list_rect = stack.fill(92);
        if (apply) self.shell.placeRect(self.list, list_rect);
        return stack.requiredHeight(Space.md);
    }

    fn notify(self: *Management, header: *const win.NMHDR) win.LRESULT {
        if (header.hwndFrom != self.list) return 0;
        switch (@as(i32, @bitCast(header.code))) {
            windows.lvn_getdispinfo_w => self.provideText(@ptrCast(@constCast(header))),
            windows.lvn_odfinditem_w => return self.findName(@ptrCast(header)),
            windows.lvn_itemchanged => {
                const item_change: *const windows.NMLISTVIEW = @ptrCast(@alignCast(header));
                if ((item_change.uChanged & windows.LVIF_STATE) != 0 and
                    ((item_change.uOldState ^ item_change.uNewState) & windows.LVIS_SELECTED) != 0 and
                    !self.refreshing and !self.dialog.isSaving() and !self.publishing_change)
                {
                    const selection = self.selectedIndex();
                    const id = if (selection) |index| self.items().at(index).id else "";
                    setIdentity(&self.selection, id) catch {};
                    if (selection == null and (item_change.uNewState & windows.LVIS_SELECTED) == 0) {
                        if (!self.selection_sync_pending) {
                            if (win.PostMessageW(self.window, wm_selection_sync, 0, 0) != 0) {
                                self.selection_sync_pending = true;
                            } else {
                                self.updateActions();
                            }
                        }
                    } else {
                        self.selection_sync_pending = false;
                        self.updateActions();
                    }
                }
            },
            windows.nm_dblclk => {
                self.command(@intFromEnum(Id.edit), win.BN_CLICKED) catch |err| self.showError(err);
            },
            else => {},
        }
        return 0;
    }

    fn provideText(self: *Management, display: *windows.NMLVDISPINFOW) void {
        const view = &display.item;
        if (view.mask & windows.LVIF_TEXT == 0 or view.pszText == null or view.cchTextMax <= 0) return;
        const buffer: []u16 = view.pszText[0..@intCast(view.cchTextMax)];
        buffer[0] = 0;
        const content = self.published_list orelse return;
        if (view.iItem < 0 or view.iItem >= content.rows.len()) return;
        const item = content.rows.at(@intCast(view.iItem));
        switch (view.iSubItem) {
            0 => windows.copyText(buffer, item.name),
            1 => windows.copyText(buffer, item.text),
            2 => windows.copyWide(buffer, content.slotLabelWide(item.slot)),
            else => {},
        }
    }

    fn findName(self: *Management, find: *const windows.NMLVFINDITEMW) win.LRESULT {
        const rows = self.items();
        return virtual_list.findItem(find, rows.len(), rows, struct {
            fn name(items_scope: storage.ScopeItems, index: usize) []const u8 {
                return items_scope.at(index).name;
            }
        }.name);
    }
};

fn register(name: [:0]const u16, callback: win.WNDPROC) !void {
    if (!windows.registerClass(name, callback)) return error.RegisterManagementWindow;
}

pub fn lowerButtonWidthsUnits(button_space: i32) [4]i32 {
    const equal = @divTrunc(button_space, 4);
    const move_width = @max(equal, 114);
    const binding = @max(equal, 80);
    const order = @divTrunc(button_space - move_width - binding, 2);
    return .{ order, order, move_width, binding };
}

pub fn pointerParam(ptr: anytype) win.LPARAM {
    return @bitCast(@intFromPtr(ptr));
}

fn viewCtlColorErased(ctx: *anyopaque, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) ?win.LRESULT {
    const self: *Management = @ptrCast(@alignCast(ctx));
    return windows.handleCtlColorRoles(message, wparam, lparam, .{
        .muted = &.{ self.channel, self.undo_hint },
        .alert = if (self.notice_banner.isAlert()) &.{self.notice} else &.{},
        .field = &.{self.notice},
    });
}

fn viewOnNestedLoopErased(ctx: *anyopaque, entering: bool, is_menu: bool) void {
    const self: *Management = @ptrCast(@alignCast(ctx));
    if (self.host_sink) |sink| sink.managementNestedLoop(entering, is_menu);
}

fn viewOnDestroyErased(ctx: *anyopaque, hwnd: win.HWND) void {
    const self: *Management = @ptrCast(@alignCast(ctx));
    if (self.window == hwnd) {
        self.window = null;
        self.close();
    }
}

const view_window_hooks: window_shell.WindowHooks = .{
    .ctlColor = viewCtlColorErased,
    .applyFonts = Management.applyFontsErased,
    .resize = Management.resizeErased,
    .onNestedLoop = viewOnNestedLoopErased,
    .onDestroy = viewOnDestroyErased,
};

fn viewProcedure(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) callconv(.winapi) win.LRESULT {
    const self = windows.bindWindow(Management, hwnd, message, lparam) orelse
        return WindowShell.handleUnboundWindow(hwnd, message, wparam, lparam, true);
    if (self.shell.handleCommon(hwnd, message, wparam, lparam, true, self, &view_window_hooks)) |result| return result;
    switch (message) {
        win.DM_GETDEFID => return windows.defaultButtonResult(@intFromEnum(Id.edit)),
        win.WM_ACTIVATE => if (windows.low(wparam) != win.WA_INACTIVE) self.updateActions(),
        wm_selection_sync => if (self.selection_sync_pending) {
            self.selection_sync_pending = false;
            self.updateActions();
        },
        win.WM_CLOSE => self.hide(),
        win.WM_NOTIFY => return self.notify(@ptrFromInt(@as(usize, @bitCast(lparam)))),
        win.WM_COMMAND => self.command(windows.low(wparam), windows.high(wparam)) catch |err| self.showError(err),
        else => return win.DefWindowProcW(hwnd, message, wparam, lparam),
    }
    return 0;
}

test "deletion confirmation keeps names on one line and truncates on UTF-8 boundaries" {
    try @import("test_mode.zig").requireHeadless();
    var buffer: [323]u8 = undefined;
    try std.testing.expectEqualStrings("一 二 三", confirmationName("一\n二\u{2028}三", &buffer));
    try std.testing.expectEqualStrings("👏" ** 80 ++ "…", confirmationName("👏" ** 81, &buffer));
}

test "desktop layout keeps space for long management actions at the viewport minimum" {
    try @import("test_mode.zig").requireHeadless();
    const button_space = 344 - 2 * layout_ui.Space.md - 3 * layout_ui.Space.xs;
    const widths = lowerButtonWidthsUnits(button_space);
    try std.testing.expect(widths[0] >= 49);
    try std.testing.expectEqual(widths[0], widths[1]);
    try std.testing.expectEqual(@as(i32, 114), widths[2]);
    try std.testing.expectEqual(@as(i32, 80), widths[3]);
    try std.testing.expect(widths[0] + widths[1] + widths[2] + widths[3] <= button_space);
}
