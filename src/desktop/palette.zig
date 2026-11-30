const std = @import("std");
const spec_constants = @import("spec_constants");
const storage = @import("storage");
const windows = @import("desktop_win");
const reaction_progress = @import("reaction_progress.zig");
const viewport = @import("viewport.zig");
const layout_ui = @import("layout.zig");
const results = @import("palette_results.zig");
const model = @import("palette_model.zig");
const host_bridge = @import("host_bridge.zig");
const window_shell = @import("window_shell.zig");
const WindowShell = window_shell.WindowShell;
const NoticeBanner = window_shell.NoticeBanner;
const virtual_list = @import("virtual_list.zig");
const ui_contract = @import("ui_contract");
const win = windows.api;
const allocator = windows.heap;

pub const class = ui_contract.palette_class;
const search_timer = 1;
pub const wm_manage = windows.app_msg.palette_manage;
pub const wm_support = windows.app_msg.palette_support;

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
pub const search_debounce_ms: u32 = spec_constants.palette_search_debounce_ms;
pub const minimum_width = 344;
pub const compact_width = 535;

pub const ReactionOptions = struct { kind: u8, count: u32, interval: u32 };
const reaction_counts = storage.Preferences.reaction_counts;
const reaction_intervals = storage.Preferences.reaction_intervals;

pub const SearchState = union(enum) {
    idle,
    debouncing: u64,
    retry_needed,

    pub fn due(self: SearchState) ?u64 {
        return switch (self) {
            .debouncing => |ts| ts,
            else => null,
        };
    }
};

pub const Palette = struct {
    pub const Row = model.Row;
    const ListPosition = struct {
        top: usize = 0,
        id_buf: [64]u8 = undefined,
        id_len: usize = 0,
        id_heap: ?[]u8 = null,

        fn slice(self: *const ListPosition) ?[]const u8 {
            if (self.id_heap) |heap_id| return heap_id;
            return if (self.id_len != 0) self.id_buf[0..self.id_len] else null;
        }

        fn deinit(self: *ListPosition) void {
            if (self.id_heap) |heap_id| {
                allocator.free(heap_id);
                self.id_heap = null;
            }
        }
    };

    window: win.HWND = null,
    shell: WindowShell = .{},
    host_sink: ?host_bridge.PaletteSink = null,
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
    profile_choices: @import("profile_choices.zig") = .{},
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
    search_state: SearchState = .idle,
    data: storage.Data = .{},
    source_snapshot: ?*storage.Snapshot = null,
    published_lease: ?storage.Snapshot.LibraryLease = null,
    rows_storage: ?*PaletteRows = null,
    rows: []const Row = &.{},
    count: usize = 0,
    last_list_width: i32 = 0,
    items_revision: u64 = 0,
    current_snapshot_version: ?u64 = null,
    rendered_items_sig: ?ItemsSignature = null,
    selected_id: ?[]u8 = null,
    selection_intent: enum { automatic, explicit, reselect } = .automatic,
    saved_refresh_pending: bool = false,
    was_presented: bool = false,
    sort_order: SortOrder = .saved,
    operations_allowed: bool = true,
    stop_active: bool = false,
    refreshing: bool = false,
    items_refreshing: bool = false,
    items_pending: bool = false,
    resetting_search: bool = false,
    refresh_failed: bool = false,
    scope_refresh_failed: bool = false,
    detected_profile: bool = false,
    last_interval_is_zero: ?bool = null,

    comptime {
        if (@sizeOf(Palette) > 2048) @compileError("Palette inline struct exceeded 2 KiB budget");
    }

    pub fn searchDue(self: *const Palette) ?u64 {
        return self.search_state.due();
    }

    fn ensureRowsStorage(self: *Palette) !*PaletteRows {
        if (self.rows_storage) |store| return store;
        const store = try PaletteRows.create();
        self.rows_storage = store;
        return store;
    }

    pub fn open(self: *Palette, _: win.HWND) !void {
        if (!virtual_list.ensureListViewControls()) return error.CreatePaletteControl;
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
        for (mode_labels_w) |label| _ = addWideText(self.mode, win.CB_ADDSTRING, label);
        self.input_notice = try viewport.createControlHidden(self.window, "STATIC", "", win.SS_NOPREFIX, null);
        self.search_label = try viewport.createControl(self.window, "STATIC", "弾幕を検索（名前・本文）", 0, null);
        self.search = try viewport.createControl(self.window, "EDIT", "", win.ES_AUTOHSCROLL | win.WS_TABSTOP | win.WS_BORDER, Id.search);
        self.sort_label = try viewport.createControl(self.window, "STATIC", "並べ替え", 0, null);
        self.sort_selector = try viewport.createControl(self.window, "COMBOBOX", "", win.CBS_DROPDOWNLIST | win.WS_TABSTOP, Id.sort);
        for (std.meta.tags(SortOrder)) |order|
            if (!addWideText(self.sort_selector, win.CB_ADDSTRING, order.wideLabel())) return error.CreatePaletteSortChoices;
        _ = win.SendMessageW(self.sort_selector, win.CB_SETCURSEL, @intFromEnum(self.sort_order), 0);
        self.list = virtual_list.createOwnerDataListView(self.window, windows.LVS_NOCOLUMNHEADER, Id.list, &.{
            .{ .width_px = self.shell.dpi.pixels(480) },
        }) catch return error.CreatePaletteControl;
        self.preview_label = try viewport.createControl(self.window, "STATIC", "選択中の本文プレビュー", 0, null);
        self.preview = try viewport.createControl(self.window, "EDIT", "", win.ES_READONLY | win.ES_MULTILINE | win.WS_VSCROLL | win.WS_BORDER | win.WS_TABSTOP, null);
        self.insert_button = try viewport.createControl(self.window, "BUTTON", "チャット欄へ入力（Enter）", win.BS_DEFPUSHBUTTON | win.WS_TABSTOP, Id.insert);
        self.manage_button = try viewport.createControl(self.window, "BUTTON", "弾幕を管理…", win.WS_TABSTOP, Id.manage);
        self.reaction_heading = try viewport.createControl(self.window, "STATIC", "リアクション連打（今回の設定）", 0, null);
        self.reaction_menu_button = try viewport.createControl(self.window, "BUTTON", "ボタン設定・結果…", win.WS_TABSTOP, Id.reaction_menu);
        self.reaction_registration = try viewport.createControl(self.window, "STATIC", "対象ブラウザー：未選択", win.SS_NOPREFIX, null);
        self.reaction_kind = try viewport.createControl(self.window, "COMBOBOX", "", win.CBS_DROPDOWNLIST | win.WS_TABSTOP, Id.reaction_kind);
        self.reaction_count = try viewport.createControl(self.window, "COMBOBOX", "", win.CBS_DROPDOWNLIST | win.WS_TABSTOP, Id.reaction_count);
        self.reaction_interval = try viewport.createControl(self.window, "COMBOBOX", "", win.CBS_DROPDOWNLIST | win.WS_TABSTOP, Id.reaction_interval);
        self.interval_hint = try viewport.createControl(self.window, "STATIC", "", win.SS_NOPREFIX, null);
        self.start_button = try viewport.createControl(self.window, "BUTTON", "3秒後にリアクション開始", win.WS_TABSTOP, Id.start);
        self.stop_button = try viewport.createControl(self.window, "BUTTON", "停止", win.WS_TABSTOP | win.WS_DISABLED, Id.stop);
        self.save_defaults = try viewport.createControl(self.window, "BUTTON", "既定として保存", win.WS_TABSTOP, Id.save_defaults);
        self.load_defaults = try viewport.createControl(self.window, "BUTTON", "既定に戻す", win.WS_TABSTOP, Id.load_defaults);
        for (reaction_kind_labels_w) |kind| _ = addWideText(self.reaction_kind, win.CB_ADDSTRING, kind);
        for (reaction_count_labels_w) |label| _ = addWideText(self.reaction_count, win.CB_ADDSTRING, label);
        for (reaction_interval_labels_w) |label| _ = addWideText(self.reaction_interval, win.CB_ADDSTRING, label);
        self.message = try viewport.createControl(self.window, "STATIC", "YouTubeのチャット欄を選んだ状態で、弾幕を選んで Enter を押します。", win.SS_NOPREFIX, null);
        self.reaction_notice = try viewport.createControlHidden(self.window, "STATIC", "", win.SS_NOPREFIX, null);
        self.reaction_banner = .{};
        self.settings_notice = try viewport.createControlHidden(self.window, "STATIC", "", win.SS_NOPREFIX, null);
        self.settings_banner = .{};
        self.search_hint = try viewport.createControl(self.window, "STATIC", "", 0, null);
        self.applyFonts();
        self.resize();
    }

    fn applyFonts(self: *Palette) void {
        self.shell.font.applyHierarchy(self.window, &.{self.reaction_heading}, &.{
            self.input_context,
            self.reaction_registration,
            self.search_hint,
            self.interval_hint,
            self.message,
            self.reaction_notice,
            self.settings_notice,
        });
    }

    pub fn close(self: *Palette) void {
        self.profile_choices.clear();
        self.shell.closeWindow(&self.window);
        if (self.published_lease) |lease| lease.release();
        if (self.selected_id) |id| allocator.free(id);
        if (self.rows_storage) |store| store.destroy();
        self.* = .{};
    }

    pub fn show(self: *Palette) void {
        if (self.window == null) return;
        if (self.saved_refresh_pending) {
            if (self.source_snapshot) |snap| {
                self.refreshSnapshot(snap);
            } else {
                self.refreshWithVersion(self.data, self.current_snapshot_version);
            }
        }
        self.was_presented = true;
        self.shell.presentWindow(self.window, self.search, self, resizeErased);
    }

    fn closeOnEscapeErased(ctx: *anyopaque) void {
        const self: *Palette = @ptrCast(@alignCast(ctx));
        _ = win.SendMessageW(self.window, win.WM_CLOSE, 0, 0);
    }

    fn applyFontsErased(ctx: *anyopaque) void {
        @as(*Palette, @ptrCast(@alignCast(ctx))).applyFonts();
    }

    fn resizeErased(ctx: *anyopaque) void {
        @as(*Palette, @ptrCast(@alignCast(ctx))).resize();
    }

    pub fn filterMessage(self: *Palette, message: *win.MSG) bool {
        return self.shell.filterMessage(self.window, message, true, self, closeOnEscapeErased, resizeErased);
    }

    pub fn filterMessageVerified(self: *Palette, message: *win.MSG) bool {
        return self.shell.filterMessageVerified(self.window, message, true, self, closeOnEscapeErased, resizeErased);
    }

    pub fn status(self: *Palette, value: []const u8) void {
        if (self.message == null) return;
        if (self.rows_storage) |store| _ = store.last_message.set(&store.last_message_buf, self.message, value) else windows.setText(self.message, value);
    }

    pub fn inputFailure(self: *Palette, message: []const u8) void {
        const buf: ?[]u8 = if (self.rows_storage) |store| &store.input_notice_buf else null;
        var needs_resize = self.input_banner.setCached(buf, self.input_notice, message, true);
        if (self.input_banner.isVisible() and self.shell.viewport.scroll(self.window, win.SB_VERT, win.SB_TOP, self.shell.dpi)) {
            needs_resize = true;
        }
        if (needs_resize) self.resize();
    }

    pub fn reactionStatus(self: *Palette, value: []const u8) bool {
        if (self.reaction_notice == null) return true;
        const buf: ?[]u8 = if (self.rows_storage) |store| &store.reaction_notice_buf else null;
        const toggled = self.reaction_banner.setCheckedCached(buf, self.reaction_notice, value, false) orelse return false;
        if (self.window != null and toggled) self.resize();
        return true;
    }

    pub fn settingsStatus(self: *Palette, value: []const u8) void {
        const buf: ?[]u8 = if (self.rows_storage) |store| &store.settings_notice_buf else null;
        if (self.settings_banner.setCached(buf, self.settings_notice, value, false) and self.window != null) self.resize();
    }

    pub fn settingsError(self: *Palette, value: []const u8) void {
        const buf: ?[]u8 = if (self.rows_storage) |store| &store.settings_notice_buf else null;
        if (self.settings_banner.setCached(buf, self.settings_notice, value, true) and self.window != null) self.resize();
    }

    pub fn registrationStatus(self: *Palette, value: []const u8) void {
        if (self.reaction_registration == null) return;
        if (self.rows_storage) |store| _ = store.last_registration.set(&store.last_registration_buf, self.reaction_registration, value) else windows.setText(self.reaction_registration, value);
    }

    pub fn deferHiddenRefreshSnapshot(self: *Palette, snapshot: *storage.Snapshot) void {
        self.source_snapshot = snapshot;
        self.deferHiddenRefreshWithVersion(snapshot.data, snapshot.version);
    }

    pub fn deferHiddenRefreshWithVersion(self: *Palette, data: storage.Data, snapshot_version: ?u64) void {
        self.saved_refresh_pending = true;
        if (self.window != null) _ = self.cancelSearch();
        self.data = data;
        self.current_snapshot_version = snapshot_version;
        // Old native labels can stay hidden, but their row values borrow the old snapshot.
        self.count = 0;
        self.items_revision +%= 1;
        self.rendered_items_sig = null;
        if (self.items_refreshing) self.items_pending = true;
        self.refresh_failed = false;
    }

    fn commandsSuspended(self: *const Palette) bool {
        return self.saved_refresh_pending or (self.was_presented and win.IsWindowVisible(self.window) == 0);
    }

    pub fn refresh(self: *Palette, data: storage.Data) void {
        self.source_snapshot = null;
        self.refreshWithVersion(data, null);
    }

    pub fn refreshSnapshot(self: *Palette, snapshot: *storage.Snapshot) void {
        self.source_snapshot = snapshot;
        self.refreshWithVersion(snapshot.data, snapshot.version);
    }

    pub fn refreshWithVersion(self: *Palette, data: storage.Data, snapshot_version: ?u64) void {
        if (self.window == null) {
            self.data = data;
            self.current_snapshot_version = snapshot_version;
            self.saved_refresh_pending = true;
            return;
        }
        const refreshing = self.refreshing;
        const was_saved_refresh_pending = self.saved_refresh_pending;
        var skip_button_restore = false;
        self.refreshing = true;
        defer if (skip_button_restore) {
            self.refreshing = refreshing;
        } else {
            self.restoreInteraction(refreshing);
        };
        self.saved_refresh_pending = false;
        const scope_was_failed = self.scope_refresh_failed;
        self.scope_refresh_failed = false;
        self.data = data;
        self.current_snapshot_version = snapshot_version;
        const mode_index: win.LRESULT = if (data.preferences.auto_mode) 0 else 1;
        if (win.SendMessageW(self.mode, win.CB_GETCURSEL, 0, 0) != mode_index)
            _ = win.SendMessageW(self.mode, win.CB_SETCURSEL, @intCast(mode_index), 0);
        if (self.window != null) {
            self.profile_choices.syncCombo(self.profile, "配信者未選択", data.profiles, snapshot_version, scope_was_failed) catch {
                self.scope_refresh_failed = true;
            };
        }
        const profile_id = self.visibleProfileId();
        var selected: usize = 0;
        var selected_profile: ?*const storage.Profile = null;
        if (profile_id.len != 0) {
            for (data.profiles, 1..) |*profile, index| {
                if (std.mem.eql(u8, profile.id, profile_id)) {
                    selected = index;
                    selected_profile = profile;
                    break;
                }
            }
        }
        const profile_enabled = !data.preferences.auto_mode and !self.scope_refresh_failed;
        if ((win.IsWindowEnabled(self.profile) != 0) != profile_enabled)
            _ = win.EnableWindow(self.profile, @intFromBool(profile_enabled));
        if (win.SendMessageW(self.profile, win.CB_GETCURSEL, 0, 0) != @as(win.LRESULT, @intCast(selected)))
            _ = win.SendMessageW(self.profile, win.CB_SETCURSEL, selected, 0);
        const mode = if (self.data.preferences.auto_mode) "自動判別" else "手動選択";
        const scope = if (selected_profile) |profile| profile.name else "共通の弾幕のみ";
        var label_buf: [256]u8 = undefined;
        const label = windows.fmtTruncate(&label_buf, "{s}：{s}", .{ mode, scope });
        if (self.rows_storage) |store| _ = store.last_input_context.set(&store.last_input_context_buf, self.input_context, label) else windows.setText(self.input_context, label);
        if (snapshot_version) |version| {
            const shortcut_hash = if (self.rows_storage) |store|
                store.shortcut_labels.sync(&self.data.preferences)
            else
                ShortcutLabels.computeHash(&self.data.preferences);
            const next_sig = ItemsSignature.compute(version, selected_profile, shortcut_hash, self.sort_order);
            if (!self.refresh_failed and !self.scope_refresh_failed and !self.items_pending and self.searchDue() == null and
                self.rendered_items_sig != null and std.meta.eql(self.rendered_items_sig.?, next_sig))
            {
                if (!was_saved_refresh_pending and !scope_was_failed) skip_button_restore = true;
                return;
            }
        }
        self.refreshItems();
    }

    pub fn setDetectedProfile(self: *Palette, detected: bool) void {
        self.detected_profile = detected;
    }

    pub fn applyDetectedPreferences(self: *Palette, next: storage.Preferences) void {
        self.data.preferences = next;
        self.detected_profile = true;
    }

    pub fn isBusy(self: *const Palette) bool {
        return self.refreshing or self.resetting_search;
    }

    pub fn canInsert(self: *const Palette) bool {
        return !self.refreshing and !self.resetting_search and !self.refresh_failed and self.searchDue() == null;
    }

    pub fn rowAt(self: *const Palette, index: usize) ?Row {
        return if (index < self.count) self.rows[index] else null;
    }

    pub fn hasRefreshFailure(self: *const Palette) bool {
        return self.refresh_failed;
    }

    pub fn visibleProfileId(self: *const Palette) []const u8 {
        if (self.data.preferences.auto_mode and !self.detected_profile) return "";
        return self.data.preferences.input_profile_id;
    }

    pub fn inputProfile(self: *const Palette) ?*const storage.Profile {
        return self.data.findProfile(self.visibleProfileId());
    }

    pub fn resetReaction(self: *Palette, defaults: storage.Preferences) void {
        if (self.window == null) return;
        _ = win.SendMessageW(self.reaction_kind, win.CB_SETCURSEL, defaults.reaction_kind - 1, 0);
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

    pub fn operationButtons(self: *Palette, allowed: bool, active: bool) void {
        self.operations_allowed = allowed;
        self.stop_active = active;
        self.updateCommandButtons();
        if (self.stop_button != null and (win.IsWindowEnabled(self.stop_button) != 0) != active)
            _ = win.EnableWindow(self.stop_button, @intFromBool(active));
    }

    fn commandsAvailable(self: *const Palette) bool {
        return self.operations_allowed and !self.refreshing and !self.resetting_search and !self.items_pending;
    }

    fn updateCommandButtons(self: *Palette) void {
        const available = self.commandsAvailable();
        const selected = available and !self.refresh_failed and self.searchDue() == null and self.selectedIndex() != null;
        self.applyCommandButtonStates(available, selected);
    }

    fn applyCommandButtonStates(self: *Palette, available: bool, can_insert: bool) void {
        if (self.start_button != null and (win.IsWindowEnabled(self.start_button) != 0) != available)
            _ = win.EnableWindow(self.start_button, @intFromBool(available));
        if (self.save_defaults != null and (win.IsWindowEnabled(self.save_defaults) != 0) != available)
            _ = win.EnableWindow(self.save_defaults, @intFromBool(available));
        if (self.insert_button != null and (win.IsWindowEnabled(self.insert_button) != 0) != can_insert)
            _ = win.EnableWindow(self.insert_button, @intFromBool(can_insert));
    }

    fn restoreInteraction(self: *Palette, refreshing: bool) void {
        self.refreshing = refreshing;
        if (!refreshing) self.updateCommandButtons();
    }

    pub fn flushSearch(self: *Palette) void {
        if (self.searchDue() != null) self.refreshItems();
    }

    fn cancelSearch(self: *Palette) bool {
        const had_pending = self.searchDue() != null;
        if (had_pending) self.search_state = .idle;
        if (self.window != null) _ = win.KillTimer(self.window, search_timer);
        return had_pending;
    }

    fn suspendSearch(self: *Palette) void {
        if (self.cancelSearch()) self.saved_refresh_pending = true;
    }

    fn queueSearch(self: *Palette) void {
        self.inputFailure("");
        self.rendered_items_sig = null;
        if (self.refreshing) {
            self.items_pending = true;
            return;
        }
        const profile = self.inputProfile();
        const shared_len = if (self.source_snapshot) |snap| snap.sharedItems().len() else self.data.shared_items.len;
        const profile_len = if (profile) |value|
            (if (self.source_snapshot) |snap| (snap.itemsFor(value.id) catch storage.ScopeItems.empty).len() else value.items.len)
        else
            0;
        const count = shared_len + profile_len;
        if (count <= 200) {
            self.refreshItems();
            return;
        }
        self.search_state = .{ .debouncing = win.GetTickCount64() + search_debounce_ms };
        _ = win.EnableWindow(self.insert_button, 0);
        self.setSearchHintText("検索を更新しています…");
        if (win.SetTimer(self.window, search_timer, search_debounce_ms, null) == 0) self.refreshItems();
    }

    pub fn searchTimer(self: *Palette, now: u64, visible: bool) void {
        const due = self.searchDue() orelse return;
        if (!visible) {
            self.suspendSearch();
        } else if (now >= due) {
            self.refreshItems();
        } else {
            const remaining: u32 = @intCast(@min(@max(@as(u64, 1), due - now), std.math.maxInt(u32)));
            if (self.window == null or win.SetTimer(self.window, search_timer, remaining, null) == 0) self.refreshItems();
        }
    }

    fn settleSearchForAction(self: *Palette) bool {
        if (self.searchDue() == null) return false;
        self.refreshItems();
        self.search_state = if (!self.refresh_failed and self.count != 0) .retry_needed else .idle;
        self.showSearchHint();
        return true;
    }

    pub fn resetSearch(self: *Palette) void {
        if (self.window == null) {
            self.search_state = .idle;
            if (self.selected_id) |id| allocator.free(id);
            self.selected_id = null;
            self.selection_intent = .automatic;
            self.rendered_items_sig = null;
            return;
        }
        self.inputFailure("");
        _ = self.cancelSearch();
        // Import can release the previous library before publishing the new one.
        {
            self.resetting_search = true;
            defer self.resetting_search = false;
            self.updateCommandButtons();
            _ = win.SetWindowTextW(self.search, windows.wide(""));
        }
        if (self.selected_id) |id| allocator.free(id);
        self.selected_id = null;
        self.selection_intent = .automatic;
        self.rendered_items_sig = null;
        self.updateCommandButtons();
    }

    pub fn selectedRow(self: *Palette) ?Row {
        if (self.refreshing or self.commandsSuspended()) return null;
        self.flushSearch();
        if (self.refresh_failed) return null;
        const index = self.selectedIndex() orelse return null;
        return self.rows[index];
    }

    fn selectedIndex(self: *const Palette) ?usize {
        if (self.list == null or self.saved_refresh_pending) return null;
        const revision = self.items_revision;
        const count = win.SendMessageW(self.list, windows.LVM_GETITEMCOUNT, 0, 0);
        const index = virtual_list.selectedIndex(self.list) orelse return null;
        if (self.items_pending or self.items_revision != revision or count < 0 or @as(usize, @intCast(count)) != self.count or
            index >= self.count) return null;
        return index;
    }

    pub fn setSelectedIndex(self: *Palette, index: ?usize) void {
        virtual_list.setSingleSelection(self.list, index, false);
    }

    pub fn scrollToTopIndex(self: *Palette, top: usize) void {
        if (self.count == 0) return;
        const target = @min(top, self.count - 1);
        const current = win.SendMessageW(self.list, windows.LVM_GETTOPINDEX, 0, 0);
        if (current < 0 or @as(usize, @intCast(current)) == target) return;
        var rect: win.RECT = undefined;
        rect.left = windows.LVIR_BOUNDS;
        const row_h: i32 = if (win.SendMessageW(self.list, windows.LVM_GETITEMRECT, 0, @bitCast(@intFromPtr(&rect))) != 0)
            rect.bottom - rect.top
        else
            @intCast((win.SendMessageW(self.list, windows.LVM_GETITEMSPACING, 1, 0) >> 16) & 0xffff);
        if (row_h <= 0) return;
        const delta: i32 = (@as(i32, @intCast(target)) - @as(i32, @intCast(current))) * row_h;
        _ = win.SendMessageW(self.list, windows.LVM_SCROLL, 0, delta);
    }

    fn syncListColumnWidth(self: *Palette) void {
        if (self.list == null) return;
        var list_rect: win.RECT = undefined;
        if (win.GetClientRect(self.list, &list_rect) == 0) return;
        const full_px = list_rect.right - list_rect.left;
        if (full_px > 0 and full_px != self.last_list_width) {
            self.last_list_width = full_px;
            _ = win.SendMessageW(self.list, windows.LVM_SETCOLUMNWIDTH, 0, full_px);
        }
    }

    fn reactionCommand(self: Palette, save_defaults: bool) void {
        if (!self.commandsAvailable()) return;
        const kind = win.SendMessageW(self.reaction_kind, win.CB_GETCURSEL, 0, 0);
        const count = win.SendMessageW(self.reaction_count, win.CB_GETCURSEL, 0, 0);
        const interval = win.SendMessageW(self.reaction_interval, win.CB_GETCURSEL, 0, 0);
        if (kind < 0 or kind >= 6 or count < 0 or count >= reaction_counts.len or interval < 0 or interval >= reaction_intervals.len) return;
        if (self.host_sink) |sink| {
            sink.paletteReaction(.{
                .kind = @intCast(kind + 1),
                .count = reaction_counts[@intCast(count)],
                .interval = reaction_intervals[@intCast(interval)],
            }, save_defaults);
        }
    }

    pub fn refreshItems(self: *Palette) void {
        if (self.list == null or self.saved_refresh_pending) return;
        self.items_pending = true;
        if (self.items_refreshing) return;
        const refreshing = self.refreshing;
        self.refreshing = true;
        self.items_refreshing = true;
        // Keep operation buttons disabled across reentrant ListView messages (LVM_SETITEMCOUNT).
        self.applyCommandButtonStates(false, false);
        var last_selection: ?usize = null;
        var computed_selection = false;
        defer {
            self.items_refreshing = false;
            self.refreshing = refreshing;
            if (!refreshing) {
                const available = self.commandsAvailable();
                const sel = if (computed_selection and !self.refresh_failed and !self.saved_refresh_pending)
                    last_selection
                else
                    self.selectedIndex();
                self.applyCommandButtonStates(available, available and !self.refresh_failed and self.searchDue() == null and sel != null);
            }
        }
        var position = self.captureListPosition();
        defer position.deinit();
        while (self.items_pending and !self.saved_refresh_pending) {
            self.items_pending = false;
            if (self.refreshItemsPass(&position)) |sel| {
                last_selection = sel;
                computed_selection = true;
            } else {
                computed_selection = false;
            }
        }
    }

    pub fn changeSort(self: *Palette) void {
        const selected = win.SendMessageW(self.sort_selector, win.CB_GETCURSEL, 0, 0);
        if (selected < 0 or selected >= std.meta.tags(SortOrder).len) return;
        const order: SortOrder = @enumFromInt(selected);
        if (order == self.sort_order) return;
        self.sort_order = order;
        if (self.refreshing) {
            self.items_pending = true;
        } else self.refreshItems();
    }

    fn captureListPosition(self: *const Palette) ListPosition {
        const store = self.rows_storage orelse return .{};
        const current = win.SendMessageW(self.list, windows.LVM_GETTOPINDEX, 0, 0);
        if (current < 0) return .{};
        const top: usize = @intCast(current);
        const count = win.SendMessageW(self.list, windows.LVM_GETITEMCOUNT, 0, 0);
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
        const fallback = @min(position.top, self.count - 1);
        const top = if (position.slice()) |id| store.findPublishedId(id) orelse fallback else fallback;
        self.scrollToTopIndex(top);
    }

    fn refreshItemsPass(self: *Palette, position: *const ListPosition) ??usize {
        _ = self.cancelSearch();
        const store = self.ensureRowsStorage() catch {
            self.failItemRefresh();
            return null;
        };
        var query_stack = std.heap.stackFallback(512, allocator);
        const query_alloc = query_stack.get();
        const raw_query = windows.text(self.search, query_alloc) catch {
            self.failItemRefresh();
            return null;
        };
        defer query_alloc.free(raw_query);
        if (self.items_pending) return null;
        const query = std.mem.trim(u8, raw_query, " \t");
        const profile = self.inputProfile();
        const profile_name = if (profile) |value| value.name else "";
        store.query_cache.reset(query);
        const staging = store.nextStagingBuf();
        var next_count: usize = 0;
        const profile_items: storage.ScopeItems = if (profile) |value|
            (if (self.source_snapshot) |snap| snap.itemsFor(value.id) catch .{ .flat = value.items } else .{ .flat = value.items })
        else
            .empty;
        const shared_items: storage.ScopeItems = if (self.source_snapshot) |snap| snap.sharedItems() else .{ .flat = self.data.shared_items };
        const profile_truncated = if (profile) |value| results.ItemRows.collectPreparedInto(staging.buf, &next_count, profile_items, value.id, &store.query_cache) else false;
        const profile_count = next_count;
        const truncated = profile_truncated or results.ItemRows.collectPreparedInto(staging.buf, &next_count, shared_items, "", &store.query_cache);
        const shortcut_hash = store.shortcut_labels.sync(&self.data.preferences);
        if (self.sort_order == .scope_asc) {
            // Staging is already partitioned into [0..profile_count] (profile_name) and [profile_count..next_count] ("共通").
            if (profile_count > 0 and profile_count < next_count and std.ascii.orderIgnoreCase("共通", profile_name) == .lt) {
                std.mem.rotate(Row, staging.buf[0..next_count], profile_count);
            }
        } else if (self.sort_order != .saved) {
            const context: SortContext = .{ .order = self.sort_order, .labels = &store.shortcut_labels };
            std.mem.sort(Row, staging.buf[0..next_count], context, SortContext.lessThan);
        }
        var next_lease: ?storage.Snapshot.LibraryLease = null;
        errdefer if (next_lease) |lease| lease.release();
        if (self.source_snapshot) |snap| {
            next_lease = snap.retainLibrary() catch {
                self.failItemRefresh();
                return null;
            };
        }
        const prev_count = self.count;
        const count_unchanged = prev_count == next_count and next_count > 0;
        if (!count_unchanged) _ = win.SendMessageW(self.list, win.WM_SETREDRAW, 0, 0);
        defer if (!count_unchanged) {
            _ = win.SendMessageW(self.list, win.WM_SETREDRAW, 1, 0);
            _ = win.InvalidateRect(self.list, null, 0);
        };
        if (self.items_pending) {
            if (next_lease) |lease| lease.release();
            return null;
        }
        if (!virtual_list.syncItemCount(self.list, next_count, true)) {
            if (next_lease) |lease| lease.release();
            self.failItemRefresh();
            return null;
        }
        if (self.items_pending) {
            if (next_lease) |lease| lease.release();
            return null;
        }
        // Keep the published identities until the corresponding native virtual count is accepted.
        if (self.published_lease) |old_lease| old_lease.release();
        self.published_lease = next_lease;
        self.rows = store.publish(staging.idx, next_count, profile_name);
        self.count = next_count;
        self.items_revision +%= 1;
        self.refresh_failed = self.scope_refresh_failed;
        self.rendered_items_sig = if (self.refresh_failed) null else if (self.current_snapshot_version) |version| ItemsSignature.compute(version, profile, shortcut_hash, self.sort_order) else null;
        self.search_state = .idle;
        self.search_guidance = if (truncated)
            "先頭500件のみ表示しています。検索で絞り込めます。\r\nダブルクリックまたは Enter でチャット欄へ入力します。"
        else if (self.count > 0)
            "ダブルクリックまたは Enter で入力欄へ挿入します（送信は YouTube 側で行います）。"
        else if (query.len != 0)
            "条件に一致する弾幕がありません。検索語を変えるか「弾幕を管理…」から追加してください。"
        else
            "登録済みの弾幕がありません。「弾幕を管理…」から追加できます。";
        if (self.items_pending) return null;
        const retained = if (self.selected_id) |id| for (self.rows[0..self.count], 0..) |row, n| {
            if (std.mem.eql(u8, row.item.id, id)) break n;
        } else null else null;
        if (self.selection_intent == .explicit and retained == null) self.selection_intent = .reselect;
        const selection: ?usize = if (self.count > 0)
            retained orelse if (self.selection_intent == .reselect) null else 0
        else
            null;
        self.setSelectedIndex(selection);
        if (!self.items_pending) {
            if (retained != null) {
                self.restoreListPosition(position);
            } else if (selection) |idx| {
                _ = win.SendMessageW(self.list, windows.LVM_ENSUREVISIBLE, idx, 0);
            }
        }
        if (count_unchanged) virtual_list.redrawVisible(self.list, self.count);
        self.syncListColumnWidth();
        self.showSelectionFor(selection);
        return selection;
    }

    fn failItemRefresh(self: *Palette) void {
        if (self.items_pending) return;
        self.refresh_failed = true;
        self.rendered_items_sig = null;
        self.count = 0;
        self.items_revision +%= 1;
        _ = virtual_list.syncItemCount(self.list, 0, false);
        self.search_state = .idle;
        self.search_guidance = "弾幕一覧を更新できませんでした。検索し直してください。";
        self.showSelection();
    }

    fn provideText(self: *Palette, display: *windows.NMLVDISPINFOW) void {
        const view = &display.item;
        if (view.mask & windows.LVIF_TEXT == 0 or view.pszText == null or view.cchTextMax <= 0) return;
        const buffer: []u16 = view.pszText[0..@intCast(view.cchTextMax)];
        buffer[0] = 0;
        const store = self.rows_storage orelse return;
        if (self.saved_refresh_pending or self.refresh_failed or view.iItem < 0 or view.iItem >= self.count) return;
        const row = self.rows[@intCast(view.iItem)];
        var pos: usize = 0;
        if (row.profile_id.len == 0) {
            windows.appendWide(buffer, &pos, windows.wide("共通　"));
        } else {
            if (store.published_profile_name_wide_ok) {
                windows.appendWide(buffer, &pos, store.published_profile_name_w[0..store.published_profile_name_w_len]);
            } else {
                windows.appendText(buffer, &pos, store.published_profile_name);
            }
            windows.appendWide(buffer, &pos, windows.wide("　"));
        }
        windows.appendText(buffer, &pos, row.item.name);
        const suffix = store.shortcut_labels.suffixWideForRow(row);
        if (suffix.len > 0) windows.appendWide(buffer, &pos, suffix);
        buffer[pos] = 0;
    }

    fn findRow(self: *Palette, find: *const windows.NMLVFINDITEMW) win.LRESULT {
        if (self.saved_refresh_pending or self.refresh_failed) return -1;
        return virtual_list.findItem(find, self.count, self, struct {
            fn name(palette: *Palette, index: usize) []const u8 {
                return palette.rows[index].item.name;
            }
        }.name);
    }

    fn notify(self: *Palette, header: *const win.NMHDR) win.LRESULT {
        if (header.hwndFrom != self.list) return 0;
        switch (@as(i32, @bitCast(header.code))) {
            windows.lvn_getdispinfo_w => self.provideText(@ptrCast(@constCast(header))),
            windows.lvn_odfinditem_w => return self.findRow(@ptrCast(header)),
            windows.lvn_itemchanged => {
                if (self.commandsSuspended() or self.refreshing) return 0;
                const item_change: *const windows.NMLISTVIEW = @ptrCast(@alignCast(header));
                if ((item_change.uChanged & windows.LVIF_STATE) != 0 and
                    ((item_change.uOldState ^ item_change.uNewState) & windows.LVIS_SELECTED) != 0)
                {
                    self.selectionChanged();
                }
            },
            windows.nm_click => {
                if (self.commandsSuspended() or self.refreshing) return 0;
                if (self.searchDue() == null and self.selectedIndex() != null) self.selection_intent = .explicit;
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
        if (self.items_pending) return;
        self.showSelectionFor(self.selectedIndex());
    }

    fn showSelectionFor(self: *Palette, selected: ?usize) void {
        if (self.items_pending) return;
        const item = if (selected) |index| self.rows[index].item else null;
        const preview_text = if (item) |value| value.text else "";
        if (self.rows_storage) |store| _ = store.last_preview.set(&store.last_preview_buf, self.preview, preview_text) else windows.setText(self.preview, preview_text);
        if (self.items_pending) return;
        self.showSearchHint();
        if (self.items_pending) return;
        if (item) |value| {
            if (self.selected_id) |cur| {
                if (std.mem.eql(u8, cur, value.id)) return;
                allocator.free(cur);
            }
            self.selected_id = allocator.dupe(u8, value.id) catch null;
        } else if (self.selected_id) |cur| {
            allocator.free(cur);
            self.selected_id = null;
        }
    }

    fn setSearchHintText(self: *Palette, text: []const u8) void {
        if (self.rows_storage) |store| _ = store.last_search_hint.set(&store.last_search_hint_buf, self.search_hint, text) else windows.setText(self.search_hint, text);
    }

    fn showSearchHint(self: *Palette) void {
        if (self.searchDue() != null) return;
        const action = if (!self.refresh_failed and self.count != 0 and self.selection_intent == .reselect)
            "弾幕を選び直してください。"
        else if (self.search_state == .retry_needed)
            "選択を確認し、もう一度操作してください。"
        else
            return self.setSearchHintText(self.search_guidance);
        var message: [512]u8 = undefined;
        self.setSearchHintText(windows.fmtTruncate(&message, "{s}\r\n{s}", .{ action, self.search_guidance }));
    }

    pub fn selectionChanged(self: *Palette) void {
        if (self.refreshing) return;
        const selected = self.selectedIndex();
        if (self.searchDue() == null and selected != null) self.selection_intent = .explicit;
        self.refreshing = true;
        self.showSelectionFor(selected);
        self.refreshing = false;
        const available = self.commandsAvailable();
        self.applyCommandButtonStates(available, available and !self.refresh_failed and self.searchDue() == null and selected != null);
        if (self.items_pending) self.refreshItems();
    }

    pub fn insert(self: *Palette) void {
        if (!self.commandsAvailable() or self.settleSearchForAction() or self.refresh_failed) return;
        const index = self.selectedIndex() orelse return;
        if (self.commandsAvailable() and !self.refresh_failed and !self.settleSearchForAction()) {
            if (self.host_sink) |sink| sink.paletteInsert(index);
        }
    }

    pub fn resize(self: *Palette) void {
        if (self.search_hint == null) return;
        self.shell.arrangeWithCapacity(self.window, 32, self, placeControlsErased);
        self.syncListColumnWidth();
    }

    fn measureNormalHeightErased(ctx: *anyopaque) i32 {
        return @as(*Palette, @ptrCast(@alignCast(ctx))).layoutPass(compact_width, 0, false);
    }

    fn measureCompactHeightErased(ctx: *anyopaque) i32 {
        return @as(*Palette, @ptrCast(@alignCast(ctx))).layoutPass(minimum_width, 0, false);
    }

    fn placeControlsErased(ctx: *anyopaque) void {
        const self: *Palette = @ptrCast(@alignCast(ctx));
        const flags: u8 = (@as(u8, @intFromBool(self.input_banner.isVisible()))) |
            (@as(u8, @intFromBool(self.reaction_banner.isVisible())) << 1) |
            (@as(u8, @intFromBool(self.settings_banner.isVisible())) << 2);
        const heights = self.shell.cachedMinHeightDual(flags, self, measureNormalHeightErased, measureCompactHeightErased);
        const content = self.shell.viewport.layout(self.window, self.shell.dpi, .{ .width = minimum_width, .height = heights.min_h }, .{ .below_width = compact_width, .minimum_height = heights.compact_min_h }) orelse return;
        _ = self.layoutPass(self.shell.dpi.fittingUnits(content.width), self.shell.dpi.fittingUnits(content.height), true);
    }

    fn placeRect(self: *Palette, hwnd: win.HWND, rect: layout_ui.Rect) void {
        self.shell.placeRect(hwnd, rect);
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
        var stack = if (apply) layout_ui.VStack.init(area, Space.xs) else layout_ui.VStack.measure(area.width, Space.xs);

        // Top bar: mode + profile + support
        {
            var top_row = layout_ui.HStack.init(stack.row(m.button), Space.sm);
            const mode_rect = layout_ui.comboDropdown(top_row.fixed(136).withHeight(m.combo), 160);
            const support_rect = top_row.fixedRight(110);
            const profile_rect = layout_ui.comboDropdown(top_row.fill().withHeight(m.combo), 216);
            if (apply) {
                self.placeRect(self.mode, mode_rect);
                self.placeRect(self.support_button, support_rect);
                self.placeRect(self.profile, profile_rect);
            }
        }

        // Context + channel link & optional input notice
        {
            var context_row = layout_ui.HStack.init(stack.row(m.button), Space.sm);
            const link_rect = context_row.fixedRight(124);
            const context_rect = context_row.fill().withHeight(m.caption);
            if (apply) {
                self.placeRect(self.link_button, link_rect);
                self.placeRect(self.input_context, context_rect);
            }
        }
        if (stack.optionalRow(self.input_banner.isVisible(), input_notice_h)) |notice_rect| {
            if (apply) self.placeRect(self.input_notice, notice_rect);
        }

        stack.spacer(Space.xs);
        // Search section (full-width search input)
        {
            const label_rect = stack.row(m.label);
            const search_rect = stack.row(m.input);
            const hint_rect = stack.row(search_hint_h);
            if (apply) {
                self.placeRect(self.search_label, label_rect);
                self.placeRect(self.search, search_rect);
                self.placeRect(self.search_hint, hint_rect);
            }
        }

        // Sort bar
        {
            var sort_bar = layout_ui.HStack.init(stack.row(m.combo), Space.sm);
            const label_rect = sort_bar.fixed(74);
            const selector_rect = layout_ui.comboDropdown(sort_bar.fixed(160), 140);
            if (apply) {
                self.placeRect(self.sort_label, label_rect);
                self.placeRect(self.sort_selector, selector_rect);
            }
        }

        // Bottom-anchored sections (built bottom-up so the list fills remaining height with zero manual summation)
        if (stack.optionalBottomRow(self.settings_banner.isVisible(), notice_slot_h)) |rect| {
            if (apply) self.placeRect(self.settings_notice, rect);
        }
        if (stack.optionalBottomRow(self.reaction_banner.isVisible(), notice_slot_h)) |rect| {
            if (apply) self.placeRect(self.reaction_notice, rect);
        }
        {
            const msg_rect = stack.bottomRow(notice_slot_h);
            if (apply) self.placeRect(self.message, msg_rect);
        }
        stack.bottomSpacer(Space.xs);

        // Reaction section (bottom-up)
        if (compact) {
            var defaults_row = layout_ui.HStack.init(stack.bottomRow(m.button), Space.sm);
            const save_rect = defaults_row.fixed(116);
            const load_rect = defaults_row.fixed(104);
            if (apply) {
                self.placeRect(self.save_defaults, save_rect);
                self.placeRect(self.load_defaults, load_rect);
            }
        }
        {
            var btn_row = layout_ui.HStack.init(stack.bottomRow(m.button), Space.sm);
            const start_rect = btn_row.fixed(184);
            const stop_rect = btn_row.fixed(58);
            if (apply) {
                self.placeRect(self.start_button, start_rect);
                self.placeRect(self.stop_button, stop_rect);
            }
            if (!compact) {
                const save_rect = btn_row.fixed(116);
                const load_rect = btn_row.fixed(104);
                if (apply) {
                    self.placeRect(self.save_defaults, save_rect);
                    self.placeRect(self.load_defaults, load_rect);
                }
            }
        }
        {
            const hint_rect = stack.bottomRow(m.caption);
            if (apply) self.placeRect(self.interval_hint, hint_rect);
        }
        {
            var rx_row = layout_ui.HStack.init(stack.bottomRow(m.combo), Space.sm);
            const kind_width: i32 = if (compact) 124 else 142;
            const count_width: i32 = if (compact) 76 else 100;
            const interval_width: i32 = if (compact) 104 else 112;
            const kind_rect = layout_ui.comboDropdown(rx_row.fixed(kind_width), 184);
            const count_rect = layout_ui.comboDropdown(rx_row.fixed(count_width), 164);
            const interval_rect = layout_ui.comboDropdown(rx_row.fixed(interval_width), 208);
            if (apply) {
                self.placeRect(self.reaction_kind, kind_rect);
                self.placeRect(self.reaction_count, count_rect);
                self.placeRect(self.reaction_interval, interval_rect);
            }
        }
        {
            const reg_rect = stack.bottomRow(m.caption);
            if (apply) self.placeRect(self.reaction_registration, reg_rect);
        }
        {
            var rx_head_row = layout_ui.HStack.init(stack.bottomRow(m.button), Space.sm);
            const menu_rect = rx_head_row.fixedRight(132);
            const heading_rect = rx_head_row.fill().withHeight(m.heading);
            if (apply) {
                self.placeRect(self.reaction_menu_button, menu_rect);
                self.placeRect(self.reaction_heading, heading_rect);
            }
        }
        stack.bottomSpacer(Space.sm);

        // Preview & primary actions (bottom-up)
        {
            var action_row = layout_ui.HStack.init(stack.bottomRow(m.button), Space.sm);
            const insert_rect = action_row.fixed(176);
            const manage_rect = action_row.fixed(124);
            if (apply) {
                self.placeRect(self.insert_button, insert_rect);
                self.placeRect(self.manage_button, manage_rect);
            }
        }
        stack.bottomSpacer(Space.xs);
        {
            const preview_rect = stack.bottomRow(preview_h);
            const preview_label_rect = stack.bottomRow(m.label);
            if (apply) {
                self.placeRect(self.preview, preview_rect);
                self.placeRect(self.preview_label, preview_label_rect);
            }
        }

        // Flexible item list fills remaining middle space
        const list_rect = stack.fill(28);
        if (apply) self.placeRect(self.list, list_rect);
        return stack.requiredHeight(Space.md);
    }

    fn ctlColorErased(ctx: *anyopaque, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) ?win.LRESULT {
        const self: *Palette = @ptrCast(@alignCast(ctx));
        const alerts: [2]win.HWND = .{ self.input_notice, self.settings_notice };
        return windows.handleCtlColorRoles(message, wparam, lparam, .{
            .muted = &.{
                self.input_context,
                self.reaction_registration,
                self.search_hint,
                self.interval_hint,
                self.message,
                self.reaction_notice,
                self.settings_notice,
            },
            .alert = if (self.settings_banner.isAlert()) alerts[0..2] else alerts[0..1],
            .field = &.{self.preview},
        });
    }

    fn onNestedLoopErased(ctx: *anyopaque, entering: bool, is_menu: bool) void {
        const self: *Palette = @ptrCast(@alignCast(ctx));
        if (self.host_sink) |sink| sink.paletteNestedLoop(entering, is_menu);
    }

    fn onDestroyErased(ctx: *anyopaque, hwnd: win.HWND) void {
        const self: *Palette = @ptrCast(@alignCast(ctx));
        if (self.window == hwnd) {
            self.window = null;
            self.close();
        }
    }

    const window_hooks: window_shell.WindowHooks = .{
        .ctlColor = ctlColorErased,
        .applyFonts = applyFontsErased,
        .resize = resizeErased,
        .onNestedLoop = onNestedLoopErased,
        .onDestroy = onDestroyErased,
    };
};

fn addWideText(hwnd: win.HWND, message: win.UINT, value: [:0]const u16) bool {
    return win.SendMessageW(hwnd, message, 0, @bitCast(@intFromPtr(value.ptr))) >= 0;
}

fn handle(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) callconv(.winapi) win.LRESULT {
    const palette = windows.bindWindow(Palette, hwnd, message, lparam) orelse
        return WindowShell.handleUnboundWindow(hwnd, message, wparam, lparam, true);
    if (palette.shell.handleCommon(hwnd, message, wparam, lparam, true, palette, &Palette.window_hooks)) |result| return result;
    switch (message) {
        win.DM_GETDEFID => return windows.defaultButtonResult(@intFromEnum(Id.insert)),
        win.WM_CLOSE => {
            palette.suspendSearch();
            palette.settingsStatus("");
            _ = win.ShowWindow(hwnd, win.SW_HIDE);
        },
        win.WM_SHOWWINDOW => if (wparam == 0) {
            palette.suspendSearch();
        } else {
            palette.was_presented = true;
            if (palette.saved_refresh_pending) {
                if (palette.source_snapshot) |snap| {
                    palette.refreshSnapshot(snap);
                } else {
                    palette.refreshWithVersion(palette.data, palette.current_snapshot_version);
                }
            }
        },
        win.WM_TIMER => if (wparam == search_timer) palette.searchTimer(win.GetTickCount64(), win.IsWindowVisible(hwnd) != 0),
        win.WM_NOTIFY => return palette.notify(@ptrFromInt(@as(usize, @bitCast(lparam)))),
        win.WM_COMMAND => {
            if (palette.commandsSuspended()) return 0;
            const control_id = std.meta.intToEnum(Id, windows.low(wparam)) catch return 0;
            const code = windows.high(wparam);
            switch (control_id) {
                .search => if (code == win.EN_CHANGE and !palette.resetting_search) palette.queueSearch(),
                .sort => if (code == win.CBN_SELCHANGE) palette.changeSort(),
                .insert => if (code == win.BN_CLICKED) palette.insert(),
                .stop => if (code == win.BN_CLICKED) {
                    if (palette.host_sink) |sink| sink.paletteStop();
                },
                .manage => if (code == win.BN_CLICKED and !palette.refreshing and !palette.settleSearchForAction()) {
                    if (palette.host_sink) |sink| sink.paletteManage();
                },
                .link => if (code == win.BN_CLICKED) {
                    if (palette.host_sink) |sink| sink.paletteLink();
                },
                .support => if (code == win.BN_CLICKED) {
                    if (palette.host_sink) |sink| sink.paletteSupport(palette.support_button);
                },
                .reaction_menu => if (code == win.BN_CLICKED) {
                    if (palette.host_sink) |sink| sink.paletteReactionMenu(palette.reaction_menu_button);
                },
                .auto_mode => if (code == win.CBN_SELCHANGE) {
                    const mode_idx = @max(0, win.SendMessageW(palette.mode, win.CB_GETCURSEL, 0, 0));
                    if (palette.host_sink) |sink| sink.paletteMode(mode_idx == 0);
                },
                .profile => if (code == win.CBN_SELCHANGE and !palette.refreshing) {
                    const profile_idx = win.SendMessageW(palette.profile, win.CB_GETCURSEL, 0, 0);
                    if (profile_idx >= 0) {
                        if (palette.host_sink) |sink| sink.paletteProfile(@intCast(profile_idx));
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
                .load_defaults => if (code == win.BN_CLICKED) palette.loadReactionDefaults(palette.data.preferences),
                .list => {},
            }
        },
        else => return win.DefWindowProcW(hwnd, message, wparam, lparam),
    }
    return 0;
}
