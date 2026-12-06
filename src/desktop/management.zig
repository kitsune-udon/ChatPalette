const std = @import("std");
const editor_ui = @import("management_editor.zig");
const storage = @import("storage");
const windows = @import("desktop_win");
const shortcuts = @import("shortcuts.zig");
const palette_model = @import("palette_model.zig");
const ShortcutLabels = palette_model.ShortcutLabels;
const ProfileChoices = palette_model.ProfileChoices;
const messages = @import("messages.zig");
const host_bridge = @import("host_bridge.zig");
const viewport = @import("viewport.zig");
const layout_ui = @import("desktop_core").layout;
const window_shell = @import("window_shell.zig");
const WindowShell = window_shell.WindowShell;
const NoticeBanner = window_shell.NoticeBanner;
const win = windows.api;
const allocator = windows.heap;
const wide = windows.wide;

const ui_contract = @import("ui_contract");
const wm_selection_sync = ui_contract.wm_management_selection_sync;
pub const notice_control_id: c_int = @intFromEnum(Id.notice);

pub fn confirmationName(name: []const u8, buffer: []u8) []const u8 {
    if (buffer.len <= "…".len) return "";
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
    const ActionsCache = struct {
        permission: bool,
        ready: bool,
        has_selection: bool,
        can_up: bool,
        can_down: bool,
        can_move: bool,
    };

    const UiBuffers = struct {
        shortcut_labels: ShortcutLabels = .{},
        last_channel_text: windows.CachedText = .{},
        last_actions: ?ActionsCache = null,
    };

    window: win.HWND = null,
    shell: WindowShell = .{},
    storage: ?editor_ui.StorageContext = null,
    ui_buffers: UiBuffers = .{},
    editing: ?[]u8 = null,
    selection: ?[]u8 = null,
    displayed_lease: ?storage.Snapshot.LibraryLease = null,
    displayed_scope: []const u8 = "",
    displayed_rows: []const storage.Item = &.{},
    displayed_shortcut_hash: ?u64 = null,
    list_update_failed: bool = false,
    scope_update_failed: bool = false,
    refresh_coalescer: window_shell.RefreshCoalescer = .{},
    presenting: bool = false,
    publishing_change: bool = false,
    /// Local confirmation-box nesting depth for standalone guards (`InteractionCoordinator.manager_scope`
    /// is owned strictly by `App` via `HostPort`).
    confirm_depth: u8 = 0,
    scope: win.HWND = null,
    scope_choices: ProfileChoices = .{},
    profile_add: win.HWND = null,
    profile_menu: win.HWND = null,
    list: win.HWND = null,
    manual: win.HWND = null,
    channel: win.HWND = null,
    last_applied_edit_allowed: ?bool = null,
    selection_sync_pending: bool = false,
    last_list_width: i32 = 0,
    last_list_dpi: u32 = 0,
    support: win.HWND = null,
    back: win.HWND = null,
    notice: win.HWND = null,
    notice_banner: NoticeBanner = .{},
    base_notice: ?[]u8 = null,
    notice_base_is_error: bool = false,
    lookup_notice_active: bool = false,
    item_buttons: [buttons.len]win.HWND = @splat(null),
    dialog: Editor = .{},
    parent_restore: ?ParentRestore = null,
    restoring_parent: bool = false,

    pub fn slotOwner(self: *Management, slot: u8) ?*const storage.Item {
        const rows = self.items();
        const idx = storage.findItemSlot(rows, slot) orelse return null;
        return &rows[idx];
    }

    pub fn editorHost(self: *Management) editor_ui.EditorHost {
        const dispatch = struct {
            fn call(raw: *anyopaque, action: editor_ui.EditorAction) bool {
                const mgmt: *Management = @ptrCast(@alignCast(raw));
                switch (action) {
                    .is_confirming => return mgmt.isConfirming(),
                    .edit_allowed => return mgmt.editAllowed(),
                    .confirm => |c| return mgmt.confirm(c.owner, c.message, c.title),
                    .update_actions => mgmt.updateActions(),
                    .show_error => |err| mgmt.showError(err),
                    .parent_restore_needed => |req| mgmt.noteParentRestoreNeeded(req),
                    .cancelled => |ret| mgmt.onEditorCancelled(ret),
                    .focus_returned => mgmt.onEditorFocusReturned(),
                    .committed => |c| {
                        const sel = if (c.preserve_selection_if_same_scope and c.editing_scope != null and
                            std.mem.eql(u8, mgmt.editingId(), c.editing_scope.?))
                            (mgmt.selection orelse "")
                        else
                            c.selection;
                        mgmt.onEditorCommitted(c.editing_scope, sel, c.return_to_palette);
                    },
                }
                return false;
            }
        }.call;
        return .{
            .ctx = self,
            .parent = self.window,
            .storage = self.storage,
            .host_port = self.shell.host_port,
            .dispatch = dispatch,
        };
    }

    pub fn open(self: *Management, db: *storage.Store, snapshot: *storage.Snapshot) !void {
        try self.create(db, snapshot);
        self.refresh();
    }

    pub fn create(self: *Management, db: *storage.Store, snapshot: *storage.Snapshot) !void {
        self.storage = .{
            .db = db,
            .snapshot = snapshot,
        };
        if (!windows.ensureListViewControls()) return error.ManagementControls;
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
        self.list = windows.createVirtualListView(self.window, win.LVS_NOSORTHEADER, Id.list, &.{
            .{ .title = wide("弾幕名"), .width_px = 100 },
            .{ .title = wide("本文"), .width_px = 100 },
            .{ .title = wide("キー"), .width_px = 100 },
        }) catch |err| return if (err == error.CreateListViewColumn) error.ManagementColumns else err;
        for (buttons, &self.item_buttons) |button, *hwnd| {
            const extra: u32 = if (button.id == .edit) @intCast(win.BS_DEFPUSHBUTTON) else 0;
            hwnd.* = try viewport.createControlWide(self.window, wide("BUTTON"), button.text, @as(u32, @intCast(win.WS_TABSTOP)) | extra, button.id);
        }
        self.notice = try viewport.createControlHidden(self.window, "EDIT", "", win.WS_TABSTOP | win.WS_BORDER | win.WS_VSCROLL | win.ES_MULTILINE | win.ES_AUTOVSCROLL | win.ES_READONLY, Id.notice);
        self.back = try viewport.createControl(self.window, "BUTTON", "パレットへ戻る", win.WS_TABSTOP, Id.back);
        self.support = try viewport.createControl(self.window, "BUTTON", "設定・ヘルプ…", win.WS_TABSTOP, Id.support);
        window_shell.applyRoleFonts(self.shell.font, self.window, &self.roleEntries(), true);
        self.resize();
    }

    fn roleEntries(self: *const Management) [2]window_shell.RoleEntry {
        return .{
            .{ .hwnd = self.channel, .role = .caption_muted },
            .{ .hwnd = self.notice, .role = .field_dynamic_alert, .alert = self.notice_banner.isAlert() },
        };
    }

    pub fn close(self: *Management) void {
        const saved_port = self.shell.host_port;
        self.dialog.close();
        self.shell.closeWindow(&self.window);
        self.scope_choices.clear();
        if (self.displayed_lease) |lease| lease.release();
        if (self.base_notice) |note| allocator.free(note);
        self.resetSelection();
        self.* = .{
            .shell = .{ .host_port = saved_port },
        };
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
        self.presenting = true;
        defer self.presenting = false;
        self.shell.presentWindow(self.window, self.list, self, window_shell.thunk0(Management, Management.resize));
    }

    pub fn selectForEditing(self: *Management, profile_id: []const u8, item_id: []const u8) !void {
        const st = self.storage orelse return error.ProfileMissing;
        _ = try st.snapshot.data.itemsFor(profile_id);
        try setIdentity(&self.editing, profile_id);
        try setIdentity(&self.selection, item_id);
    }

    pub fn isConfirming(self: *const Management) bool {
        return self.confirm_depth != 0;
    }

    pub fn isEditing(self: *const Management) bool {
        return self.dialog.isActive() or self.confirm_depth != 0;
    }

    pub fn isEditAllowedSynced(self: *const Management, can_edit: bool) bool {
        return self.last_applied_edit_allowed == can_edit;
    }

    pub fn activeDialogWindow(self: *const Management) win.HWND {
        return self.dialog.hwnd();
    }

    pub fn isRefreshing(self: *const Management) bool {
        return self.refresh_coalescer.active;
    }

    /// Routes dialog navigation strictly to the window matching `root`, preventing messages aimed
    /// at `Management.window` from being misrouted into `Editor` while the modal editor is open.
    pub fn filterMessageForRoot(self: *Management, root: win.HWND, message: *win.MSG) bool {
        if (self.dialog.hwnd() != null and self.dialog.hwnd() == root) {
            return self.dialog.filterMessageForRoot(root, message);
        }
        return self.shell.filterMessageForRoot(self.window, root, message, true, self, true, window_shell.thunk0(Management, Management.resize));
    }

    fn raiseEditor(self: *const Management) bool {
        const owner = self.dialog.hwnd() orelse if (self.isConfirming()) self.window else return false;
        windows.recallOwnedWindow(owner);
        return true;
    }

    pub fn editAllowed(self: *const Management) bool {
        if (self.shell.host_port) |port| return port.query(.management_edit_allowed);
        return false;
    }

    pub fn editingId(self: Management) []const u8 {
        return self.editing orelse "";
    }

    pub fn items(self: Management) []const storage.Item {
        return self.displayed_rows;
    }

    fn clearIdentity(existing: *?[]u8) void {
        if (existing.*) |old| allocator.free(old);
        existing.* = null;
    }

    fn setSelectionIdentity(self: *Management, value: []const u8) void {
        setIdentity(&self.selection, value) catch {
            clearIdentity(&self.selection);
            self.list_update_failed = true;
        };
    }

    pub fn selectedIndex(self: Management) ?usize {
        const selected = windows.listSelectedIndex(self.list) orelse return null;
        return if (selected < self.items().len) selected else null;
    }

    fn setIdentity(existing: *?[]u8, value: []const u8) !void {
        if (value.len == 0) {
            clearIdentity(existing);
            return;
        }
        if (existing.*) |old| {
            if (std.mem.eql(u8, old, value)) return;
        }
        const copy = try allocator.dupe(u8, value);
        if (existing.*) |old| allocator.free(old);
        existing.* = copy;
    }

    pub fn refresh(self: *Management) void {
        if (self.list == null) return;
        if (!self.refresh_coalescer.beginOrDefer()) return;
        defer {
            self.refresh_coalescer.active = false;
            self.updateActions();
        }
        while (true) {
            self.refreshView();
            if (!self.refresh_coalescer.nextPass()) break;
        }
    }

    fn refreshView(self: *Management) void {
        const st = self.storage orelse return;
        const current = self.editingId();
        const data = st.snapshot.data;
        var choice: usize = 0;
        for (data.profiles, 1..) |profile, i| {
            if (std.mem.eql(u8, current, profile.id)) {
                choice = i;
                break;
            }
        }
        if (current.len != 0 and choice == 0) {
            clearIdentity(&self.editing);
            clearIdentity(&self.selection);
        }
        var text: []const u8 = "共通の弾幕はすべてのチャンネルで使えます。";
        if (choice != 0) {
            const profile = data.profiles[choice - 1];
            text = if (profile.channel.len == 0) "チャンネル未連携" else profile.channel;
        }
        self.setChannelText(text);
        const scope_was_failed = self.scope_update_failed;
        self.scope_update_failed = false;
        self.scope_choices.syncComboSnapshot(self.scope, "共通の弾幕", st.snapshot, scope_was_failed) catch {
            self.scope_update_failed = true;
        };
        const scope_enabled = !self.scope_update_failed;
        window_shell.setEnabledIfChanged(self.scope, scope_enabled);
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
        const was_failed = self.list_update_failed;
        self.list_update_failed = false;
        self.publishList() catch {
            _ = windows.setVirtualListCount(self.list, 0, win.LVSICF_NOINVALIDATEALL);
            self.list_update_failed = true;
            self.setAlertNotice("管理一覧を更新できませんでした。管理画面を開き直してください。");
            return;
        };
        if (self.list_update_failed) {
            self.setAlertNotice("管理一覧を更新できませんでした。管理画面を開き直してください。");
        } else if (was_failed) {
            self.setNotice("");
        }
    }

    fn publishList(self: *Management) !void {
        const st = self.storage orelse return;
        const bufs = &self.ui_buffers;
        const scope = self.editingId();
        const data = st.snapshot.data;
        const source = try data.itemsFor(scope);
        const shortcut_hash = ShortcutLabels.computeHash(&data.preferences);
        const same_scope_and_labels = self.displayed_lease != null and
            std.mem.eql(u8, self.displayed_scope, scope) and
            self.displayed_shortcut_hash == shortcut_hash;
        const already_matches = same_scope_and_labels and
            storage.itemsEqlShallow(self.displayed_rows, source);

        const native_count = win.SendMessageW(self.list, win.LVM_GETITEMCOUNT, 0, 0);
        if (already_matches and native_count == @as(win.LRESULT, @intCast(self.displayed_rows.len))) {
            const selected = self.selectedIndex();
            const displayed = if (selected) |index| self.displayed_rows[index].id else "";
            if (!std.mem.eql(u8, self.selection orelse "", displayed)) self.paintSelection(self.displayed_rows);
            return;
        }

        const lease = st.snapshot.acquireLease();
        errdefer lease.release();
        const resolved_scope: []const u8 = if (scope.len == 0)
            ""
        else if (lease.findProfile(scope)) |profile|
            profile.id
        else
            return error.ProfileMissing;
        const rows = try lease.itemsFor(resolved_scope);

        const prev_empty = self.displayed_lease != null and self.displayed_rows.len == 0;
        const prev_same_scope = self.displayed_lease != null and std.mem.eql(u8, self.displayed_scope, resolved_scope);
        const flags: win.LPARAM = if (prev_same_scope)
            win.LVSICF_NOINVALIDATEALL | win.LVSICF_NOSCROLL
        else
            win.LVSICF_NOINVALIDATEALL;

        const redraw = windows.RedrawGuard.begin(self.list);
        defer redraw.end();
        if (!windows.setVirtualListCount(self.list, rows.len, flags)) {
            return error.UpdateManagementListCount;
        }

        if (self.displayed_lease) |prev| prev.release();
        self.displayed_lease = lease;
        self.displayed_scope = resolved_scope;
        self.displayed_rows = rows;
        self.displayed_shortcut_hash = bufs.shortcut_labels.sync(&data.preferences);
        if (self.selection == null and prev_empty and rows.len != 0 and prev_same_scope) {
            self.setSelectionIdentity(rows[0].id);
        }
        self.paintSelection(rows);
    }

    fn paintSelection(self: *Management, rows: []const storage.Item) void {
        const current_sel = windows.listSelectedIndex(self.list);
        const previous_selection = self.selection orelse {
            windows.listSetSingleSelectionFrom(self.list, current_sel, null, false);
            return;
        };
        if (rows.len == 0) {
            windows.listSetSingleSelectionFrom(self.list, current_sel, null, false);
            clearIdentity(&self.selection);
            return;
        }
        const retained = storage.findItemId(rows, previous_selection);
        if (retained == null) setIdentity(&self.selection, rows[0].id) catch {
            windows.listSetSingleSelectionFrom(self.list, current_sel, null, false);
            clearIdentity(&self.selection);
            self.list_update_failed = true;
            return;
        };
        const target = retained orelse 0;
        windows.listSetSingleSelectionFrom(self.list, current_sel, target, true);
    }

    fn reconcileSelection(self: *Management) void {
        if (self.refreshFailed()) return;
        const lease = (self.displayed_lease orelse return).retain();
        defer lease.release();
        const rows = self.displayed_rows;
        const selected = self.selectedIndex();
        if (self.refreshFailed()) return;
        const displayed = if (selected) |index| rows[index].id else "";
        if (!std.mem.eql(u8, self.selection orelse "", displayed)) self.paintSelection(rows);
    }

    fn setChannelText(self: *Management, value: []const u8) void {
        _ = self.ui_buffers.last_channel_text.set(self.channel, value);
    }

    pub fn updateActions(self: *Management) void {
        if (self.list == null or self.refresh_coalescer.active) return;
        self.updateActionsFor(self.editAllowed());
    }

    pub fn updateActionsFor(self: *Management, edit_allowed: bool) void {
        if (self.list == null or self.refresh_coalescer.active) return;
        const st = self.storage orelse return;
        const bufs = &self.ui_buffers;
        self.last_applied_edit_allowed = edit_allowed;
        self.selection_sync_pending = false;
        const permission = edit_allowed and !self.isEditing();
        const ready = permission and !self.refreshFailed();
        const selected = self.selectedIndex();
        const count = self.items().len;
        const next_actions: ActionsCache = .{
            .permission = permission,
            .ready = ready,
            .has_selection = selected != null,
            .can_up = selected != null and selected.? > 0,
            .can_down = selected != null and selected.? + 1 < count,
            .can_move = selected != null and (self.editingId().len != 0 or st.snapshot.data.profiles.len != 0),
        };
        if (bufs.last_actions == null or !std.meta.eql(bufs.last_actions.?, next_actions)) {
            bufs.last_actions = next_actions;
            for (buttons, self.item_buttons) |button, hwnd| {
                const enabled = permission and switch (button.id) {
                    .add => ready,
                    .up => next_actions.can_up,
                    .down => next_actions.can_down,
                    .move => next_actions.can_move,
                    else => next_actions.has_selection,
                };
                window_shell.setEnabledIfChanged(hwnd, enabled);
            }
            window_shell.setEnabledIfChanged(self.profile_add, ready);
            window_shell.setEnabledIfChanged(self.profile_menu, ready);
        }
    }

    pub fn selectScope(self: *Management) !void {
        const st = self.storage orelse return error.ProfileMissing;
        const i = windows.getComboChoice(self.scope) orelse return error.ProfileMissing;
        const id = self.scope_choices.resolve(st.snapshot.data, i) orelse return error.ProfileMissing;
        try setIdentity(&self.editing, id);
        clearIdentity(&self.selection);
        const current_channel = if (st.snapshot.data.findProfile(self.editingId())) |profile|
            (if (profile.channel.len == 0) "チャンネル未連携" else profile.channel)
        else
            "共通の弾幕はすべてのチャンネルで使えます。";
        self.refresh_coalescer.beginGuard();
        self.setChannelText(current_channel);
        self.refreshList();
        if (self.refresh_coalescer.endGuardAndTakePending()) self.refresh() else self.updateActions();
    }

    fn hide(self: *Management) void {
        if (!self.isEditing()) {
            _ = win.ShowWindow(self.window, win.SW_HIDE);
        }
    }

    fn returnToPalette(self: *Management) void {
        if (self.raiseEditor() or self.isEditing()) return;
        if (self.shell.host_port) |port| port.send(.management_back);
    }

    pub fn changed(self: *Management, new_selection: ?[]const u8) void {
        self.changedWithNotice(new_selection, "保存しました。");
    }

    pub fn changedWithNotice(self: *Management, new_selection: ?[]const u8, success: []const u8) void {
        self.setSelectionIdentity(new_selection orelse "");
        self.publishChange(success);
    }

    fn publishChange(self: *Management, success: []const u8) void {
        self.publishing_change = true;
        defer self.publishing_change = false;
        // Notify host immediately so `App.library_revision` and Palette stay synchronized with persisted state.
        const palette_failed = if (self.shell.host_port) |port| port.query(.management_changed) else false;
        self.refresh();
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
        clearIdentity(&self.selection);
        self.refresh();
        if (!self.refreshFailed()) self.setNotice("一覧を更新しました。対象を選び直してください。");
        self.reconcileSelection();
    }

    pub fn restoreEditing(self: *Management, scope: []const u8) void {
        if (!std.mem.eql(u8, self.editingId(), scope)) {
            setIdentity(&self.editing, scope) catch {
                self.scope_update_failed = true;
            };
        }
    }

    pub fn setNotice(self: *Management, value: []const u8) void {
        self.setNoticeKind(value, false);
    }

    pub fn setAlertNotice(self: *Management, value: []const u8) void {
        self.setNoticeKind(value, true);
    }

    pub const channel_lookup_notice = "チャンネルを確認しています…";

    fn setNoticeKind(self: *Management, value: []const u8, is_error: bool) void {
        const base_error = is_error and value.len != 0;
        const unchanged_base = if (self.base_notice) |cur| std.mem.eql(u8, cur, value) else value.len == 0;
        const warning = if (self.parent_restore != null) parent_restore_notice else "";
        const effective_error = base_error or warning.len != 0;
        self.lookup_notice_active = !is_error and std.mem.eql(u8, value, channel_lookup_notice);
        // Fast-path pre-check: when notice content and alert tone are unchanged, skip formatting and Win32 calls.
        if (unchanged_base and self.notice_base_is_error == base_error and
            self.notice_banner.isAlert() == effective_error and
            self.notice_banner.isVisible() == (value.len != 0 or warning.len != 0))
        {
            return;
        }
        const separator = if (value.len != 0 and warning.len != 0) "\r\n" else "";
        var stack = std.heap.stackFallback(512, allocator);
        const scratch = stack.get();
        const labelled = if (value.len != 0 or warning.len != 0)
            std.fmt.allocPrint(scratch, "通知：{s}{s}{s}", .{ value, separator, warning }) catch null
        else
            null;
        defer if (labelled) |text| scratch.free(text);
        const text = labelled orelse if (value.len != 0) value else warning;
        const toggled = self.notice_banner.setChecked(self.notice, text, effective_error) orelse return;
        self.notice_base_is_error = base_error;
        if (!unchanged_base) {
            if (value.len == 0) {
                if (self.base_notice) |old| allocator.free(old);
                self.base_notice = null;
            } else if (allocator.dupe(u8, value)) |duped| {
                if (self.base_notice) |old| allocator.free(old);
                self.base_notice = duped;
            } else |_| {
                if (self.base_notice) |old| allocator.free(old);
                self.base_notice = null;
            }
        }
        if (toggled) self.resize();
    }

    pub fn updateParentRestoreNotice(self: *Management) void {
        const value = self.base_notice orelse "";
        self.setNoticeKind(value, self.notice_base_is_error and value.len != 0);
    }

    fn ownsParentRestore(self: *const Management, request: ParentRestore) bool {
        return self.dialog.lifecycle.generation == request.generation and self.dialog.hwnd() == null and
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
        const enabled = window_shell.ModalDialogShell.tryEnableParent(request.parent);
        if (self.parent_restore == null or !std.meta.eql(self.parent_restore.?, request)) return false;
        if (!self.ownsParentRestore(request)) {
            self.parent_restore = null;
            return false;
        }
        if (!enabled) return false;
        self.parent_restore = null;
        self.updateParentRestoreNotice();
        return true;
    }

    fn showErrorText(self: *Management, message: []const u8) void {
        if (self.dialog.hwnd() != null) {
            self.dialog.setStatus(message);
        } else {
            self.setAlertNotice(message);
        }
    }

    pub fn showError(self: *Management, err: anyerror) void {
        if (err == error.ChannelMissing) {
            const key = if (self.storage) |st| st.snapshot.data.preferences.shortcut_keys[@intFromEnum(shortcuts.Action.palette)] else "";
            const chord = shortcuts.parse(key) catch null;
            var key_buffer: [30]u8 = undefined;
            var message: [240]u8 = undefined;
            const details = windows.fmtTruncate(&message, "YouTubeを前面にし、{s} でパレットを開いて連携してください。", .{shortcuts.label(chord, &key_buffer)});
            self.showErrorText(details);
            return;
        }
        if (messages.managementChannelError(err)) |message| return self.showErrorText(message);
        self.showErrorText(messages.managementSaveError(err));
    }

    fn command(self: *Management, id: u16, notification: u16) !void {
        if (self.refresh_coalescer.isActive() or self.publishing_change or self.dialog.isSaving()) return;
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
                if (self.shell.host_port) |port| port.send(.{ .management_support = self.support });
            }
            return;
        }
        if (self.dialog.isOpening() or self.isConfirming() or self.raiseEditor() or !self.editAllowed()) return;
        const row_command = id >= @intFromEnum(Id.edit) and id <= @intFromEnum(Id.assignment);
        if (self.refreshFailed()) {
            if (row_command) self.recoverSelection();
            return;
        }
        const lease = if (self.displayed_lease) |held| held.retain() else null;
        defer if (lease) |held| held.release();
        const rows = self.displayed_rows;
        const scope = self.displayed_scope;
        const selected = self.selectedIndex();
        if (row_command and self.refreshFailed()) return self.recoverSelection();
        const st = self.storage orelse return;
        const row = if (selected) |i| if (i < rows.len) rows[i] else null else null;
        if (row_command) {
            _ = try st.snapshot.data.itemsFor(scope);
        } else if (id == @intFromEnum(Id.add)) {
            _ = try st.snapshot.data.itemsFor(self.editingId());
        }
        switch (id) {
            @intFromEnum(Id.add) => try self.dialog.openAt(self.editorHost(), .add_item, null, self.editingId()),
            @intFromEnum(Id.edit) => if (row) |item| try self.dialog.openAt(self.editorHost(), .edit_item, item, scope),
            @intFromEnum(Id.move) => if (row) |item| try self.dialog.openAt(self.editorHost(), .move_item, item, scope),
            @intFromEnum(Id.duplicate) => if (row) |item| try self.runItemCommand(scope, .{ .duplicate = item.id }),
            @intFromEnum(Id.up) => if (row) |item| try self.runItemCommand(scope, .{ .up = item.id }),
            @intFromEnum(Id.down) => if (row) |item| try self.runItemCommand(scope, .{ .down = item.id }),
            @intFromEnum(Id.delete) => if (row) |item| {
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
                if (try self.confirmMessage(message, wide("弾幕を削除")) and self.editAllowed() and
                    !self.isEditing() and !self.refreshFailed() and self.storage != null and
                    self.storage.?.snapshot.version == snapshot_version and
                    std.mem.eql(u8, self.editingId(), target_scope))
                    try self.runItemCommand(target_scope, .{ .delete = target_id });
            },
            @intFromEnum(Id.assignment) => if (row) |item| try self.runAssignmentMenu(scope, item),
            @intFromEnum(Id.add_profile) => try self.dialog.openAt(self.editorHost(), .add_profile, null, self.editingId()),
            @intFromEnum(Id.profile_menu) => try self.runProfileMenu(),
            else => {},
        }
    }

    fn runProfileMenu(self: *Management) !void {
        const st0 = self.storage orelse return;
        const snapshot_version = st0.snapshot.version;
        const target_scope = try allocator.dupe(u8, self.editingId());
        defer allocator.free(target_scope);
        const menu = win.CreatePopupMenu() orelse return error.ManagementMenu;
        defer _ = win.DestroyMenu(menu);
        const enabled: u32 = if (target_scope.len != 0) win.MF_STRING else win.MF_STRING | win.MF_GRAYED;
        _ = win.AppendMenuW(menu, enabled, 1, wide("名前を変更…"));
        _ = win.AppendMenuW(menu, win.MF_STRING, 2, wide("現在のチャンネルと連携…"));
        _ = win.AppendMenuW(menu, enabled, 3, wide("チャンネル連携を解除"));
        _ = win.AppendMenuW(menu, enabled, 4, wide("配信者と弾幕を削除…"));
        const choice = self.trackMenu(self.profile_menu, menu);
        const st = self.storage orelse return;
        if (choice == 0 or !self.editAllowed() or self.isEditing() or self.refreshFailed() or
            st.snapshot.version != snapshot_version or !std.mem.eql(u8, self.editingId(), target_scope)) return;
        switch (choice) {
            1 => try self.dialog.openAt(self.editorHost(), .rename_profile, null, target_scope),
            2 => {
                if (self.shell.host_port) |port| port.send(.{ .management_start_channel_lookup = .{
                    .origin = target_scope,
                    .return_to_palette = false,
                } });
            },
            3 => {
                _ = try st.db.applyProfile(st.snapshot, .{ .unbind = target_scope });
                self.changed(null);
            },
            4 => {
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
                if (try self.confirmMessage(message, wide("配信者を削除")) and self.editAllowed() and
                    !self.isEditing() and !self.refreshFailed() and self.storage != null and
                    self.storage.?.snapshot.version == snapshot_version)
                {
                    const live = self.storage.?;
                    _ = try live.db.applyProfile(live.snapshot, .{ .delete = id });
                    self.changed(null);
                }
            },
            else => {},
        }
    }

    fn runAssignmentMenu(self: *Management, scope: []const u8, item: storage.Item) !void {
        const st0 = self.storage orelse return;
        const library = st0.snapshot.acquireLease();
        defer library.release();
        const slots = [2]?storage.Item{
            if (self.slotOwner(1)) |owner| owner.* else null,
            if (self.slotOwner(2)) |owner| owner.* else null,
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
        const choice = self.trackMenu(self.item_buttons[7], menu);
        if (choice == 4) {
            if (self.shell.host_port) |port| port.send(.management_shortcuts);
            return;
        }
        const st = self.storage orelse return;
        if (choice == 0 or choice == item.slot or !self.editAllowed() or self.isEditing() or self.refreshFailed() or
            !library.matches(st.snapshot) or !std.mem.eql(u8, self.editingId(), scope)) return;
        if (choice <= 2) if (slots[choice - 1]) |current| {
            var old_buffer: [323]u8 = undefined;
            var new_buffer: [323]u8 = undefined;
            var move_buffer: [96]u8 = undefined;
            const move_hint = if (item.slot != 0) try std.fmt.bufPrint(&move_buffer, "\r\nキー{d}は未割当になります。", .{item.slot}) else "";
            const message = try std.fmt.allocPrint(allocator, "弾幕キー {d} の割当を変更します。\r\n現在：{s}\r\n変更後：{s}\r\n現在の弾幕の割当は解除されます。{s}", .{
                choice, confirmationName(current.name, &old_buffer), confirmationName(item.name, &new_buffer), move_hint,
            });
            defer allocator.free(message);
            if (!try self.confirmMessage(message, wide("キー割当の変更")) or !self.editAllowed() or self.isEditing() or self.refreshFailed() or
                self.storage == null or !library.matches(self.storage.?.snapshot) or !std.mem.eql(u8, self.editingId(), scope)) return;
        };
        const live = self.storage orelse return;
        var ids: [2][]const u8 = .{ "", "" };
        for (slots, &ids) |current, *id| {
            if (current) |r| {
                if (r.slot != item.slot) id.* = r.id;
            }
        }
        if (choice <= 2) ids[choice - 1] = item.id;
        if (try live.db.assignSlots(live.snapshot, scope, if (ids[0].len == 0) null else ids[0], if (ids[1].len == 0) null else ids[1])) {
            self.restoreEditing(scope);
            self.changed(item.id);
        }
    }

    fn runItemCommand(self: *Management, scope: []const u8, value: storage.ItemCommand) !void {
        const st = self.storage orelse return;
        const selected_id = st.db.applyItem(st.snapshot, scope, value) catch |err| {
            if (err == error.CannotMoveItem and (value == .up or value == .down)) return;
            return err;
        };
        const selected: ?[]const u8 = if (selected_id.len != 0) selected_id.slice() else null;
        self.restoreEditing(scope);
        self.changedWithNotice(selected, if (value == .delete) "削除しました。" else "保存しました。");
    }

    pub fn trackMenu(self: *Management, anchor: win.HWND, menu: win.HMENU) usize {
        const port = self.shell.host_port;
        if (port) |p| p.send(.{ .management_popup = true });
        defer if (port) |p| p.send(.{ .management_popup = false });
        return windows.trackAnchoredPopupMenu(self.window, anchor, menu, 0);
    }

    pub fn linkFromPalette(self: *Management) void {
        if (self.shell.host_port) |port| port.send(.{ .management_start_channel_lookup = .{
            .origin = "",
            .return_to_palette = true,
        } });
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
        if (return_to_palette and self.dialog.hwnd() == null and !self.isEditing()) self.returnToPalette();
    }

    pub fn onEditorCancelled(self: *Management, return_to_palette: bool) void {
        self.updateActions();
        if (return_to_palette and self.dialog.hwnd() == null and !self.isEditing()) self.returnToPalette();
    }

    pub fn confirmMessage(self: *Management, message: []const u8, title: [:0]const u16) !bool {
        var stack = std.heap.stackFallback(512, allocator);
        const scratch = stack.get();
        const utf16 = try std.unicode.utf8ToUtf16LeAllocZ(scratch, message);
        defer scratch.free(utf16);
        return self.confirm(self.window, utf16, title);
    }

    pub fn confirm(self: *Management, owner: win.HWND, message: [:0]const u16, title: [:0]const u16) bool {
        self.confirm_depth +|= 1;
        defer if (self.confirm_depth > 0) {
            self.confirm_depth -= 1;
        };
        return window_shell.ModalDialogShell.confirmWithPort(
            self.shell.host_port,
            .management_confirm,
            owner,
            message,
            title,
            win.MB_YESNO | win.MB_DEFBUTTON2 | win.MB_ICONQUESTION,
        );
    }

    pub fn resize(self: *Management) void {
        if (self.list == null or self.support == null) return;
        self.shell.arrangeLayout(self.window, 20, 344, null, @intFromBool(self.notice_banner.isVisible()), self, layoutPass);
        var list_rect: win.RECT = undefined;
        if (win.GetClientRect(self.list, &list_rect) != 0) {
            const full_px = list_rect.right - list_rect.left;
            if (full_px > 0 and (full_px != self.last_list_width or self.shell.dpi.value != self.last_list_dpi)) {
                self.last_list_width = full_px;
                self.last_list_dpi = self.shell.dpi.value;
                const redraw = windows.RedrawGuard.begin(self.list);
                defer redraw.end();
                _ = win.SendMessageW(self.list, win.LVM_SETCOLUMNWIDTH, 0, @divTrunc(full_px * 3, 10));
                _ = win.SendMessageW(self.list, win.LVM_SETCOLUMNWIDTH, 1, @max(@divTrunc(full_px * 7, 10) - self.shell.dpi.pixels(105), self.shell.dpi.pixels(90)));
                _ = win.SendMessageW(self.list, win.LVM_SETCOLUMNWIDTH, 2, self.shell.dpi.pixels(90));
            }
        }
    }

    fn layoutPass(self: *Management, width: i32, height: i32, apply: bool) i32 {
        const notice_visible = self.notice_banner.isVisible();
        const dpi = self.shell.dpi;
        const Space = layout_ui.Space;
        const m = layout_ui.Metrics.fromFont(dpi, self.shell.font.line_height);
        const area = (layout_ui.Rect{
            .x = 0,
            .y = 0,
            .width = width,
            .height = height,
        }).inset(Space.md);
        const p = layout_ui.Placer(WindowShell).init(if (apply) &self.shell else null);
        var stack = p.stack(area, Space.xs);

        // Top scope & profile controls
        p.place(self.manual, stack.row(m.label));
        p.place(self.scope, layout_ui.comboDropdown(stack.row(m.combo), 194));
        {
            var profile_row = layout_ui.HStack.init(stack.row(m.button), Space.sm);
            const slots = profile_row.splitEqual(2);
            p.place(self.profile_add, slots[0]);
            p.place(self.profile_menu, slots[1]);
        }
        p.place(self.channel, stack.row(m.caption));

        // Bottom controls anchored from bottom up so the list fills remaining height
        {
            var nav_row = layout_ui.HStack.init(stack.bottomRow(m.button), Space.sm);
            const slots = nav_row.splitEqual(2);
            // Match creation/Tab order: back (left) -> support (right)
            p.place(self.back, slots[0]);
            p.place(self.support, slots[1]);
        }
        if (stack.optionalBottomRow(notice_visible, @max(44, m.caption * 2 + Space.xs))) |notice_rect| {
            p.place(self.notice, notice_rect);
        }
        {
            var lower_row = layout_ui.HStack.init(stack.bottomRow(m.button), Space.xs);
            const button_space = lower_row.remainingWidth() - Space.xs * 3;
            for (self.item_buttons[4..], lowerButtonWidthsUnits(button_space)) |button, button_width| {
                p.place(button, lower_row.fixed(button_width));
            }
        }
        {
            // Separate destructive delete action from regular editing actions with extra visual space.
            const row_rect = stack.bottomRow(m.button);
            var upper_row = layout_ui.HStack.init(row_rect, Space.xs);
            const delete_width = @max(68, @divTrunc(row_rect.width - Space.lg - 2 * Space.xs, 4));
            p.place(self.item_buttons[3], upper_row.fixedRight(delete_width));
            upper_row.spacerRight(Space.lg - Space.xs);
            const edit_slots = upper_row.splitEqual(3);
            for (self.item_buttons[0..3], edit_slots) |button, rect| {
                p.place(button, rect);
            }
        }

        // Virtual ListView fills remaining middle space
        p.place(self.list, stack.fill(92));
        return stack.requiredHeight(Space.md);
    }

    fn formatRowNameWide(self: *const Management, idx: usize, buf: []u16) []const u16 {
        if (idx >= self.displayed_rows.len) return &.{};
        var pos: usize = 0;
        windows.appendText(buf, &pos, self.displayed_rows[idx].name);
        return buf[0..pos];
    }

    fn notify(self: *Management, header: *const win.NMHDR) win.LRESULT {
        if (header.hwndFrom != self.list) return 0;
        switch (@as(i32, @bitCast(header.code))) {
            windows.lvn_getdispinfow => {
                const disp: *win.NMLVDISPINFOW = @ptrCast(@alignCast(@constCast(header)));
                if ((disp.item.mask & win.LVIF_TEXT) != 0 and disp.item.iItem >= 0) {
                    const idx: usize = @intCast(disp.item.iItem);
                    if (idx < self.displayed_rows.len) {
                        const item = self.displayed_rows[idx];
                        var buf: [512]u16 = undefined;
                        const src: []const u16 = switch (disp.item.iSubItem) {
                            0 => blk: {
                                var pos: usize = 0;
                                windows.appendText(&buf, &pos, item.name);
                                break :blk buf[0..pos];
                            },
                            1 => blk: {
                                var pos: usize = 0;
                                windows.appendText(&buf, &pos, item.text);
                                break :blk buf[0..pos];
                            },
                            2 => self.ui_buffers.shortcut_labels.slotWide(self.displayed_scope.len != 0, item.slot),
                            else => &.{},
                        };
                        windows.writeDispInfoWide(&disp.item, src);
                    } else {
                        windows.writeDispInfoWide(&disp.item, &.{});
                    }
                }
            },
            windows.lvn_odfinditemw => {
                const find: *const win.NMLVFINDITEMW = @ptrCast(@alignCast(header));
                return windows.handleVirtualFindItem(find, self.displayed_rows.len, self, formatRowNameWide);
            },
            windows.lvn_itemchanged => {
                const item_change: *const win.NMLISTVIEW = @ptrCast(@alignCast(header));
                if ((item_change.uChanged & win.LVIF_STATE) != 0 and
                    ((item_change.uOldState ^ item_change.uNewState) & win.LVIS_SELECTED) != 0 and
                    !self.refresh_coalescer.isActive() and !self.dialog.isSaving() and !self.publishing_change)
                {
                    const selection = self.selectedIndex();
                    const id = if (selection) |index| self.items()[index].id else "";
                    self.setSelectionIdentity(id);
                    if (selection == null and (item_change.uNewState & win.LVIS_SELECTED) == 0) {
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

const view_window_hooks = window_shell.makeWindowHooks(Management, .{
    .roleEntries = Management.roleEntries,
    .resize = Management.resize,
});

const viewProcedure = window_shell.makeWndProc(Management, &view_window_hooks, .{ .track_minimum = true, .unbound_ctl_color = true }, onViewMessage);

fn onViewMessage(self: *Management, hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) win.LRESULT {
    switch (message) {
        win.DM_GETDEFID => return windows.defaultButtonResult(@intFromEnum(Id.edit)),
        win.WM_ACTIVATE => if (windows.low(wparam) != win.WA_INACTIVE and !self.presenting) self.updateActions(),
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
    var buffer: [323]u8 = undefined;
    try std.testing.expectEqualStrings("一 二 三", confirmationName("一\n二\u{2028}三", &buffer));
    try std.testing.expectEqualStrings("👏" ** 80 ++ "…", confirmationName("👏" ** 81, &buffer));
}

test "desktop layout keeps space for long management actions at the viewport minimum" {
    const button_space = 344 - 2 * layout_ui.Space.md - 3 * layout_ui.Space.xs;
    const widths = lowerButtonWidthsUnits(button_space);
    try std.testing.expect(widths[0] >= 49);
    try std.testing.expectEqual(widths[0], widths[1]);
    try std.testing.expectEqual(@as(i32, 114), widths[2]);
    try std.testing.expectEqual(@as(i32, 80), widths[3]);
    try std.testing.expect(widths[0] + widths[1] + widths[2] + widths[3] <= button_space);
}
