//! Unified single-window Palette shell hosting three symmetric tabs (`DanmakuTab`,
//! `ReactionTab`, `ShortcutTab`), integrated `PaletteLibrary` CRUD, priority-ordered
//! `FeedbackState`, and diff-only `PaletteUiProjection` reconciliation.
const std = @import("std");
const domain = @import("domain");
const storage = @import("storage");
const windows = @import("desktop_win");
const desktop_core = @import("desktop_core");
const layout_ui = desktop_core.layout;
const ui_tokens = desktop_core.ui_tokens;
const ui_state = desktop_core.ui_state;
const viewport = @import("viewport.zig");
const model = @import("palette_model.zig");
const danmaku_tab_mod = @import("palette_danmaku_tab.zig");
const reaction_tab_mod = @import("palette_reaction_tab.zig");
const shortcuts_tab_mod = @import("palette_shortcuts.zig");
const library_mod = @import("palette_library.zig");
const host_bridge = @import("host_bridge.zig");
const window_shell = @import("window_shell.zig");
const WindowShell = window_shell.WindowShell;
const NoticeBanner = window_shell.NoticeBanner;
const ui_contract = @import("ui_contract");
const win = windows.api;

pub const class = ui_contract.palette_class;
pub const editor_class = library_mod.editor_class;
pub const ChannelRequest = library_mod.ChannelRequest;
pub const Id = ui_contract.PaletteId;
pub const SortOrder = model.SortOrder;
pub const ScopeFilter = model.ScopeFilter;
pub const ActiveTab = ui_state.ActiveTab;
pub const ReactionOptions = host_bridge.ReactionChoice;

const Tokens = ui_tokens.PaletteTokens;
pub const minimum_width: i32 = Tokens.minimum_width;
pub const compact_width: i32 = Tokens.compact_width;

const default_status_text = "行の右端「入力」またはダブルクリック・Enter でチャット欄へ挿入します。";

pub const Palette = struct {
    pub const Row = model.Row;
    const DanmakuTab = danmaku_tab_mod.DanmakuTab;
    const ReactionTab = reaction_tab_mod.ReactionTab;
    const ShortcutTab = shortcuts_tab_mod.ShortcutTab;
    const PaletteLibrary = library_mod.PaletteLibrary;

    window: win.HWND = null,
    shell: WindowShell = .{},

    // Shared header & feedback chrome
    tab_danmaku: win.HWND = null,
    tab_reaction: win.HWND = null,
    tab_shortcuts: win.HWND = null,
    support_button: win.HWND = null,
    alert_notice: win.HWND = null,
    alert_banner: NoticeBanner = .{},
    message: win.HWND = null,
    last_message: windows.CachedText = .{},
    feedback: ui_state.FeedbackState = .{},

    // Symmetric child tab controllers & library manager
    danmaku: DanmakuTab = .{},
    reaction: ReactionTab = .{},
    shortcuts_tab: ShortcutTab = .{},
    library: PaletteLibrary = .{},

    // Shell state & declarative UI projection cache
    active_tab: ActiveTab = .danmaku,
    last_projection: ?ui_state.PaletteUiProjection = null,
    tx: window_shell.UiTx = .{},
    pending_focus_sync: bool = false,
    projection_sync_pending: bool = false,
    operations_allowed: bool = true,
    stop_active: bool = false,
    was_presented: bool = false,
    key_capture_suspended: bool = false,

    pub fn attachStorage(self: *Palette, db: *storage.Store, snapshot: *storage.Snapshot) void {
        self.library.attachStorage(db, snapshot);
        if (self.window != null) self.reconcileUi();
    }

    pub const HydrateOptions = struct {
        host_port: ?host_bridge.HostPort,
        db: *storage.Store,
        snapshot: *storage.Snapshot,
        effective_profile_id: []const u8,
        registration_label: []const u8,
        operations_allowed: bool,
        stop_active: bool,
    };

    pub fn openAndHydrate(self: *Palette, opts: HydrateOptions) !void {
        self.tx.begin();
        defer self.tx.end(self, commitUi);
        self.shell.host_port = opts.host_port;
        try self.open();
        self.attachStorage(opts.db, opts.snapshot);
        self.refreshSnapshot(opts.snapshot, opts.effective_profile_id);
        self.resetReaction(opts.snapshot.data.preferences);
        self.resetShortcutsFromPreferences(opts.snapshot.data.preferences);
        self.registrationStatus(opts.registration_label);
        self.operationButtons(opts.operations_allowed, opts.stop_active);
    }

    pub fn open(self: *Palette) !void {
        if (!windows.ensureListViewControls()) return error.CreatePaletteControl;
        if (!windows.registerClass(class, handle)) return error.RegisterPalette;
        try PaletteLibrary.registerEditorClass();
        _ = try self.danmaku.ensureRowsStorage();
        errdefer self.close();

        self.window = self.shell.createTopLevel(
            class,
            windows.wide("ChatPalette"),
            Tokens.initial_width,
            Tokens.initial_height,
            self,
        ) catch |err| return if (err == error.CreateWindowFailed) error.CreatePalette else err;
        self.library.bindHost(self.libraryHost());

        // Shared top tab bar & menu
        self.tab_danmaku = try viewport.createControl(self.window, "BUTTON", "弾幕", win.BS_CHECKBOX | win.BS_PUSHLIKE | win.WS_TABSTOP, Id.tab_danmaku);
        self.tab_reaction = try viewport.createControl(self.window, "BUTTON", "リアクション", win.BS_CHECKBOX | win.BS_PUSHLIKE | win.WS_TABSTOP, Id.tab_reaction);
        self.tab_shortcuts = try viewport.createControl(self.window, "BUTTON", "キー設定", win.BS_CHECKBOX | win.BS_PUSHLIKE | win.WS_TABSTOP, Id.tab_shortcuts);
        self.support_button = try viewport.createControl(self.window, "BUTTON", ui_contract.ui_labels.support_menu_button, win.WS_TABSTOP, Id.support);

        // Shared top alert banner (priority-resolved via FeedbackState)
        self.alert_notice = try viewport.createControlHidden(self.window, "STATIC", "", win.SS_NOPREFIX, null);

        // Child tabs (all direct children of self.window so Tab order & WM_COMMAND stay unified)
        try self.danmaku.create(self.window, self.shell.dpi, self.danmakuHost());
        try self.reaction.create(self.window);
        try self.shortcuts_tab.create(self.window, self.currentPrefs().shortcut_keys);

        // Shared bottom status line
        self.feedback.setStatus(default_status_text);
        self.message = try viewport.createControl(self.window, "STATIC", default_status_text, win.SS_NOPREFIX, null);

        window_shell.applyRoleFonts(self.shell.font, self.window, &self.roleEntries(), true);
        self.last_projection = null;
        self.danmaku.syncCardMetrics(self.shell.dpi, self.shell.font.line_height);
        self.tx.begin();
        defer self.tx.end(self, commitUi);
        self.tx.markFeedback();
        self.tx.markProjection();
        self.tx.markLayout();
    }

    pub fn close(self: *Palette) void {
        self.danmaku.cancelSearchDebounce();
        self.setKeyCaptureSuspended(false);
        const saved_port = self.shell.host_port;
        const saved_storage = self.library.storage;
        self.library.close();
        self.shortcuts_tab.deinit();
        self.shell.closeWindow(&self.window);
        self.danmaku.deinitResources();
        self.* = .{
            .shell = .{ .host_port = saved_port },
            .library = .{ .storage = saved_storage },
        };
    }

    fn roleEntries(self: *const Palette) [2 + DanmakuTab.role_entry_count + ReactionTab.role_entry_count + 1 + storage.action_count]window_shell.RoleEntry {
        var entries: [2 + DanmakuTab.role_entry_count + ReactionTab.role_entry_count + 1 + storage.action_count]window_shell.RoleEntry = undefined;
        var pos: usize = 0;
        entries[pos] = .{ .hwnd = self.message, .role = .caption_muted };
        pos += 1;
        entries[pos] = .{ .hwnd = self.alert_notice, .role = .alert };
        pos += 1;
        pos += self.danmaku.fillRoleEntries(entries[pos..]);
        pos += self.reaction.fillRoleEntries(entries[pos..]);
        _ = self.shortcuts_tab.fillRoleEntries(entries[pos..]);
        return entries;
    }

    // =========================================================================
    // Unified Projection & Feedback Reconciliation
    // =========================================================================

    fn computeUiInput(self: *const Palette) ui_state.PaletteUiInput {
        const visible = self.window != null and win.IsWindowVisible(self.window) != 0;
        const foreground = visible and win.GetForegroundWindow() == self.window;
        return .{
            .active_tab = self.active_tab,
            .window_visible = visible,
            .window_foreground = foreground,
            .auto_mode = self.currentPrefs().auto_mode,
            .scope_failed = self.danmaku.refresh_state.flags.scope_failed,
            .refresh_failed = self.danmaku.refresh_state.flags.failed,
            .operations_allowed = self.operations_allowed,
            .stop_active = self.stop_active,
            .is_refreshing = self.danmaku.refresh_state.flags.refreshing,
            .is_resetting_search = self.danmaku.refresh_state.flags.resetting_search,
            .items_pending = self.danmaku.refresh_state.items_coalescer.pending,
            .has_storage = self.library.storage != null,
            .is_editing_library = self.library.isEditing(),
            .has_selection = self.danmaku.selectedIndex() != null,
            .has_search_text = self.danmaku.hasSearchText(),
            .search_hint_active = self.danmaku.search_hint_visible,
            .shortcut_edit_focused = self.shortcuts_tab.isKeyEdit(win.GetFocus()),
            .shortcuts_dirty = self.shortcuts_tab.isDirty(),
            .shortcuts_valid = self.shortcuts_tab.isValid(),
            .shortcuts_busy = self.shortcuts_tab.busy,
        };
    }

    fn applyTabHeaderChecks(self: *const Palette, tab: ActiveTab) void {
        if (self.tab_danmaku != null) _ = win.SendMessageW(self.tab_danmaku, win.BM_SETCHECK, if (tab == .danmaku) win.BST_CHECKED else win.BST_UNCHECKED, 0);
        if (self.tab_reaction != null) _ = win.SendMessageW(self.tab_reaction, win.BM_SETCHECK, if (tab == .reaction) win.BST_CHECKED else win.BST_UNCHECKED, 0);
        if (self.tab_shortcuts != null) _ = win.SendMessageW(self.tab_shortcuts, win.BM_SETCHECK, if (tab == .shortcuts) win.BST_CHECKED else win.BST_UNCHECKED, 0);
    }

    fn commitUi(self: *Palette, dirty: window_shell.UiTx.Dirty) void {
        var need_layout = dirty.layout;
        if (dirty.feedback) {
            if (self.applyFeedback()) need_layout = true;
        }
        if (dirty.projection) {
            self.applyProjection();
        }
        if (need_layout and self.window != null) {
            self.resize();
        }
        if (self.pending_focus_sync) {
            self.pending_focus_sync = false;
            self.syncTabFocus();
        }
    }

    fn applyProjection(self: *Palette) void {
        const next = ui_state.derivePaletteProjection(self.computeUiInput());
        const prev = self.last_projection;
        if (prev == null or !std.meta.eql(prev.?, next)) {
            if (prev == null or prev.?.active_tab != next.active_tab) {
                self.applyTabHeaderChecks(next.active_tab);
            }
            self.danmaku.applyProjection(prev, next);
            self.reaction.applyProjection(prev, next);
            self.shortcuts_tab.applyProjection(prev, next);
            self.setKeyCaptureSuspended(next.key_capture_suspended);
            self.last_projection = next;
        }
    }

    fn applyFeedback(self: *Palette) bool {
        var need_layout = false;
        if (self.alert_notice != null) {
            const alert_text = self.feedback.resolveAlert(self.active_tab);
            if (self.alert_banner.set(self.alert_notice, alert_text, true)) {
                need_layout = true;
            }
            if (self.window != null and self.alert_banner.isVisible() and self.shell.viewport.scroll(self.window, win.SB_VERT, win.SB_TOP, self.shell.dpi)) {
                need_layout = true;
            }
        }
        if (self.message != null) {
            _ = self.last_message.set(self.message, self.feedback.resolveStatus());
        }
        return need_layout;
    }

    fn syncTabFocus(self: *Palette) void {
        if (self.window == null) return;
        const focused = win.GetFocus();
        const focus_hidden = focused == null or (win.IsChild(self.window, focused) != 0 and win.IsWindowVisible(focused) == 0);
        if (focus_hidden) {
            const target = switch (self.active_tab) {
                .danmaku => self.danmaku.firstControl(),
                .reaction => self.reaction.firstControl(),
                .shortcuts => self.shortcuts_tab.firstEdit(),
            };
            if (target != null and win.IsWindowVisible(target) != 0) _ = win.SetFocus(target);
        }
        self.tx.markProjection();
    }

    fn reconcileUi(self: *Palette) void {
        self.tx.begin();
        defer self.tx.end(self, commitUi);
        self.tx.markProjection();
    }

    fn syncFeedback(self: *Palette) void {
        self.tx.begin();
        defer self.tx.end(self, commitUi);
        self.tx.markFeedback();
    }

    // =========================================================================
    // Public State Queries & Facade
    // =========================================================================

    fn currentData(self: *const Palette) storage.Data {
        return self.danmaku.currentData();
    }

    fn currentPrefs(self: *const Palette) storage.Preferences {
        return self.currentData().preferences;
    }

    pub fn activeTab(self: *const Palette) ActiveTab {
        return self.active_tab;
    }

    pub fn isEditingLibrary(self: *const Palette) bool {
        return self.library.isEditing();
    }

    pub fn isConfirmingLibrary(self: *const Palette) bool {
        return self.library.isConfirming();
    }

    pub fn activeEditorWindow(self: *const Palette) win.HWND {
        return self.library.activeDialogWindow();
    }

    pub fn hasUnsavedShortcuts(self: *const Palette) bool {
        return self.shortcuts_tab.isDirty();
    }

    pub fn isKeyCaptureActive(self: *const Palette) bool {
        return self.key_capture_suspended;
    }

    pub fn isRefreshing(self: *const Palette) bool {
        return self.danmaku.refresh_state.flags.refreshing;
    }

    pub fn needsSavedRefresh(self: *const Palette) bool {
        return self.danmaku.refresh_state.flags.saved_pending or self.danmaku.rendered_items_sig == null;
    }

    pub fn isBusy(self: *const Palette) bool {
        return self.danmaku.refresh_state.flags.isBusy();
    }

    pub fn canInsert(self: *const Palette) bool {
        return self.danmaku.refresh_state.flags.canInsert();
    }

    pub fn operationsAllowed(self: *const Palette) bool {
        return self.operations_allowed;
    }

    pub fn stopActive(self: *const Palette) bool {
        return self.stop_active;
    }

    pub fn resolveProfileChoice(self: *const Palette, data: storage.Data, index: usize) ?[]const u8 {
        return self.danmaku.profile_choices.resolve(data, index);
    }

    pub fn rowAt(self: *const Palette, index: usize) ?Row {
        return if (index < self.danmaku.rows.len) self.danmaku.rows[index] else null;
    }

    pub fn hasRefreshFailure(self: *const Palette) bool {
        return self.danmaku.refresh_state.flags.failed;
    }

    pub fn visibleProfileId(self: *const Palette) []const u8 {
        return self.danmaku.activeProfileId();
    }

    pub fn selectedRow(self: *const Palette) ?Row {
        return self.danmaku.selectedRow();
    }

    pub fn setSelectedIndex(self: *Palette, index: ?usize) void {
        self.danmaku.setSelectedIndex(index);
    }

    pub fn scrollToTopIndex(self: *Palette, top: usize) void {
        self.danmaku.scrollToTopIndex(top, self.shell.font.line_height);
    }

    fn commandsSuspended(self: *const Palette) bool {
        return self.danmaku.refresh_state.flags.saved_pending or (self.was_presented and win.IsWindowVisible(self.window) == 0);
    }

    fn commandsAvailable(self: *const Palette) bool {
        return self.danmaku.refresh_state.flags.commandsAvailable(
            self.operations_allowed,
            self.danmaku.refresh_state.items_coalescer.pending,
        );
    }

    fn setKeyCaptureSuspended(self: *Palette, next: bool) void {
        if (self.key_capture_suspended == next) return;
        self.key_capture_suspended = next;
        if (self.last_projection) |*proj| proj.key_capture_suspended = next;
        if (self.shell.host_port) |port| port.send(.{ .palette_key_capture = next });
    }

    // =========================================================================
    // Tabs, Presentation & Message Filtering
    // =========================================================================

    pub fn requestTab(self: *Palette, tab: ActiveTab) void {
        if (self.active_tab == tab) return;
        if (self.active_tab == .shortcuts and self.shortcuts_tab.isDirty()) {
            self.setKeyCaptureSuspended(false);
            if (!self.shortcuts_tab.confirmDiscardIfDirty(
                self.window,
                self.shell.host_port,
                windows.wide("未保存のキー変更を破棄してタブを切り替えますか？"),
            )) {
                self.applyTabHeaderChecks(self.active_tab);
                return;
            }
            self.feedback.setValidationAlert("");
        }
        self.setActiveTab(tab);
    }

    pub fn setActiveTab(self: *Palette, tab: ActiveTab) void {
        if (self.window == null) {
            self.active_tab = tab;
            return;
        }
        self.tx.begin();
        defer self.tx.end(self, commitUi);
        const changed = self.active_tab != tab;
        self.active_tab = tab;
        self.danmaku.clearHoverState();
        if (changed) {
            if (tab == .shortcuts) {
                self.shortcuts_tab.syncFromPreferences(self.currentPrefs().shortcut_keys, false);
                self.feedback.setValidationAlert(self.shortcuts_tab.last_feedback.alert);
                if (self.shortcuts_tab.last_feedback.status.len != 0) {
                    self.feedback.setStatus(self.shortcuts_tab.last_feedback.status);
                }
            }
            self.tx.markLayout();
            self.pending_focus_sync = true;
        }
        self.tx.markFeedback();
        self.tx.markProjection();
    }

    pub fn show(self: *Palette) void {
        if (self.window == null) return;
        if (self.library.raiseEditor(self.window)) return;
        _ = self.library.retryParentRestore();
        self.prepareVisible();
        self.was_presented = true;
        const focus_target = switch (self.active_tab) {
            .danmaku => self.danmaku.firstControl(),
            .reaction => self.reaction.firstControl(),
            .shortcuts => self.shortcuts_tab.firstEdit(),
        };
        self.shell.presentWindow(self.window, focus_target, self, window_shell.thunk0(Palette, Palette.resize));
        if (self.active_tab == .danmaku and self.danmaku.search != null and win.GetFocus() == self.danmaku.search) {
            _ = win.SendMessageW(self.danmaku.search, win.EM_SETSEL, 0, -1);
        }
        self.reconcileUi();
    }

    fn prepareVisible(self: *Palette) void {
        if (self.danmaku.refresh_state.flags.saved_pending) {
            if (self.danmaku.source_snapshot) |snap| {
                var id_copy: [domain.text.max_id_bytes]u8 = undefined;
                const active_id = self.danmaku.activeProfileId();
                @memcpy(id_copy[0..active_id.len], active_id);
                self.refreshSnapshot(snap, id_copy[0..active_id.len]);
            }
        }
        if (self.projection_sync_pending) {
            self.projection_sync_pending = false;
            self.reconcileUi();
        }
    }

    pub fn filterMessageForRoot(self: *Palette, root: win.HWND, message: *win.MSG) bool {
        if (self.library.filterMessageForRoot(root, message)) return true;
        if (self.window == null or self.window != root or win.IsWindowVisible(self.window) == 0 or win.IsWindowEnabled(self.window) == 0) return false;
        if (self.active_tab == .shortcuts) {
            if (self.shortcuts_tab.capture(message.*)) return true;
        }
        if (self.active_tab == .danmaku and message.message == win.WM_KEYDOWN) {
            if (message.wParam == win.VK_ESCAPE and !self.danmaku.isSearchComposing() and
                self.danmaku.search != null and win.GetFocus() == self.danmaku.search and
                self.danmaku.hasSearchText())
            {
                self.clearSearchInteractive();
                return true;
            }
            if (message.wParam == win.VK_F2 and !self.danmaku.isSearchComposing()) {
                self.editSelected();
                return true;
            }
            if (message.wParam == win.VK_DELETE and self.danmaku.list != null and win.GetFocus() == self.danmaku.list) {
                self.deleteSelected();
                return true;
            }
        }
        return self.shell.filterMessageForRoot(self.window, root, message, true, self, true, window_shell.thunk0(Palette, Palette.resize));
    }

    // =========================================================================
    // Public Feedback & Data Entrypoints
    // =========================================================================

    pub fn status(self: *Palette, value: []const u8) void {
        self.feedback.setStatus(value);
        self.syncFeedback();
    }

    pub fn alert(self: *Palette, value: []const u8) void {
        self.feedback.setOperationError(value);
        self.syncFeedback();
    }

    pub fn setRefreshWarning(self: *Palette, value: []const u8) void {
        self.feedback.setRefreshWarning(value);
        self.syncFeedback();
    }

    pub fn inputFailure(self: *Palette, message: []const u8) void {
        self.tx.begin();
        defer self.tx.end(self, commitUi);
        if (message.len != 0 and self.active_tab != .danmaku) {
            self.setActiveTab(.danmaku);
        }
        self.alert(message);
    }

    pub fn settingsStatus(self: *Palette, value: []const u8) void {
        if (value.len != 0) {
            self.feedback.recordSuccess(value);
            self.syncFeedback();
        }
    }

    pub fn registrationStatus(self: *Palette, value: []const u8) void {
        self.reaction.setRegistrationStatus(value);
    }

    fn applyShortcutFeedback(self: *Palette, fb: shortcuts_tab_mod.StatusFeedback) void {
        self.tx.begin();
        defer self.tx.end(self, commitUi);
        self.feedback.setValidationAlert(fb.alert);
        if (fb.status.len != 0) self.feedback.setStatus(fb.status);
        self.tx.markFeedback();
        self.tx.markProjection();
    }

    pub fn clearSnapshot(self: *Palette) void {
        self.danmaku.clearSnapshot();
    }

    pub fn deferHiddenRefreshSnapshot(self: *Palette, snapshot: *storage.Snapshot, effective_profile_id: []const u8) void {
        self.danmaku.deferHiddenRefreshSnapshot(snapshot, effective_profile_id);
    }

    pub fn refreshSnapshot(self: *Palette, snapshot: *storage.Snapshot, effective_profile_id: []const u8) void {
        self.tx.begin();
        defer self.tx.end(self, commitUi);
        if (self.window != null) {
            self.shortcuts_tab.syncFromPreferences(snapshot.data.preferences.shortcut_keys, false);
        }
        _ = self.danmaku.refreshSnapshot(snapshot, effective_profile_id);
    }

    fn refreshItems(self: *Palette) void {
        self.tx.begin();
        defer self.tx.end(self, commitUi);
        self.danmaku.refreshItems();
    }

    pub fn markSearchDirty(self: *Palette) void {
        self.danmaku.markSearchDirty();
    }

    pub fn resetSearch(self: *Palette) void {
        self.tx.begin();
        defer self.tx.end(self, commitUi);
        self.danmaku.resetSearch();
    }

    fn clearSearchInteractive(self: *Palette) void {
        self.tx.begin();
        defer self.tx.end(self, commitUi);
        self.danmaku.clearSearchInteractive();
    }

    pub fn changeSort(self: *Palette) void {
        self.tx.begin();
        defer self.tx.end(self, commitUi);
        self.danmaku.changeSort();
    }

    fn changeScopeFilter(self: *Palette) void {
        self.tx.begin();
        defer self.tx.end(self, commitUi);
        self.danmaku.changeScopeFilter();
    }

    pub fn selectionChanged(self: *Palette) void {
        self.tx.begin();
        defer self.tx.end(self, commitUi);
        self.danmaku.selectionChanged();
    }

    pub fn resetReaction(self: *Palette, defaults: storage.Preferences) void {
        self.reaction.reset(defaults);
    }

    pub fn resetShortcutsFromPreferences(self: *Palette, defaults: storage.Preferences) void {
        self.shortcuts_tab.syncFromPreferences(defaults.shortcut_keys, true);
    }

    pub fn loadReactionDefaults(self: *Palette, defaults: storage.Preferences) void {
        self.reaction.reset(defaults);
        self.settingsStatus("標準設定を読み込みました。変更は今回の実行だけに適用します。");
    }

    pub fn operationButtons(self: *Palette, allowed: bool, active: bool) void {
        self.operations_allowed = allowed;
        self.stop_active = active;
        if (self.window != null and win.IsWindowVisible(self.window) == 0) {
            self.projection_sync_pending = true;
            return;
        }
        self.projection_sync_pending = false;
        self.reconcileUi();
    }

    // =========================================================================
    // Child Host Bridges (Strict Star Topology)
    // =========================================================================

    fn danmakuHost(self: *Palette) danmaku_tab_mod.DanmakuHost {
        const isSuspendedFn = struct {
            fn call(raw: *anyopaque) bool {
                const pal: *Palette = @ptrCast(@alignCast(raw));
                return pal.commandsSuspended();
            }
        }.call;
        const dispatchFn = struct {
            fn call(raw: *anyopaque, event: danmaku_tab_mod.DanmakuEvent) void {
                const pal: *Palette = @ptrCast(@alignCast(raw));
                switch (event) {
                    .clear_operation_error => {
                        pal.feedback.setOperationError("");
                        pal.syncFeedback();
                    },
                    .refresh_succeeded => {
                        pal.feedback.setRefreshWarning("");
                        pal.syncFeedback();
                    },
                    .insert_requested => pal.insert(),
                    .context_menu_requested => pal.openCardContextMenu(),
                    .reconcile_ui => pal.reconcileUi(),
                    .request_layout => pal.tx.markLayout(),
                }
            }
        }.call;
        return .{
            .port = .{ .ctx = self, .dispatch = dispatchFn },
            .is_suspended = isSuspendedFn,
        };
    }

    fn libraryHost(self: *Palette) library_mod.LibraryHost {
        const dispatch = struct {
            fn call(raw: *anyopaque, event: library_mod.LibraryEvent) void {
                const pal: *Palette = @ptrCast(@alignCast(raw));
                switch (event) {
                    .status => |msg| pal.status(msg),
                    .operation_error => |msg| pal.alert(msg),
                    .parent_restore_fault => |msg| {
                        pal.feedback.setParentRestoreFault(msg);
                        pal.syncFeedback();
                    },
                    .refresh_warning => |msg| {
                        pal.feedback.setRefreshWarning(msg);
                        pal.syncFeedback();
                    },
                    .channel_lookup => |msg| {
                        pal.feedback.setChannelLookup(msg);
                        pal.syncFeedback();
                    },
                    .save_success => |msg| {
                        pal.feedback.recordSuccess(msg);
                        pal.syncFeedback();
                    },
                    .select_item => |id| pal.danmaku.selectItemById(id),
                    .select_profile => |prof_id| {
                        if (!pal.currentPrefs().auto_mode) {
                            const profiles = pal.currentData().profiles;
                            for (profiles, 1..) |p, idx| {
                                if (std.mem.eql(u8, p.id, prof_id)) {
                                    if (pal.shell.host_port) |port| port.send(.{ .palette_profile = idx });
                                    break;
                                }
                            }
                        }
                    },
                    .focus_list => {
                        if (pal.active_tab == .danmaku and pal.danmaku.list != null and win.IsWindowVisible(pal.danmaku.list) != 0) {
                            _ = win.SetFocus(pal.danmaku.list);
                        }
                    },
                    .open_shortcuts => pal.requestTab(.shortcuts),
                    .insert_selected => pal.insert(),
                    .update_actions => pal.reconcileUi(),
                }
            }
        }.call;
        return .{
            .port = .{ .ctx = self, .dispatch = dispatch },
            .parent_ptr = &self.window,
            .host_port_ptr = &self.shell.host_port,
        };
    }

    // =========================================================================
    // Library & Reaction Commands
    // =========================================================================

    fn addItem(self: *Palette) void {
        if (self.commandsSuspended()) return;
        self.library.addItem(self.danmaku.addTargetScope());
    }

    fn editSelected(self: *Palette) void {
        if (self.commandsSuspended()) return;
        const row = self.danmaku.selectedRow() orelse return;
        self.library.editItem(row.profile_id, row.item);
    }

    fn deleteSelected(self: *Palette) void {
        if (self.commandsSuspended()) return;
        const row = self.danmaku.selectedRow() orelse return;
        self.library.deleteItem(row.profile_id, row.item);
    }

    fn assignSelected(self: *Palette) void {
        if (self.commandsSuspended()) return;
        const row = self.danmaku.selectedRow() orelse return;
        self.library.runAssignmentMenu(self.danmaku.assign_item_button, row.profile_id, row.item);
    }

    fn openItemMenu(self: *Palette) void {
        if (self.commandsSuspended()) return;
        const row = self.danmaku.selectedRow() orelse return;
        self.library.runItemMenu(
            self.danmaku.item_menu_button,
            row.profile_id,
            row.item,
            self.danmaku.canReorderRow(row, true),
            self.danmaku.canReorderRow(row, false),
            self.danmaku.canMoveRowScope(row),
        );
    }

    fn openProfileMenu(self: *Palette) void {
        if (self.commandsSuspended()) return;
        self.library.runProfileMenu(self.danmaku.profile_menu_button, self.danmaku.activeProfileId());
    }

    fn openCardContextMenu(self: *Palette) void {
        if (self.commandsSuspended()) return;
        const row = self.danmaku.selectedRow() orelse return;
        self.library.runCardContextMenu(
            row.profile_id,
            row.item,
            self.commandsAvailable() and !self.danmaku.refresh_state.flags.failed,
            self.danmaku.canReorderRow(row, true),
            self.danmaku.canReorderRow(row, false),
            self.danmaku.canMoveRowScope(row),
        );
    }

    pub fn editorGeneration(self: *const Palette) u64 {
        return self.library.editorGeneration();
    }

    pub fn retryParentRestore(self: *Palette) bool {
        return self.library.retryParentRestore();
    }

    pub fn finishAsyncLinkSave(
        self: *Palette,
        request_window: win.HWND,
        request_generation: u64,
        target: []const u8,
        display_name: []const u8,
        result: anyerror!*const ChannelRequest,
    ) void {
        self.library.finishAsyncLinkSave(request_window, request_generation, target, display_name, result);
    }

    pub fn setChannelLookupNotice(self: *Palette) void {
        self.library.setChannelLookupNotice();
    }

    pub fn clearChannelLookupNotice(self: *Palette) void {
        self.library.clearChannelLookupNotice();
    }

    pub fn openResolvedLink(self: *Palette, origin: []const u8, req: *const ChannelRequest) void {
        self.library.openResolvedLink(origin, req);
    }

    pub fn failChannelLookup(self: *Palette, err: anyerror) void {
        self.library.failChannelLookup(err);
    }

    pub fn showLibraryError(self: *Palette, err: anyerror) void {
        self.library.showError(err);
    }

    fn reactionCommand(self: *const Palette, save_defaults: bool) void {
        if (!self.commandsAvailable()) return;
        const choice = self.reaction.buildChoice() orelse return;
        if (self.shell.host_port) |port| {
            port.send(.{ .palette_reaction = .{
                .choice = choice,
                .save_defaults = save_defaults,
            } });
        }
    }

    pub fn insert(self: *Palette) void {
        self.danmaku.flushPendingSearch();
        if (!self.commandsAvailable() or self.danmaku.refresh_state.flags.failed) return;
        const index = self.danmaku.selectedIndex() orelse return;
        if (self.commandsAvailable() and !self.danmaku.refresh_state.flags.failed) {
            if (self.shell.host_port) |port| port.send(.{ .palette_insert = index });
        }
    }

    pub fn requestClose(self: *Palette) void {
        if (self.window == null) return;
        if (self.library.isEditing()) return;
        if (self.shortcuts_tab.isDirty()) {
            if (self.active_tab != .shortcuts) self.setActiveTab(.shortcuts);
            self.setKeyCaptureSuspended(false);
            if (!self.shortcuts_tab.confirmDiscardIfDirty(
                self.window,
                self.shell.host_port,
                windows.wide("未保存のキー変更を破棄して閉じますか？"),
            )) {
                return;
            }
        }
        self.danmaku.cancelSearchDebounce();
        self.danmaku.clearHoverState();
        self.setKeyCaptureSuspended(false);
        self.feedback.clearTransientOnClose();
        self.syncFeedback();
        window_shell.hideWindow(self.window);
    }

    // =========================================================================
    // Layout Shell
    // =========================================================================

    pub fn resize(self: *Palette) void {
        if (self.danmaku.search_hint == null) return;
        self.danmaku.syncCardMetrics(self.shell.dpi, self.shell.font.line_height);
        const flags: u8 = (@as(u8, @intFromBool(self.alert_banner.isVisible()))) |
            (@as(u8, @intFromEnum(self.active_tab)) << 1) |
            (@as(u8, @intFromBool(self.danmaku.search_hint_visible)) << 3);
        self.shell.arrangeLayout(self.window, Tokens.viewport_capacity, minimum_width, compact_width, flags, self, layoutPass);
        self.danmaku.syncListColumnWidth();
    }

    pub fn layoutPass(self: *Palette, width: i32, height: i32, apply: bool) i32 {
        const Space = layout_ui.Space;
        const m = layout_ui.Metrics.fromFont(self.shell.dpi, self.shell.font.line_height);
        const alert_h = @max(40, m.caption * 2 + Space.xs);
        const status_h = @max(24, m.caption + Space.xs);
        const area = (layout_ui.Rect{ .x = 0, .y = 0, .width = width, .height = height }).inset(Space.md);
        const compact = width < compact_width;
        const p = layout_ui.Placer(WindowShell).init(if (apply) &self.shell else null);
        var stack = p.stack(area, Space.xs);

        // Shared top tab bar + unified menu
        {
            var tab_row = layout_ui.HStack.init(stack.row(m.button), Space.xs);
            p.place(self.tab_danmaku, tab_row.fixed(if (compact) Tokens.tab_danmaku_compact else Tokens.tab_danmaku_regular));
            p.place(self.tab_reaction, tab_row.fixed(if (compact) Tokens.tab_reaction_compact else Tokens.tab_reaction_regular));
            p.place(self.tab_shortcuts, tab_row.fixed(if (compact) Tokens.tab_shortcuts_compact else Tokens.tab_shortcuts_regular));
            p.place(self.support_button, tab_row.fixedRight(if (compact) Tokens.support_menu_compact else Tokens.support_menu_regular));
        }

        // Shared top alert banner (errors/warnings from any tab)
        if (stack.optionalRow(self.alert_banner.isVisible(), alert_h)) |rect| {
            p.place(self.alert_notice, rect);
        }

        // Shared bottom status bar (normal guidance / completion messages from any tab)
        p.place(self.message, stack.bottomRow(status_h));

        switch (self.active_tab) {
            .danmaku => self.danmaku.layout(&stack, compact, self.shell.dpi, self.shell.font.line_height, m, p),
            .reaction => self.reaction.layout(&stack, compact, m, p),
            .shortcuts => {
                stack.spacer(Space.xs);
                self.shortcuts_tab.layout(&stack, width, compact, m, p);
            },
        }
        return stack.requiredHeight(Space.md);
    }

    const window_hooks = window_shell.makeWindowHooks(Palette, .{
        .roleEntries = roleEntries,
        .resize = resize,
    });
};

const handle = window_shell.makeWndProc(Palette, &Palette.window_hooks, .{ .track_minimum = true, .unbound_ctl_color = true }, onMessage);

fn onMessage(palette: *Palette, hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) win.LRESULT {
    switch (message) {
        win.DM_GETDEFID => {
            const def = ui_state.derivePaletteProjection(palette.computeUiInput()).default_button;
            return switch (def) {
                .insert => windows.defaultButtonResult(@intFromEnum(Id.insert)),
                .save_keys => windows.defaultButtonResult(@intFromEnum(Id.save_keys)),
                .none => 0,
            };
        },
        win.WM_ACTIVATE => palette.reconcileUi(),
        win.WM_MEASUREITEM => {
            const mis: *win.MEASUREITEMSTRUCT = @ptrFromInt(@as(usize, @bitCast(lparam)));
            if (mis.CtlType == win.ODT_LISTVIEW and mis.CtlID == @intFromEnum(Id.list)) {
                mis.itemHeight = @intCast(@max(1, palette.danmaku.cardHeightPx(palette.shell.font.line_height)));
                return 1;
            }
        },
        win.WM_DRAWITEM => {
            const dis: *const win.DRAWITEMSTRUCT = @ptrFromInt(@as(usize, @bitCast(lparam)));
            if (dis.CtlType == win.ODT_LISTVIEW and dis.CtlID == @intFromEnum(Id.list)) {
                palette.danmaku.drawCard(palette.shell.font, dis);
                return 1;
            }
        },
        win.WM_CLOSE => palette.requestClose(),
        win.WM_TIMER => if (wparam == danmaku_tab_mod.DanmakuTab.search_debounce_timer_id) {
            palette.tx.begin();
            defer palette.tx.end(palette, Palette.commitUi);
            palette.danmaku.flushPendingSearch();
        },
        win.WM_SHOWWINDOW => {
            if (wparam != 0) {
                palette.tx.begin();
                defer palette.tx.end(palette, Palette.commitUi);
                palette.was_presented = true;
                palette.prepareVisible();
            } else {
                palette.danmaku.clearHoverState();
                palette.setKeyCaptureSuspended(false);
            }
        },
        win.WM_NOTIFY => {
            palette.tx.begin();
            defer palette.tx.end(palette, Palette.commitUi);
            return palette.danmaku.notify(@ptrFromInt(@as(usize, @bitCast(lparam))));
        },
        win.WM_COMMAND => {
            const raw_id = windows.low(wparam);
            const code = windows.high(wparam);

            // Shortcut tab key edit notifications (outside PaletteId enum range)
            if (raw_id >= shortcuts_tab_mod.edit_base_id and raw_id < shortcuts_tab_mod.edit_base_id + storage.action_count) {
                switch (code) {
                    win.EN_SETFOCUS, win.EN_KILLFOCUS => palette.reconcileUi(),
                    win.EN_CHANGE => if (!palette.commandsSuspended() and !palette.shortcuts_tab.busy) {
                        const fb = palette.shortcuts_tab.updateSingleKey(@intCast(raw_id - shortcuts_tab_mod.edit_base_id));
                        palette.applyShortcutFeedback(fb);
                    },
                    else => {},
                }
                return 0;
            }

            const control_id = std.meta.intToEnum(Id, raw_id) catch return 0;
            if (control_id == .search and code == win.EN_CHANGE) {
                palette.danmaku.markSearchDirty();
            }
            if (palette.commandsSuspended()) return 0;
            switch (control_id) {
                .tab_danmaku => if (code == win.BN_CLICKED) palette.requestTab(.danmaku),
                .tab_reaction => if (code == win.BN_CLICKED) palette.requestTab(.reaction),
                .tab_shortcuts => if (code == win.BN_CLICKED) palette.requestTab(.shortcuts),
                .search => if (code == win.EN_CHANGE and !palette.danmaku.refresh_state.flags.resetting_search) palette.danmaku.queueSearch(),
                .clear_search => if (code == win.BN_CLICKED) palette.clearSearchInteractive(),
                .scope_filter => if (code == win.CBN_SELCHANGE) palette.changeScopeFilter(),
                .sort => if (code == win.CBN_SELCHANGE) palette.changeSort(),
                .profile_menu => if (code == win.BN_CLICKED) palette.openProfileMenu(),
                .add_item => if (code == win.BN_CLICKED) palette.addItem(),
                .edit_item => if (code == win.BN_CLICKED) palette.editSelected(),
                .assign_item => if (code == win.BN_CLICKED) palette.assignSelected(),
                .item_menu => if (code == win.BN_CLICKED) palette.openItemMenu(),
                .insert => if (code == win.BN_CLICKED) palette.insert(),
                .stop => if (code == win.BN_CLICKED) {
                    if (palette.shell.host_port) |port| port.send(.palette_stop);
                },
                .support => if (code == win.BN_CLICKED) {
                    if (palette.shell.host_port) |port| port.send(.{ .palette_support = palette.support_button });
                },
                .reaction_menu => if (code == win.BN_CLICKED) {
                    if (palette.active_tab != .reaction) palette.requestTab(.reaction);
                    if (palette.active_tab == .reaction) {
                        if (palette.shell.host_port) |port| port.send(.{ .palette_reaction_menu = palette.reaction.menu_button });
                    }
                },
                .auto_mode => if (code == win.CBN_SELCHANGE) {
                    const mode_idx = windows.getComboChoice(palette.danmaku.mode) orelse 0;
                    if (palette.shell.host_port) |port| port.send(.{ .palette_mode = mode_idx == 0 });
                },
                .profile => if (code == win.CBN_SELCHANGE and !palette.danmaku.refresh_state.flags.refreshing) {
                    if (windows.getComboChoice(palette.danmaku.profile)) |profile_idx| {
                        if (palette.shell.host_port) |port| port.send(.{ .palette_profile = profile_idx });
                    }
                },
                .reaction_kind, .reaction_count => if (code == win.CBN_SELCHANGE) palette.alert(""),
                .reaction_interval => if (code == win.CBN_SELCHANGE) {
                    palette.alert("");
                    palette.reaction.updateIntervalHint();
                },
                .start => if (code == win.BN_CLICKED) {
                    palette.alert("");
                    palette.reactionCommand(false);
                },
                .save_defaults => if (code == win.BN_CLICKED) palette.reactionCommand(true),
                .load_defaults => if (code == win.BN_CLICKED) palette.loadReactionDefaults(palette.currentPrefs()),
                .save_keys => if (code == win.BN_CLICKED and palette.commandsAvailable()) {
                    if (palette.shortcuts_tab.saveKeys(palette.shell.host_port)) |fb| {
                        palette.applyShortcutFeedback(fb);
                    }
                },
                .reset_keys => if (code == win.BN_CLICKED) {
                    const fb = palette.shortcuts_tab.resetToDefaults();
                    palette.applyShortcutFeedback(fb);
                },
                .discard_keys => if (code == win.BN_CLICKED) {
                    const fb = palette.shortcuts_tab.discardDraft();
                    palette.applyShortcutFeedback(fb);
                },
                .list => {},
            }
        },
        else => return win.DefWindowProcW(hwnd, message, wparam, lparam),
    }
    return 0;
}
