const std = @import("std");
const domain = @import("domain");
const storage = @import("storage");
const windows = @import("desktop_win");
const reaction_progress = @import("reaction_progress.zig");
const viewport = @import("viewport.zig");
const layout_ui = @import("desktop_core").layout;
const model = @import("palette_model.zig");
const host_bridge = @import("host_bridge.zig");
const window_shell = @import("window_shell.zig");
const WindowShell = window_shell.WindowShell;
const NoticeBanner = window_shell.NoticeBanner;
const ui_contract = @import("ui_contract");
const win = windows.api;
const allocator = windows.heap;

pub const class = ui_contract.palette_class;

pub const Id = ui_contract.PaletteId;
pub const SortOrder = model.SortOrder;
const ShortcutLabels = model.ShortcutLabels;
const SortContext = model.SortContext;
const ItemsSignature = model.ItemsSignature;
const PaletteRows = model.PaletteRows;

const mode_labels_w = [_][:0]const u16{
    windows.wide("配信者を自動判別"),
    windows.wide("配信者を手動選択"),
};
const reaction_kind_labels_w = blk: {
    var out: [reaction_progress.kind_labels.len][:0]const u16 = undefined;
    for (reaction_progress.kind_labels, 0..) |label, i| out[i] = windows.wide(label);
    break :blk out;
};
const reaction_count_labels_w = blk: {
    var out: [reaction_counts.len][:0]const u16 = undefined;
    for (reaction_counts, 0..) |value, i| out[i] = windows.wide(std.fmt.comptimePrint("{d} 回", .{value}));
    break :blk out;
};
const reaction_interval_labels_w = blk: {
    var out: [reaction_intervals.len][:0]const u16 = undefined;
    for (reaction_intervals, 0..) |value, i|
        out[i] = windows.wide(if (value == 0) "待機なし" else std.fmt.comptimePrint("{d} ms", .{value}));
    break :blk out;
};
pub const minimum_width: i32 = 344;
pub const compact_width: i32 = 535;

pub const ReactionOptions = host_bridge.ReactionChoice;
const reaction_counts = storage.Preferences.reaction_counts;
const reaction_intervals = storage.Preferences.reaction_intervals;

pub const Palette = struct {
    pub const Row = model.Row;
    const ListPosition = model.ListPosition;
    const RefreshState = struct {
        saved_pending: bool = false,
        refreshing: bool = false,
        resetting_search: bool = false,
        failed: bool = false,
        scope_failed: bool = false,
        buttons_sync_pending: bool = false,
        items_coalescer: window_shell.RefreshCoalescer = .{},
    };
    const search_debounce_timer_id: win.UINT_PTR = 1;
    const search_debounce_ms: win.UINT = 40;

    window: win.HWND = null,
    shell: WindowShell = .{},
    search: win.HWND = null,
    search_label: win.HWND = null,
    input_notice: win.HWND = null,
    input_banner: NoticeBanner = .{},
    sort_label: win.HWND = null,
    sort_selector: win.HWND = null,
    list: win.HWND = null,
    preview: win.HWND = null,
    preview_label: win.HWND = null,
    insert_button: win.HWND = null,
    stop_button: win.HWND = null,
    manage_button: win.HWND = null,
    support_button: win.HWND = null,
    link_button: win.HWND = null,
    mode: win.HWND = null,
    profile: win.HWND = null,
    input_context: win.HWND = null,
    profile_choices: model.ProfileChoices = .{},
    reaction_heading: win.HWND = null,
    reaction_menu_button: win.HWND = null,
    reaction_registration: win.HWND = null,
    reaction_kind: win.HWND = null,
    reaction_count: win.HWND = null,
    reaction_interval: win.HWND = null,
    interval_hint: win.HWND = null,
    start_button: win.HWND = null,
    save_defaults: win.HWND = null,
    load_defaults: win.HWND = null,
    message: win.HWND = null,
    reaction_notice: win.HWND = null,
    reaction_banner: NoticeBanner = .{},
    settings_notice: win.HWND = null,
    settings_banner: NoticeBanner = .{},
    search_hint: win.HWND = null,
    search_guidance: []const u8 = "",
    source_snapshot: ?*storage.Snapshot = null,
    rows_storage: ?*PaletteRows = null,
    rows: []const Row = &.{},
    published_profile_name: []const u8 = "",
    last_preview: windows.CachedText = .{},
    last_input_context: windows.CachedText = .{},
    last_registration: windows.CachedText = .{},
    last_message: windows.CachedText = .{},
    last_search_hint: windows.CachedText = .{},
    last_list_width: i32 = 0,
    items_revision: u64 = 0,
    rendered_items_sig: ?ItemsSignature = null,
    selected_id: std.ArrayListUnmanaged(u8) = .empty,
    selection_intent: enum { automatic, explicit, reselect } = .automatic,
    was_presented: bool = false,
    sort_order: SortOrder = .saved,
    operations_allowed: bool = true,
    stop_active: bool = false,
    refresh_state: RefreshState = .{},
    /// Value-owned active profile ID (never borrows from `source_snapshot` so snapshot replacement
    /// while hidden cannot leave a dangling slice).
    active_profile_buf: [domain.text.max_id_bytes]u8 = undefined,
    active_profile_len: usize = 0,
    last_interval_is_zero: ?bool = null,
    search_debounce_pending: bool = false,

    fn setActiveProfileId(self: *Palette, id: []const u8) void {
        if (id.len == 0 or id.len > self.active_profile_buf.len) {
            self.active_profile_len = 0;
            return;
        }
        @memmove(self.active_profile_buf[0..id.len], id);
        self.active_profile_len = id.len;
    }

    fn activeProfileId(self: *const Palette) []const u8 {
        return self.active_profile_buf[0..self.active_profile_len];
    }

    fn ensureRowsStorage(self: *Palette) !*PaletteRows {
        if (self.rows_storage) |store| return store;
        const store = try PaletteRows.create();
        self.rows_storage = store;
        return store;
    }

    pub fn open(self: *Palette) !void {
        if (!windows.ensureListViewControls()) return error.CreatePaletteControl;
        if (!windows.registerClass(class, handle)) return error.RegisterPalette;
        _ = try self.ensureRowsStorage();
        errdefer self.close();
        self.window = self.shell.createTopLevel(class, windows.wide("ChatPalette"), 580, 665, self) catch |err|
            return if (err == error.CreateWindowFailed) error.CreatePalette else err;
        self.mode = try viewport.createControl(self.window, "COMBOBOX", "", win.CBS_DROPDOWNLIST | win.WS_TABSTOP, Id.auto_mode);
        self.profile = try viewport.createControl(self.window, "COMBOBOX", "", win.CBS_DROPDOWNLIST | win.WS_TABSTOP | win.WS_VSCROLL, Id.profile);
        self.support_button = try viewport.createControl(self.window, "BUTTON", "設定・ヘルプ…", win.WS_TABSTOP, Id.support);
        self.input_context = try viewport.createControl(self.window, "STATIC", "", win.SS_NOPREFIX, null);
        self.link_button = try viewport.createControl(self.window, "BUTTON", "チャンネル連携…", win.WS_TABSTOP, Id.link);
        for (mode_labels_w) |label|
            if (!addWideText(self.mode, win.CB_ADDSTRING, label)) return error.CreatePaletteControl;
        self.input_notice = try viewport.createControlHidden(self.window, "STATIC", "", win.SS_NOPREFIX, null);
        self.search_label = try viewport.createControl(self.window, "STATIC", "弾幕を検索（名前・本文）", 0, null);
        self.search = try viewport.createControl(self.window, "EDIT", "", win.ES_AUTOHSCROLL | win.WS_TABSTOP | win.WS_BORDER, Id.search);
        self.sort_label = try viewport.createControl(self.window, "STATIC", "並べ替え", 0, null);
        self.sort_selector = try viewport.createControl(self.window, "COMBOBOX", "", win.CBS_DROPDOWNLIST | win.WS_TABSTOP, Id.sort);
        for (std.meta.tags(SortOrder)) |order|
            if (!addWideText(self.sort_selector, win.CB_ADDSTRING, order.wideLabel())) return error.CreatePaletteSortChoices;
        _ = win.SendMessageW(self.sort_selector, win.CB_SETCURSEL, @intFromEnum(self.sort_order), 0);
        self.list = windows.createVirtualListView(self.window, win.LVS_NOCOLUMNHEADER, Id.list, &.{
            .{ .width_px = self.shell.dpi.pixels(480) },
        }) catch return error.CreatePaletteControl;
        self.preview_label = try viewport.createControl(self.window, "STATIC", "選択中の本文プレビュー", 0, null);
        self.preview = try viewport.createControl(self.window, "EDIT", "", win.ES_READONLY | win.ES_MULTILINE | win.WS_VSCROLL | win.WS_BORDER | win.WS_TABSTOP, null);
        self.insert_button = try viewport.createControl(self.window, "BUTTON", "チャット欄へ入力（Enter）", win.BS_DEFPUSHBUTTON | win.WS_TABSTOP, Id.insert);
        self.manage_button = try viewport.createControl(self.window, "BUTTON", ui_contract.ui_labels.manage_button, win.WS_TABSTOP, Id.manage);
        self.reaction_heading = try viewport.createControl(self.window, "STATIC", "リアクション連打（今回の設定）", 0, null);
        self.reaction_menu_button = try viewport.createControl(self.window, "BUTTON", ui_contract.ui_labels.reaction_menu_button, win.WS_TABSTOP, Id.reaction_menu);
        self.reaction_registration = try viewport.createControl(self.window, "STATIC", "対象ブラウザー：未選択", win.SS_NOPREFIX, null);
        self.reaction_kind = try viewport.createControl(self.window, "COMBOBOX", "", win.CBS_DROPDOWNLIST | win.WS_TABSTOP, Id.reaction_kind);
        self.reaction_count = try viewport.createControl(self.window, "COMBOBOX", "", win.CBS_DROPDOWNLIST | win.WS_TABSTOP, Id.reaction_count);
        self.reaction_interval = try viewport.createControl(self.window, "COMBOBOX", "", win.CBS_DROPDOWNLIST | win.WS_TABSTOP, Id.reaction_interval);
        self.interval_hint = try viewport.createControl(self.window, "STATIC", "", win.SS_NOPREFIX, null);
        self.start_button = try viewport.createControl(self.window, "BUTTON", ui_contract.ui_labels.reaction_start_button, win.WS_TABSTOP, Id.start);
        self.stop_button = try viewport.createControl(self.window, "BUTTON", "停止", win.WS_TABSTOP | win.WS_DISABLED, Id.stop);
        self.save_defaults = try viewport.createControl(self.window, "BUTTON", ui_contract.ui_labels.reaction_save_defaults, win.WS_TABSTOP, Id.save_defaults);
        self.load_defaults = try viewport.createControl(self.window, "BUTTON", ui_contract.ui_labels.reaction_load_defaults, win.WS_TABSTOP, Id.load_defaults);
        for (reaction_kind_labels_w) |kind|
            if (!addWideText(self.reaction_kind, win.CB_ADDSTRING, kind)) return error.CreatePaletteControl;
        for (reaction_count_labels_w) |label|
            if (!addWideText(self.reaction_count, win.CB_ADDSTRING, label)) return error.CreatePaletteControl;
        for (reaction_interval_labels_w) |label|
            if (!addWideText(self.reaction_interval, win.CB_ADDSTRING, label)) return error.CreatePaletteControl;
        self.message = try viewport.createControl(self.window, "STATIC", "YouTubeのチャット欄を選んだ状態で、弾幕を選んで Enter を押します。", win.SS_NOPREFIX, null);
        self.reaction_notice = try viewport.createControlHidden(self.window, "STATIC", "", win.SS_NOPREFIX, null);
        self.reaction_banner = .{};
        self.settings_notice = try viewport.createControlHidden(self.window, "STATIC", "", win.SS_NOPREFIX, null);
        self.settings_banner = .{};
        self.search_hint = try viewport.createControl(self.window, "STATIC", "", 0, null);
        window_shell.applyRoleFonts(self.shell.font, self.window, &self.roleEntries(), true);
        self.resize();
    }

    fn roleEntries(self: *const Palette) [10]window_shell.RoleEntry {
        return .{
            .{ .hwnd = self.reaction_heading, .role = .heading },
            .{ .hwnd = self.input_context, .role = .caption_muted },
            .{ .hwnd = self.reaction_registration, .role = .caption_muted },
            .{ .hwnd = self.search_hint, .role = .caption_muted },
            .{ .hwnd = self.interval_hint, .role = .caption_muted },
            .{ .hwnd = self.message, .role = .caption_muted },
            .{ .hwnd = self.reaction_notice, .role = .caption_muted },
            .{ .hwnd = self.settings_notice, .role = .caption_dynamic_alert, .alert = self.settings_banner.isAlert() },
            .{ .hwnd = self.input_notice, .role = .alert },
            .{ .hwnd = self.preview, .role = .field },
        };
    }

    pub fn close(self: *Palette) void {
        self.cancelSearchDebounce();
        const saved_port = self.shell.host_port;
        self.profile_choices.clear();
        self.shell.closeWindow(&self.window);
        self.selected_id.deinit(allocator);
        if (self.rows_storage) |store| store.destroy();
        self.* = .{
            .shell = .{ .host_port = saved_port },
        };
    }

    fn currentData(self: *const Palette) storage.Data {
        return if (self.source_snapshot) |snap| snap.data else .{};
    }

    fn currentPrefs(self: *const Palette) storage.Preferences {
        return self.currentData().preferences;
    }

    pub fn show(self: *Palette) void {
        if (self.window == null) return;
        self.prepareVisible();
        self.was_presented = true;
        self.shell.presentWindow(self.window, self.search, self, window_shell.thunk0(Palette, Palette.resize));
    }

    /// Applies a deferred hidden refresh and the pending button sync just before the palette becomes visible.
    fn prepareVisible(self: *Palette) void {
        if (self.refresh_state.saved_pending) {
            if (self.source_snapshot) |snap| {
                var id_copy: [domain.text.max_id_bytes]u8 = undefined;
                const active_id = self.activeProfileId();
                @memcpy(id_copy[0..active_id.len], active_id);
                self.refreshSnapshot(snap, id_copy[0..active_id.len]);
            }
        }
        self.syncPendingButtons();
    }

    pub fn filterMessageForRoot(self: *Palette, root: win.HWND, message: *win.MSG) bool {
        return self.shell.filterMessageForRoot(self.window, root, message, true, self, true, window_shell.thunk0(Palette, Palette.resize));
    }

    pub fn status(self: *Palette, value: []const u8) void {
        if (self.message == null) return;
        _ = self.last_message.set(self.message, value);
    }

    pub fn inputFailure(self: *Palette, message: []const u8) void {
        var needs_resize = self.input_banner.set(self.input_notice, message, true);
        if (self.input_banner.isVisible() and self.shell.viewport.scroll(self.window, win.SB_VERT, win.SB_TOP, self.shell.dpi)) {
            needs_resize = true;
        }
        if (needs_resize) self.resize();
    }

    pub fn reactionStatus(self: *Palette, value: []const u8) bool {
        if (self.reaction_notice == null) return true;
        const toggled = self.reaction_banner.setChecked(self.reaction_notice, value, false) orelse return false;
        if (self.window != null and toggled) self.resize();
        return true;
    }

    pub fn settingsStatus(self: *Palette, value: []const u8) void {
        if (self.settings_banner.set(self.settings_notice, value, false) and self.window != null) self.resize();
    }

    pub fn settingsError(self: *Palette, value: []const u8) void {
        if (self.settings_banner.set(self.settings_notice, value, true) and self.window != null) self.resize();
    }

    pub fn registrationStatus(self: *Palette, value: []const u8) void {
        if (self.reaction_registration == null) return;
        _ = self.last_registration.set(self.reaction_registration, value);
    }

    pub fn clearSnapshot(self: *Palette) void {
        self.source_snapshot = null;
        self.setActiveProfileId("");
        self.refresh_state.saved_pending = false;
        if (self.rows_storage) |store| store.clearPublished();
        self.rows = &.{};
        self.published_profile_name = "";
        self.items_revision +%= 1;
        self.rendered_items_sig = null;
        self.refresh_state.failed = false;
    }

    pub fn deferHiddenRefreshSnapshot(self: *Palette, snapshot: *storage.Snapshot, effective_profile_id: []const u8) void {
        self.cancelSearchDebounce();
        self.source_snapshot = snapshot;
        self.setActiveProfileId(if (effective_profile_id.len != 0)
            if (snapshot.data.findProfile(effective_profile_id)) |p| p.id else ""
        else
            "");
        self.refresh_state.saved_pending = true;
        // Capture the visible scroll anchor by value before releasing the old library lease so
        // hidden palettes neither retain superseded blocks nor lose scroll restoration on show().
        if (self.rows_storage) |store| {
            if (store.deferred_list_position == null and self.list != null and store.publishedRowCount() > 0) {
                store.deferred_list_position = self.captureListPosition();
            }
            store.clearPublished();
        }
        self.rows = &.{};
        self.published_profile_name = "";
        self.items_revision +%= 1;
        self.rendered_items_sig = null;
        if (self.refresh_state.items_coalescer.active) self.refresh_state.items_coalescer.pending = true;
        self.refresh_state.failed = false;
    }

    fn commandsSuspended(self: *const Palette) bool {
        return self.refresh_state.saved_pending or (self.was_presented and win.IsWindowVisible(self.window) == 0);
    }

    pub fn refreshSnapshot(self: *Palette, snapshot: *storage.Snapshot, effective_profile_id: []const u8) void {
        self.source_snapshot = snapshot;
        const data = snapshot.data;
        var selected: usize = 0;
        var selected_profile: ?*const storage.Profile = null;
        if (effective_profile_id.len != 0) {
            for (data.profiles, 1..) |*profile, index| {
                if (std.mem.eql(u8, profile.id, effective_profile_id)) {
                    selected = index;
                    selected_profile = profile;
                    break;
                }
            }
        }
        self.setActiveProfileId(if (selected_profile) |p| p.id else "");
        if (self.window == null) {
            self.refresh_state.saved_pending = true;
            return;
        }
        const had_debounced_search = self.search_debounce_pending;
        self.cancelSearchDebounce();
        if (had_debounced_search) self.rendered_items_sig = null;
        const refreshing = self.refresh_state.refreshing;
        const was_saved_refresh_pending = self.refresh_state.saved_pending;
        var skip_button_restore = false;
        self.refresh_state.refreshing = true;
        defer if (skip_button_restore) {
            self.refresh_state.refreshing = refreshing;
        } else {
            self.restoreInteraction(refreshing);
        };
        self.refresh_state.saved_pending = false;
        const scope_was_failed = self.refresh_state.scope_failed;
        self.refresh_state.scope_failed = false;
        const mode_index: win.LRESULT = if (data.preferences.auto_mode) 0 else 1;
        if (win.SendMessageW(self.mode, win.CB_GETCURSEL, 0, 0) != mode_index)
            _ = win.SendMessageW(self.mode, win.CB_SETCURSEL, @intCast(mode_index), 0);
        if (self.window != null) {
            self.profile_choices.syncComboSnapshot(self.profile, "配信者未選択", snapshot, scope_was_failed) catch {
                self.refresh_state.scope_failed = true;
            };
        }
        const profile_enabled = !data.preferences.auto_mode and !self.refresh_state.scope_failed;
        if ((win.IsWindowEnabled(self.profile) != 0) != profile_enabled)
            _ = win.EnableWindow(self.profile, @intFromBool(profile_enabled));
        if (win.SendMessageW(self.profile, win.CB_GETCURSEL, 0, 0) != @as(win.LRESULT, @intCast(selected)))
            _ = win.SendMessageW(self.profile, win.CB_SETCURSEL, selected, 0);
        const mode = if (data.preferences.auto_mode) "自動判別" else "手動選択";
        const scope = if (selected_profile) |profile| profile.name else "共通の弾幕のみ";
        var label_buf: [256]u8 = undefined;
        const label = windows.fmtTruncate(&label_buf, "{s}：{s}", .{ mode, scope });
        _ = self.last_input_context.set(self.input_context, label);
        var pre_synced_shortcut_hash: ?u64 = null;
        const shortcut_hash = if (self.rows_storage) |store| blk: {
            const h = store.shortcut_labels.sync(&data.preferences);
            pre_synced_shortcut_hash = h;
            break :blk h;
        } else ShortcutLabels.computeHash(&data.preferences);
        const next_sig = ItemsSignature.compute(snapshot.items_rev, selected_profile, shortcut_hash, self.sort_order);
        if (!self.refresh_state.failed and !self.refresh_state.scope_failed and !self.refresh_state.items_coalescer.pending and
            self.rendered_items_sig != null and std.meta.eql(self.rendered_items_sig.?, next_sig))
        {
            if (!was_saved_refresh_pending and !scope_was_failed) skip_button_restore = true;
            return;
        }
        self.refreshItemsWithProfile(selected_profile, pre_synced_shortcut_hash);
    }

    pub fn isRefreshing(self: *const Palette) bool {
        return self.refresh_state.refreshing;
    }

    pub fn needsSavedRefresh(self: *const Palette) bool {
        return self.refresh_state.saved_pending or self.rendered_items_sig == null;
    }

    pub fn isBusy(self: *const Palette) bool {
        return self.refresh_state.refreshing or self.refresh_state.resetting_search;
    }

    pub fn canInsert(self: *const Palette) bool {
        return !self.refresh_state.refreshing and !self.refresh_state.resetting_search and !self.refresh_state.failed;
    }

    pub fn operationsAllowed(self: *const Palette) bool {
        return self.operations_allowed;
    }

    pub fn stopActive(self: *const Palette) bool {
        return self.stop_active;
    }

    pub fn resolveProfileChoice(self: *const Palette, data: storage.Data, index: usize) ?[]const u8 {
        return self.profile_choices.resolve(data, index);
    }

    pub fn rowAt(self: *const Palette, index: usize) ?Row {
        return if (index < self.rows.len) self.rows[index] else null;
    }

    pub fn hasRefreshFailure(self: *const Palette) bool {
        return self.refresh_state.failed;
    }

    pub fn visibleProfileId(self: *const Palette) []const u8 {
        return self.activeProfileId();
    }

    pub fn inputProfile(self: *const Palette) ?*const storage.Profile {
        return self.currentData().findProfile(self.activeProfileId());
    }

    pub fn resetReaction(self: *Palette, defaults: storage.Preferences) void {
        if (self.window == null) return;
        const kind_index: usize = if (defaults.reaction_kind > 0) defaults.reaction_kind - 1 else 0;
        _ = win.SendMessageW(self.reaction_kind, win.CB_SETCURSEL, kind_index, 0);
        _ = win.SendMessageW(self.reaction_count, win.CB_SETCURSEL, std.mem.indexOfScalar(u32, &reaction_counts, defaults.reaction_count) orelse 0, 0);
        _ = win.SendMessageW(self.reaction_interval, win.CB_SETCURSEL, std.mem.indexOfScalar(u32, &reaction_intervals, defaults.reaction_interval_ms) orelse 0, 0);
        self.updateIntervalHint();
    }

    pub fn loadReactionDefaults(self: *Palette, defaults: storage.Preferences) void {
        self.resetReaction(defaults);
        self.settingsStatus("標準設定を読み込みました。変更は今回の実行だけに適用します。");
    }

    fn updateIntervalHint(self: *Palette) void {
        const is_zero = win.SendMessageW(self.reaction_interval, win.CB_GETCURSEL, 0, 0) == 0;
        if (self.last_interval_is_zero == is_zero) return;
        self.last_interval_is_zero = is_zero;
        windows.setText(self.interval_hint, if (is_zero)
            "前の操作が終わり次第、待機なしで次を実行します。"
        else
            "指定間隔には1回あたりの処理時間を含みます。");
    }

    fn syncPendingButtons(self: *Palette) void {
        if (!self.refresh_state.buttons_sync_pending or self.window == null) return;
        self.refresh_state.buttons_sync_pending = false;
        self.applyCommandButtonsNow();
        window_shell.setEnabledIfChanged(self.stop_button, self.stop_active);
    }

    pub fn operationButtons(self: *Palette, allowed: bool, active: bool) void {
        self.operations_allowed = allowed;
        self.stop_active = active;
        if (self.window != null and win.IsWindowVisible(self.window) == 0) {
            self.refresh_state.buttons_sync_pending = true;
            return;
        }
        self.refresh_state.buttons_sync_pending = false;
        self.applyCommandButtonsNow();
        window_shell.setEnabledIfChanged(self.stop_button, active);
    }

    fn commandsAvailable(self: *const Palette) bool {
        return self.operations_allowed and !self.refresh_state.refreshing and !self.refresh_state.resetting_search and !self.refresh_state.items_coalescer.pending;
    }

    fn applyCommandButtonsNow(self: *Palette) void {
        const available = self.commandsAvailable();
        const selected = available and !self.refresh_state.failed and self.list != null and self.selectedIndex() != null;
        self.applyCommandButtonStates(available, selected);
    }

    fn updateCommandButtons(self: *Palette) void {
        if (self.window != null and win.IsWindowVisible(self.window) == 0) {
            self.refresh_state.buttons_sync_pending = true;
            return;
        }
        self.applyCommandButtonsNow();
    }

    fn applyCommandButtonStates(self: *Palette, available: bool, can_insert: bool) void {
        window_shell.setEnabledIfChanged(self.start_button, available);
        window_shell.setEnabledIfChanged(self.save_defaults, available);
        window_shell.setEnabledIfChanged(self.insert_button, can_insert);
    }

    fn restoreInteraction(self: *Palette, refreshing: bool) void {
        self.refresh_state.refreshing = refreshing;
        if (!refreshing) self.updateCommandButtons();
    }

    fn cancelSearchDebounce(self: *Palette) void {
        if (!self.search_debounce_pending) return;
        self.search_debounce_pending = false;
        if (self.window != null) _ = win.KillTimer(self.window, search_debounce_timer_id);
    }

    fn flushPendingSearch(self: *Palette) void {
        if (!self.search_debounce_pending) return;
        self.cancelSearchDebounce();
        if (!self.commandsSuspended()) self.refreshItems();
    }

    fn queueSearch(self: *Palette) void {
        self.inputFailure("");
        self.rendered_items_sig = null;
        if (self.refresh_state.refreshing) {
            self.cancelSearchDebounce();
            self.refresh_state.items_coalescer.pending = true;
            return;
        }
        // Debounce interactive user typing while keeping programmatic SetWindowTextW synchronous.
        if (self.window != null and self.search != null and win.GetFocus() == self.search and
            win.SetTimer(self.window, search_debounce_timer_id, search_debounce_ms, null) != 0)
        {
            self.search_debounce_pending = true;
            return;
        }
        self.cancelSearchDebounce();
        self.refreshItems();
    }

    pub fn resetSearch(self: *Palette) void {
        self.cancelSearchDebounce();
        if (self.window == null) {
            self.selected_id.clearRetainingCapacity();
            self.selection_intent = .automatic;
            self.rendered_items_sig = null;
            return;
        }
        self.inputFailure("");
        {
            self.refresh_state.resetting_search = true;
            defer self.refresh_state.resetting_search = false;
            self.updateCommandButtons();
            _ = win.SetWindowTextW(self.search, windows.wide(""));
            if (self.rows_storage) |store| store.clearSearchText();
        }
        self.selected_id.clearRetainingCapacity();
        self.selection_intent = .automatic;
        self.rendered_items_sig = null;
        self.updateCommandButtons();
    }

    pub fn selectedRow(self: *Palette) ?Row {
        if (self.refresh_state.refreshing or self.commandsSuspended()) return null;
        if (self.refresh_state.failed) return null;
        const index = self.selectedIndex() orelse return null;
        return self.rows[index];
    }

    fn selectedIndex(self: *const Palette) ?usize {
        if (self.list == null or self.refresh_state.saved_pending) return null;
        const revision = self.items_revision;
        const list_count = win.SendMessageW(self.list, win.LVM_GETITEMCOUNT, 0, 0);
        const index = windows.listSelectedIndex(self.list) orelse return null;
        if (self.refresh_state.items_coalescer.pending or self.items_revision != revision or list_count < 0 or @as(usize, @intCast(list_count)) != self.rows.len or
            index >= self.rows.len) return null;
        return index;
    }

    pub fn setSelectedIndex(self: *Palette, index: ?usize) void {
        windows.listSetSingleSelection(self.list, index, false);
    }

    pub fn scrollToTopIndex(self: *Palette, top: usize) void {
        if (self.rows.len == 0) return;
        const target = @min(top, self.rows.len - 1);
        const current = win.SendMessageW(self.list, win.LVM_GETTOPINDEX, 0, 0);
        if (current < 0 or @as(usize, @intCast(current)) == target) return;
        var rect: win.RECT = undefined;
        rect.left = win.LVIR_BOUNDS;
        const row_h: i32 = if (win.SendMessageW(self.list, win.LVM_GETITEMRECT, 0, @bitCast(@intFromPtr(&rect))) != 0)
            rect.bottom - rect.top
        else
            @intCast((win.SendMessageW(self.list, win.LVM_GETITEMSPACING, 1, 0) >> 16) & 0xffff);
        if (row_h <= 0) return;
        const delta: i32 = (@as(i32, @intCast(target)) - @as(i32, @intCast(current))) * row_h;
        _ = win.SendMessageW(self.list, win.LVM_SCROLL, 0, delta);
    }

    fn syncListColumnWidth(self: *Palette) void {
        if (self.list == null) return;
        var list_rect: win.RECT = undefined;
        if (win.GetClientRect(self.list, &list_rect) == 0) return;
        const full_px = list_rect.right - list_rect.left;
        if (full_px > 0 and full_px != self.last_list_width) {
            self.last_list_width = full_px;
            _ = win.SendMessageW(self.list, win.LVM_SETCOLUMNWIDTH, 0, full_px);
        }
    }

    fn reactionCommand(self: Palette, save_defaults: bool) void {
        if (!self.commandsAvailable()) return;
        const kind = win.SendMessageW(self.reaction_kind, win.CB_GETCURSEL, 0, 0);
        const count = win.SendMessageW(self.reaction_count, win.CB_GETCURSEL, 0, 0);
        const interval = win.SendMessageW(self.reaction_interval, win.CB_GETCURSEL, 0, 0);
        if (kind < 0 or kind >= 6 or count < 0 or count >= reaction_counts.len or interval < 0 or interval >= reaction_intervals.len) return;
        if (self.shell.host_port) |port| {
            port.send(.{ .palette_reaction = .{
                .choice = .{
                    .kind = @intCast(kind + 1),
                    .count = reaction_counts[@intCast(count)],
                    .interval = reaction_intervals[@intCast(interval)],
                },
                .save_defaults = save_defaults,
            } });
        }
    }

    pub fn markSearchDirty(self: *Palette) void {
        if (self.rows_storage) |store| store.markSearchDirty();
        self.rendered_items_sig = null;
    }

    pub fn refreshItems(self: *Palette) void {
        self.refreshItemsWithProfile(null, null);
    }

    fn refreshItemsWithProfile(self: *Palette, resolved_profile: ?*const storage.Profile, synced_shortcut_hash: ?u64) void {
        if (self.list == null or self.refresh_state.saved_pending) return;
        if (!self.refresh_state.items_coalescer.beginOrDefer()) return;
        const had_debounced_search = self.search_debounce_pending;
        self.cancelSearchDebounce();
        if (had_debounced_search) self.rendered_items_sig = null;
        const refreshing = self.refresh_state.refreshing;
        self.refresh_state.refreshing = true;
        var last_selection: ?usize = null;
        var computed_selection = false;
        defer {
            self.refresh_state.items_coalescer.active = false;
            self.refresh_state.refreshing = refreshing;
            if (!refreshing) {
                const available = self.commandsAvailable();
                const sel = if (computed_selection and !self.refresh_state.failed and !self.refresh_state.saved_pending)
                    last_selection
                else
                    self.selectedIndex();
                self.applyCommandButtonStates(available, available and !self.refresh_state.failed and sel != null);
            }
        }
        var position = if (self.rows_storage) |store|
            store.takeDeferredListPosition() orelse self.captureListPosition()
        else
            self.captureListPosition();
        defer position.deinit();
        var hint_profile = resolved_profile;
        var hint_hash = synced_shortcut_hash;
        while (!self.refresh_state.saved_pending) {
            if (self.refreshItemsPass(&position, hint_profile, hint_hash)) |sel| {
                last_selection = sel;
                computed_selection = true;
            } else {
                computed_selection = false;
            }
            hint_profile = null;
            hint_hash = null;
            if (!self.refresh_state.items_coalescer.nextPass()) break;
        }
    }

    pub fn changeSort(self: *Palette) void {
        self.cancelSearchDebounce();
        const selected = win.SendMessageW(self.sort_selector, win.CB_GETCURSEL, 0, 0);
        if (selected < 0 or selected >= std.meta.tags(SortOrder).len) return;
        const order: SortOrder = @enumFromInt(selected);
        if (order == self.sort_order) return;
        self.sort_order = order;
        if (self.refresh_state.refreshing) {
            self.refresh_state.items_coalescer.pending = true;
        } else self.refreshItems();
    }

    fn captureListPosition(self: *const Palette) ListPosition {
        const store = self.rows_storage orelse return .{};
        const current = win.SendMessageW(self.list, win.LVM_GETTOPINDEX, 0, 0);
        if (current < 0) return .{};
        const top: usize = @intCast(current);
        const count = win.SendMessageW(self.list, win.LVM_GETITEMCOUNT, 0, 0);
        if (count < 0 or @as(usize, @intCast(count)) != store.publishedRowCount()) return .{};
        var pos: ListPosition = .{ .top = top };
        if (store.publishedIdAt(top)) |row_id| {
            if (row_id.len <= pos.id_buf.len) {
                @memcpy(pos.id_buf[0..row_id.len], row_id);
                pos.id_len = row_id.len;
            } else {
                pos.id_heap = allocator.dupe(u8, row_id) catch null;
            }
        }
        return pos;
    }

    fn restoreListPosition(self: *Palette, position: *const ListPosition) void {
        const store = self.rows_storage orelse return;
        const fallback = @min(position.top, self.rows.len - 1);
        const top = if (position.slice()) |id| store.findPublishedId(id) orelse fallback else fallback;
        self.scrollToTopIndex(top);
    }

    fn refreshItemsPass(self: *Palette, position: *const ListPosition, resolved_profile: ?*const storage.Profile, synced_shortcut_hash: ?u64) ??usize {
        const store = self.ensureRowsStorage() catch {
            self.failItemRefresh();
            return null;
        };
        const raw_query = store.readSearchText(self.search) catch {
            self.failItemRefresh();
            return null;
        };
        if (self.refresh_state.items_coalescer.pending) return null;
        const query = std.mem.trim(u8, raw_query, " \t");
        const profile = resolved_profile orelse self.inputProfile();
        const profile_name = if (profile) |value| value.name else "";

        store.search_needle_w.clearRetainingCapacity();
        if (query.len != 0 and model.queryNeedsUnicodeCaseFold(query)) {
            store.search_needle_w.ensureTotalCapacity(allocator, query.len) catch {
                self.failItemRefresh();
                return null;
            };
            store.search_needle_w.items.len = std.unicode.utf8ToUtf16Le(store.search_needle_w.allocatedSlice(), query) catch {
                self.failItemRefresh();
                return null;
            };
        }
        store.search_scratch_w.clearRetainingCapacity();
        store.search_scratch_u8.clearRetainingCapacity();

        const query_plan = model.QueryPlan.init(query, store.search_needle_w.items);
        var next_count: usize = 0;
        const snap = self.source_snapshot orelse return null;
        const profile_items: []const storage.Item = if (profile) |value| value.items else &.{};
        const shared_items: []const storage.Item = snap.data.shared_items;
        const staging = store.stagingRows();
        const profile_truncated = if (profile) |value|
            model.collectMatching(staging, &next_count, profile_items, value.id, query_plan, &store.search_scratch_w, &store.search_scratch_u8)
        else
            false;
        const profile_count = next_count;
        const truncated = profile_truncated or
            model.collectMatching(staging, &next_count, shared_items, "", query_plan, &store.search_scratch_w, &store.search_scratch_u8);
        const prefs = snap.data.preferences;
        const shortcut_hash = synced_shortcut_hash orelse store.shortcut_labels.sync(&prefs);
        if (self.sort_order == .scope_asc) {
            if (profile_count > 0 and profile_count < next_count and std.ascii.orderIgnoreCase("共通", profile_name) == .lt) {
                std.mem.rotate(Row, staging[0..next_count], profile_count);
            }
        } else if (self.sort_order != .saved) {
            const context: SortContext = .{ .order = self.sort_order, .labels = &store.shortcut_labels };
            std.mem.sort(Row, staging[0..next_count], context, SortContext.lessThan);
        }
        const next_lease = snap.acquireLease();

        const redraw = windows.RedrawGuard.begin(self.list);
        defer redraw.end();
        if (!windows.setVirtualListCount(self.list, next_count, win.LVSICF_NOINVALIDATEALL | win.LVSICF_NOSCROLL)) {
            next_lease.release();
            self.failItemRefresh();
            return null;
        }

        if (self.refresh_state.items_coalescer.pending) {
            next_lease.release();
            return null;
        }
        self.rows = store.publish(next_count, next_lease);
        self.published_profile_name = profile_name;
        self.items_revision +%= 1;
        self.refresh_state.failed = self.refresh_state.scope_failed;
        self.rendered_items_sig = if (self.refresh_state.failed) null else ItemsSignature.compute(snap.items_rev, profile, shortcut_hash, self.sort_order);
        self.search_guidance = if (truncated)
            "先頭500件のみ表示しています。検索で絞り込めます。\r\nダブルクリックまたは Enter でチャット欄へ入力します。"
        else if (self.rows.len > 0)
            "ダブルクリックまたは Enter で入力欄へ挿入します（送信は YouTube 側で行います）。"
        else if (query.len != 0)
            "条件に一致する弾幕がありません。検索語を変えるか「弾幕を管理…」から追加してください。"
        else
            "登録済みの弾幕がありません。「弾幕を管理…」から追加できます。";
        const retained = if (self.selected_id.items.len != 0) for (self.rows, 0..) |row, n| {
            if (std.mem.eql(u8, row.item.id, self.selected_id.items)) break n;
        } else null else null;
        if (self.selection_intent == .explicit and retained == null) self.selection_intent = .reselect;
        const selection: ?usize = if (self.rows.len > 0)
            retained orelse if (self.selection_intent == .reselect) null else 0
        else
            null;
        self.setSelectedIndex(selection);
        if (!self.refresh_state.items_coalescer.pending) {
            if (retained != null) {
                self.restoreListPosition(position);
            } else if (selection) |idx| {
                _ = win.SendMessageW(self.list, win.LVM_ENSUREVISIBLE, idx, 0);
            }
        }
        self.syncListColumnWidth();
        self.showSelectionFor(selection);
        return selection;
    }

    fn failItemRefresh(self: *Palette) void {
        if (self.refresh_state.items_coalescer.pending) return;
        self.refresh_state.failed = true;
        self.rendered_items_sig = null;
        if (self.rows_storage) |store| store.clearPublished();
        self.rows = &.{};
        self.published_profile_name = "";
        self.items_revision +%= 1;
        _ = windows.setVirtualListCount(self.list, 0, win.LVSICF_NOINVALIDATEALL);
        self.search_guidance = "弾幕一覧を更新できませんでした。検索し直してください。";
        self.showSelection();
    }

    fn formatRowWide(self: *const Palette, idx: usize, buf: []u16) []const u16 {
        if (idx >= self.rows.len or self.refresh_state.saved_pending) return &.{};
        const store = self.rows_storage orelse return &.{};
        const row = self.rows[idx];
        var pos: usize = 0;
        if (row.profile_id.len == 0) {
            windows.appendWide(buf, &pos, windows.wide("共通　"));
        } else {
            windows.appendText(buf, &pos, self.published_profile_name);
            windows.appendWide(buf, &pos, windows.wide("　"));
        }
        windows.appendText(buf, &pos, row.item.name);
        const suffix = store.shortcut_labels.suffixWideForRow(row);
        if (suffix.len > 0) windows.appendWide(buf, &pos, suffix);
        return buf[0..pos];
    }

    fn notify(self: *Palette, header: *const win.NMHDR) win.LRESULT {
        if (header.hwndFrom != self.list) return 0;
        switch (@as(i32, @bitCast(header.code))) {
            windows.lvn_getdispinfow => {
                const disp: *win.NMLVDISPINFOW = @ptrCast(@alignCast(@constCast(header)));
                if ((disp.item.mask & win.LVIF_TEXT) != 0 and disp.item.iItem >= 0) {
                    var buf: [512]u16 = undefined;
                    windows.writeDispInfoWide(&disp.item, self.formatRowWide(@intCast(disp.item.iItem), &buf));
                }
            },
            windows.lvn_odfinditemw => {
                const find: *const win.NMLVFINDITEMW = @ptrCast(@alignCast(header));
                return windows.handleVirtualFindItem(find, self.rows.len, self, formatRowWide);
            },
            windows.lvn_itemchanged => {
                if (self.commandsSuspended() or self.refresh_state.refreshing) return 0;
                const item_change: *const win.NMLISTVIEW = @ptrCast(@alignCast(header));
                if ((item_change.uChanged & win.LVIF_STATE) != 0 and
                    ((item_change.uOldState ^ item_change.uNewState) & win.LVIS_SELECTED) != 0)
                {
                    self.selectionChanged();
                }
            },
            windows.nm_click => {
                if (self.commandsSuspended() or self.refresh_state.refreshing) return 0;
                if (self.selectedIndex() != null) self.selection_intent = .explicit;
            },
            windows.nm_dblclk => {
                if (self.commandsSuspended()) return 0;
                self.insert();
            },
            else => {},
        }
        return 0;
    }

    fn showSelection(self: *Palette) void {
        if (self.refresh_state.items_coalescer.pending) return;
        self.showSelectionFor(self.selectedIndex());
    }

    fn showSelectionFor(self: *Palette, selected: ?usize) void {
        if (self.refresh_state.items_coalescer.pending) return;
        const item = if (selected) |index| self.rows[index].item else null;
        const preview_text = if (item) |value| value.text else "";
        _ = self.last_preview.set(self.preview, preview_text);
        if (self.refresh_state.items_coalescer.pending) return;
        self.showSearchHint();
        if (self.refresh_state.items_coalescer.pending) return;
        if (item) |value| {
            if (std.mem.eql(u8, self.selected_id.items, value.id)) return;
            self.selected_id.ensureTotalCapacity(allocator, value.id.len) catch return;
            self.selected_id.clearRetainingCapacity();
            self.selected_id.appendSliceAssumeCapacity(value.id);
        } else {
            self.selected_id.clearRetainingCapacity();
        }
    }

    fn showSearchHint(self: *Palette) void {
        if (!self.refresh_state.failed and self.rows.len != 0 and self.selection_intent == .reselect) {
            var message: [512]u8 = undefined;
            _ = self.last_search_hint.set(self.search_hint, windows.fmtTruncate(&message, "弾幕を選び直してください。\r\n{s}", .{self.search_guidance}));
            return;
        }
        _ = self.last_search_hint.set(self.search_hint, self.search_guidance);
    }

    pub fn selectionChanged(self: *Palette) void {
        if (self.refresh_state.refreshing) return;
        const selected = self.selectedIndex();
        if (selected != null) self.selection_intent = .explicit;
        self.refresh_state.refreshing = true;
        self.showSelectionFor(selected);
        self.refresh_state.refreshing = false;
        const available = self.commandsAvailable();
        self.applyCommandButtonStates(available, available and !self.refresh_state.failed and selected != null);
        if (self.refresh_state.items_coalescer.pending) self.refreshItems();
    }

    pub fn insert(self: *Palette) void {
        self.flushPendingSearch();
        if (!self.commandsAvailable() or self.refresh_state.failed) return;
        const index = self.selectedIndex() orelse return;
        if (self.commandsAvailable() and !self.refresh_state.failed) {
            if (self.shell.host_port) |port| port.send(.{ .palette_insert = index });
        }
    }

    pub fn resize(self: *Palette) void {
        if (self.search_hint == null) return;
        const flags: u8 = (@as(u8, @intFromBool(self.input_banner.isVisible()))) |
            (@as(u8, @intFromBool(self.reaction_banner.isVisible())) << 1) |
            (@as(u8, @intFromBool(self.settings_banner.isVisible())) << 2);
        self.shell.arrangeLayout(self.window, 32, minimum_width, compact_width, flags, self, layoutPass);
        self.syncListColumnWidth();
    }

    pub fn layoutPass(self: *Palette, width: i32, height: i32, apply: bool) i32 {
        const Space = layout_ui.Space;
        const m = layout_ui.Metrics.fromFont(self.shell.dpi, self.shell.font.line_height);
        const search_hint_h = @max(52, m.caption * 2 + Space.md);
        const input_notice_h = @max(60, m.caption * 3);
        const notice_slot_h = @max(32, m.caption + Space.md);
        const preview_h = @max(48, m.label * 2 + Space.sm);
        const area = (layout_ui.Rect{ .x = 0, .y = 0, .width = width, .height = height }).inset(Space.md);
        const compact = width < compact_width;
        const p = layout_ui.Placer(WindowShell).init(if (apply) &self.shell else null);
        var stack = p.stack(area, Space.xs);

        {
            var top_row = layout_ui.HStack.init(stack.row(m.button), Space.sm);
            p.place(self.mode, layout_ui.comboDropdown(top_row.fixed(136).withHeight(m.combo), 160));
            p.place(self.support_button, top_row.fixedRight(110));
            p.place(self.profile, layout_ui.comboDropdown(top_row.fill().withHeight(m.combo), 216));
        }
        {
            var context_row = layout_ui.HStack.init(stack.row(m.button), Space.sm);
            p.place(self.link_button, context_row.fixedRight(124));
            p.place(self.input_context, context_row.fill().withHeight(m.caption));
        }
        if (stack.optionalRow(self.input_banner.isVisible(), input_notice_h)) |notice_rect| {
            p.place(self.input_notice, notice_rect);
        }
        stack.spacer(Space.xs);
        p.place(self.search_label, stack.row(m.label));
        p.place(self.search, stack.row(m.input));
        p.place(self.search_hint, stack.row(search_hint_h));
        {
            var sort_bar = layout_ui.HStack.init(stack.row(m.combo), Space.sm);
            p.place(self.sort_label, sort_bar.fixed(74));
            p.place(self.sort_selector, layout_ui.comboDropdown(sort_bar.fixed(160), 140));
        }
        if (stack.optionalBottomRow(self.settings_banner.isVisible(), notice_slot_h)) |rect| {
            p.place(self.settings_notice, rect);
        }
        if (stack.optionalBottomRow(self.reaction_banner.isVisible(), notice_slot_h)) |rect| {
            p.place(self.reaction_notice, rect);
        }
        p.place(self.message, stack.bottomRow(notice_slot_h));
        stack.bottomSpacer(Space.xs);
        if (compact) {
            var defaults_row = layout_ui.HStack.init(stack.bottomRow(m.button), Space.sm);
            p.place(self.save_defaults, defaults_row.fixed(116));
            p.place(self.load_defaults, defaults_row.fixed(104));
        }
        {
            var btn_row = layout_ui.HStack.init(stack.bottomRow(m.button), Space.sm);
            p.place(self.start_button, btn_row.fixed(184));
            p.place(self.stop_button, btn_row.fixed(58));
            if (!compact) {
                p.place(self.save_defaults, btn_row.fixed(116));
                p.place(self.load_defaults, btn_row.fixed(104));
            }
        }
        p.place(self.interval_hint, stack.bottomRow(m.caption));
        {
            var rx_row = layout_ui.HStack.init(stack.bottomRow(m.combo), Space.sm);
            const kind_width: i32 = if (compact) 124 else 142;
            const count_width: i32 = if (compact) 76 else 100;
            const interval_width: i32 = if (compact) 104 else 112;
            p.place(self.reaction_kind, layout_ui.comboDropdown(rx_row.fixed(kind_width), 184));
            p.place(self.reaction_count, layout_ui.comboDropdown(rx_row.fixed(count_width), 164));
            p.place(self.reaction_interval, layout_ui.comboDropdown(rx_row.fixed(interval_width), 208));
        }
        p.place(self.reaction_registration, stack.bottomRow(m.caption));
        {
            var rx_head_row = layout_ui.HStack.init(stack.bottomRow(m.button), Space.sm);
            p.place(self.reaction_menu_button, rx_head_row.fixedRight(132));
            p.place(self.reaction_heading, rx_head_row.fill().withHeight(m.heading));
        }
        stack.bottomSpacer(Space.sm);
        {
            var action_row = layout_ui.HStack.init(stack.bottomRow(m.button), Space.sm);
            p.place(self.insert_button, action_row.fixed(176));
            p.place(self.manage_button, action_row.fixed(124));
        }
        stack.bottomSpacer(Space.xs);
        p.place(self.preview, stack.bottomRow(preview_h));
        p.place(self.preview_label, stack.bottomRow(m.label));
        p.place(self.list, stack.fill(28));
        return stack.requiredHeight(Space.md);
    }

    const window_hooks = window_shell.makeWindowHooks(Palette, .{
        .roleEntries = roleEntries,
        .resize = resize,
    });
};

fn addWideText(hwnd: win.HWND, message: win.UINT, value: [:0]const u16) bool {
    return win.SendMessageW(hwnd, message, 0, @bitCast(@intFromPtr(value.ptr))) >= 0;
}

const handle = window_shell.makeWndProc(Palette, &Palette.window_hooks, .{ .track_minimum = true, .unbound_ctl_color = true }, onMessage);

fn onMessage(palette: *Palette, hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) win.LRESULT {
    switch (message) {
        win.DM_GETDEFID => return windows.defaultButtonResult(@intFromEnum(Id.insert)),
        win.WM_CLOSE => {
            palette.cancelSearchDebounce();
            palette.settingsStatus("");
            _ = win.ShowWindow(hwnd, win.SW_HIDE);
        },
        win.WM_TIMER => if (wparam == Palette.search_debounce_timer_id) {
            palette.flushPendingSearch();
        },
        win.WM_SHOWWINDOW => if (wparam != 0) {
            palette.was_presented = true;
            palette.prepareVisible();
        },
        win.WM_NOTIFY => return palette.notify(@ptrFromInt(@as(usize, @bitCast(lparam)))),
        win.WM_COMMAND => {
            const control_id = std.meta.intToEnum(Id, windows.low(wparam)) catch return 0;
            const code = windows.high(wparam);
            if (control_id == .search and code == win.EN_CHANGE) {
                palette.markSearchDirty();
            }
            if (palette.commandsSuspended()) return 0;
            switch (control_id) {
                .search => if (code == win.EN_CHANGE and !palette.refresh_state.resetting_search) palette.queueSearch(),
                .sort => if (code == win.CBN_SELCHANGE) palette.changeSort(),
                .insert => if (code == win.BN_CLICKED) palette.insert(),
                .stop => if (code == win.BN_CLICKED) {
                    if (palette.shell.host_port) |port| port.send(.palette_stop);
                },
                .manage => if (code == win.BN_CLICKED and !palette.refresh_state.refreshing) {
                    if (palette.shell.host_port) |port| port.send(.palette_manage);
                },
                .link => if (code == win.BN_CLICKED) {
                    if (palette.shell.host_port) |port| port.send(.palette_link);
                },
                .support => if (code == win.BN_CLICKED) {
                    if (palette.shell.host_port) |port| port.send(.{ .palette_support = palette.support_button });
                },
                .reaction_menu => if (code == win.BN_CLICKED) {
                    if (palette.shell.host_port) |port| port.send(.{ .palette_reaction_menu = palette.reaction_menu_button });
                },
                .auto_mode => if (code == win.CBN_SELCHANGE) {
                    const mode_idx = @max(0, win.SendMessageW(palette.mode, win.CB_GETCURSEL, 0, 0));
                    if (palette.shell.host_port) |port| port.send(.{ .palette_mode = mode_idx == 0 });
                },
                .profile => if (code == win.CBN_SELCHANGE and !palette.refresh_state.refreshing) {
                    const profile_idx = win.SendMessageW(palette.profile, win.CB_GETCURSEL, 0, 0);
                    if (profile_idx >= 0) {
                        if (palette.shell.host_port) |port| port.send(.{ .palette_profile = @intCast(profile_idx) });
                    }
                },
                .reaction_kind, .reaction_count => if (code == win.CBN_SELCHANGE) palette.settingsStatus(""),
                .reaction_interval => if (code == win.CBN_SELCHANGE) {
                    palette.settingsStatus("");
                    palette.updateIntervalHint();
                },
                .start => if (code == win.BN_CLICKED) {
                    palette.settingsStatus("");
                    palette.reactionCommand(false);
                },
                .save_defaults => if (code == win.BN_CLICKED) palette.reactionCommand(true),
                .load_defaults => if (code == win.BN_CLICKED) palette.loadReactionDefaults(palette.currentPrefs()),
                .list => {},
            }
        },
        else => return win.DefWindowProcW(hwnd, message, wparam, lparam),
    }
    return 0;
}
