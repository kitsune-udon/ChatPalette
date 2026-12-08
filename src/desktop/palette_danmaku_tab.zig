//! Palette-integrated Danmaku tab: profile/mode bar, debounced search, scope & sort filters,
//! virtual owner-draw card ListView, preview pane, and item action controls.
const std = @import("std");
const domain = @import("domain");
const storage = @import("storage");
const windows = @import("desktop_win");
const desktop_core = @import("desktop_core");
const layout_ui = desktop_core.layout;
const ui_tokens = desktop_core.ui_tokens;
const ui_state = desktop_core.ui_state;
const danmaku_view = desktop_core.danmaku_view;
const viewport = @import("viewport.zig");
const model = @import("palette_model.zig");
const card_renderer = @import("palette_card_renderer.zig");
const list_interaction = @import("palette_list_interaction.zig");
const host_bridge = @import("host_bridge.zig");
const window_shell = @import("window_shell.zig");
const ui_contract = @import("ui_contract");
const win = windows.api;
const allocator = windows.heap;

const Id = ui_contract.PaletteId;
const Tokens = ui_tokens.PaletteTokens;
pub const Row = model.Row;
pub const SortOrder = model.SortOrder;
pub const ScopeFilter = model.ScopeFilter;
const ListPosition = model.ListPosition;
const ShortcutLabels = model.ShortcutLabels;
const SortContext = model.SortContext;
const ItemsSignature = model.ItemsSignature;
const PaletteRows = model.PaletteRows;

const mode_labels_w = [_][:0]const u16{
    windows.wide("配信者を自動判別"),
    windows.wide("配信者を手動選択"),
};

pub const DanmakuEvent = union(enum) {
    clear_operation_error,
    refresh_succeeded,
    insert_requested,
    context_menu_requested,
    reconcile_ui,
    request_layout,
};

pub const DanmakuHost = struct {
    port: host_bridge.EventPort(DanmakuEvent),
    is_suspended: *const fn (*anyopaque) bool,

    pub fn isSuspended(self: DanmakuHost) bool {
        return self.is_suspended(self.port.ctx);
    }

    pub fn send(self: DanmakuHost, event: DanmakuEvent) void {
        self.port.send(event);
    }
};

pub const RefreshState = struct {
    flags: danmaku_view.RefreshFlags = .{},
    items_coalescer: window_shell.RefreshCoalescer = .{},
};

pub const DanmakuTab = struct {
    pub const search_debounce_timer_id: win.UINT_PTR = 1;
    const search_debounce_ms: win.UINT = 40;
    pub const role_entry_count = 4;

    parent: win.HWND = null,
    dpi: windows.Dpi = .{},
    host: ?DanmakuHost = null,

    mode: win.HWND = null,
    profile: win.HWND = null,
    profile_menu_button: win.HWND = null,
    input_context: win.HWND = null,
    count_label: win.HWND = null,
    search: win.HWND = null,
    clear_search_button: win.HWND = null,
    scope_filter_selector: win.HWND = null,
    sort_selector: win.HWND = null,
    add_item_button: win.HWND = null,
    search_hint: win.HWND = null,
    search_hint_visible: bool = false,
    search_guidance: []const u8 = "",
    rows_truncated: bool = false,
    list: win.HWND = null,
    preview_label: win.HWND = null,
    preview: win.HWND = null,
    insert_button: win.HWND = null,
    edit_item_button: win.HWND = null,
    assign_item_button: win.HWND = null,
    item_menu_button: win.HWND = null,

    profile_choices: model.ProfileChoices = .{},
    source_snapshot: ?*storage.Snapshot = null,
    rows_storage: ?*PaletteRows = null,
    rows: []const Row = &.{},
    published_profile_name: []const u8 = "",
    last_preview: windows.CachedText = .{},
    last_input_context: windows.CachedText = .{},
    last_count_label: windows.CachedText = .{},
    last_search_hint: windows.CachedText = .{},
    last_list_width: i32 = 0,
    last_card_dpi: u32 = 0,
    last_card_line_height: i32 = 0,
    items_revision: u64 = 0,
    rendered_items_sig: ?ItemsSignature = null,
    selected_id: std.ArrayListUnmanaged(u8) = .empty,
    selection_intent: danmaku_view.SelectionIntent = .automatic,
    sort_order: SortOrder = .saved,
    scope_filter: ScopeFilter = .all,
    refresh_state: RefreshState = .{},
    quick_insert_enabled: bool = false,
    interaction: list_interaction.ListInteraction = .{},
    search_debounce_pending: bool = false,
    /// Value-owned active profile ID so snapshot swaps while hidden never dangle.
    active_profile_buf: [domain.text.max_id_bytes]u8 = undefined,
    active_profile_len: usize = 0,

    fn send(self: *const DanmakuTab, event: DanmakuEvent) void {
        if (self.host) |h| h.send(event);
    }

    fn isSuspended(self: *const DanmakuTab) bool {
        if (self.refresh_state.flags.saved_pending) return true;
        return if (self.host) |h| h.isSuspended() else false;
    }

    pub fn setActiveProfileId(self: *DanmakuTab, id: []const u8) void {
        if (id.len == 0 or id.len > self.active_profile_buf.len) {
            self.active_profile_len = 0;
            return;
        }
        @memmove(self.active_profile_buf[0..id.len], id);
        self.active_profile_len = id.len;
    }

    pub fn activeProfileId(self: *const DanmakuTab) []const u8 {
        return self.active_profile_buf[0..self.active_profile_len];
    }

    pub fn currentData(self: *const DanmakuTab) storage.Data {
        return if (self.source_snapshot) |snap| snap.data else .{};
    }

    pub fn inputProfile(self: *const DanmakuTab) ?*const storage.Profile {
        return self.currentData().findProfile(self.activeProfileId());
    }

    pub fn ensureRowsStorage(self: *DanmakuTab) !*PaletteRows {
        if (self.rows_storage) |store| return store;
        const store = try PaletteRows.create();
        self.rows_storage = store;
        return store;
    }

    pub fn create(self: *DanmakuTab, parent: win.HWND, dpi: windows.Dpi, host: DanmakuHost) !void {
        _ = try self.ensureRowsStorage();
        self.parent = parent;
        self.dpi = dpi;
        self.host = host;

        self.mode = try viewport.createControl(parent, "COMBOBOX", "", win.CBS_DROPDOWNLIST | win.WS_TABSTOP, Id.auto_mode);
        self.profile = try viewport.createControl(parent, "COMBOBOX", "", win.CBS_DROPDOWNLIST | win.WS_TABSTOP | win.WS_VSCROLL, Id.profile);
        self.profile_menu_button = try viewport.createControl(parent, "BUTTON", ui_contract.ui_labels.profile_menu_button, win.WS_TABSTOP, Id.profile_menu);
        self.input_context = try viewport.createControl(parent, "STATIC", "", win.SS_NOPREFIX, null);
        self.count_label = try viewport.createControl(parent, "STATIC", "0 件", win.SS_NOPREFIX, null);
        for (mode_labels_w) |label|
            if (!windows.addComboWide(self.mode, label)) return error.CreatePaletteControl;
        self.search = try viewport.createControl(parent, "EDIT", "", win.ES_AUTOHSCROLL | win.WS_TABSTOP | win.WS_BORDER, Id.search);
        _ = win.SendMessageW(self.search, win.EM_SETCUEBANNER, 1, @bitCast(@intFromPtr(windows.wide("弾幕を検索（名前・本文）").ptr)));
        self.clear_search_button = try viewport.createControl(parent, "BUTTON", "×", win.WS_TABSTOP | win.WS_DISABLED, Id.clear_search);
        self.scope_filter_selector = try viewport.createControl(parent, "COMBOBOX", "", win.CBS_DROPDOWNLIST | win.WS_TABSTOP, Id.scope_filter);
        for (std.meta.tags(ScopeFilter)) |filter|
            if (!windows.addComboWide(self.scope_filter_selector, filter.wideLabel())) return error.CreatePaletteControl;
        windows.setComboChoice(self.scope_filter_selector, @intFromEnum(self.scope_filter));
        self.sort_selector = try viewport.createControl(parent, "COMBOBOX", "", win.CBS_DROPDOWNLIST | win.WS_TABSTOP, Id.sort);
        for (std.meta.tags(SortOrder)) |order|
            if (!windows.addComboWide(self.sort_selector, order.wideLabel())) return error.CreatePaletteSortChoices;
        windows.setComboChoice(self.sort_selector, @intFromEnum(self.sort_order));
        self.add_item_button = try viewport.createControl(parent, "BUTTON", ui_contract.ui_labels.add_item_button, win.WS_TABSTOP, Id.add_item);
        self.search_hint = try viewport.createControlHidden(parent, "STATIC", "", win.SS_NOPREFIX, null);
        self.list = windows.createVirtualListView(parent, win.LVS_NOCOLUMNHEADER | win.LVS_OWNERDRAWFIXED, Id.list, &.{
            .{ .width_px = dpi.pixels(540) },
        }) catch return error.CreatePaletteControl;
        self.preview_label = try viewport.createControl(parent, "STATIC", "選択中の本文プレビュー", 0, null);
        self.preview = try viewport.createControl(parent, "EDIT", "", win.ES_READONLY | win.ES_MULTILINE | win.WS_VSCROLL | win.WS_BORDER | win.WS_TABSTOP, null);
        self.insert_button = try viewport.createControl(parent, "BUTTON", "チャット欄へ入力（Enter）", win.BS_DEFPUSHBUTTON | win.WS_TABSTOP, Id.insert);
        self.edit_item_button = try viewport.createControl(parent, "BUTTON", ui_contract.ui_labels.edit_item_button, win.WS_TABSTOP, Id.edit_item);
        self.assign_item_button = try viewport.createControl(parent, "BUTTON", ui_contract.ui_labels.assign_item_button, win.WS_TABSTOP, Id.assign_item);
        self.item_menu_button = try viewport.createControl(parent, "BUTTON", ui_contract.ui_labels.item_menu_button, win.WS_TABSTOP, Id.item_menu);

        const Cb = struct {
            fn isInteractive(raw: *anyopaque) bool {
                const tab: *const DanmakuTab = @ptrCast(@alignCast(raw));
                return !tab.isSuspended() and !tab.refresh_state.flags.refreshing;
            }
            fn rowCount(raw: *anyopaque) usize {
                const tab: *const DanmakuTab = @ptrCast(@alignCast(raw));
                return tab.rows.len;
            }
            fn getDpi(raw: *anyopaque) windows.Dpi {
                const tab: *const DanmakuTab = @ptrCast(@alignCast(raw));
                return tab.dpi;
            }
            fn quickInsertEnabled(raw: *anyopaque) bool {
                const tab: *const DanmakuTab = @ptrCast(@alignCast(raw));
                return tab.quick_insert_enabled;
            }
            fn selectAndNotify(raw: *anyopaque, idx: usize) void {
                const tab: *DanmakuTab = @ptrCast(@alignCast(raw));
                tab.setSelectedIndex(idx);
                tab.selectionChanged();
            }
            fn requestInsert(raw: *anyopaque) void {
                const tab: *const DanmakuTab = @ptrCast(@alignCast(raw));
                tab.send(.insert_requested);
            }
            fn stepSelection(raw: *anyopaque, delta: i32) void {
                const tab: *DanmakuTab = @ptrCast(@alignCast(raw));
                tab.stepListSelection(delta);
            }
        };
        try self.interaction.attach(self.list, self.search, .{
            .ctx = self,
            .is_interactive = Cb.isInteractive,
            .row_count = Cb.rowCount,
            .dpi = Cb.getDpi,
            .quick_insert_enabled = Cb.quickInsertEnabled,
            .select_and_notify = Cb.selectAndNotify,
            .request_insert = Cb.requestInsert,
            .step_selection = Cb.stepSelection,
        });
    }

    pub fn deinitResources(self: *DanmakuTab) void {
        self.cancelSearchDebounce();
        self.profile_choices.clear();
        self.selected_id.deinit(allocator);
        if (self.rows_storage) |store| store.destroy();
        self.* = .{};
    }

    pub fn fillRoleEntries(self: *const DanmakuTab, out: []window_shell.RoleEntry) usize {
        out[0] = .{ .hwnd = self.input_context, .role = .caption_muted };
        out[1] = .{ .hwnd = self.count_label, .role = .caption_muted };
        out[2] = .{ .hwnd = self.search_hint, .role = .caption_muted };
        out[3] = .{ .hwnd = self.preview, .role = .field };
        return role_entry_count;
    }

    pub fn firstControl(self: *const DanmakuTab) win.HWND {
        return self.search;
    }

    pub fn hasSearchText(self: *const DanmakuTab) bool {
        return self.search != null and win.GetWindowTextLengthW(self.search) > 0;
    }

    pub fn setVisible(self: *const DanmakuTab, visible: bool, hint_visible: bool) void {
        for ([_]win.HWND{
            self.mode,               self.profile,              self.profile_menu_button,
            self.input_context,      self.count_label,          self.search,
            self.clear_search_button, self.scope_filter_selector, self.sort_selector,
            self.add_item_button,    self.list,                 self.preview_label,
            self.preview,            self.insert_button,        self.edit_item_button,
            self.assign_item_button, self.item_menu_button,
        }) |hwnd| {
            window_shell.setVisibleIfChanged(hwnd, visible);
        }
        window_shell.setVisibleIfChanged(self.search_hint, hint_visible);
    }

    pub fn applyProjection(self: *DanmakuTab, prev: ?ui_state.PaletteUiProjection, next: ui_state.PaletteUiProjection) void {
        const prev_quick = self.quick_insert_enabled;
        self.quick_insert_enabled = next.quick_insert_enabled;

        if (prev == null or prev.?.danmaku_visible != next.danmaku_visible) {
            self.setVisible(next.danmaku_visible, next.search_hint_visible);
        } else if (prev.?.search_hint_visible != next.search_hint_visible) {
            window_shell.setVisibleIfChanged(self.search_hint, next.search_hint_visible);
        }

        if (prev == null or prev.?.profile_combo_enabled != next.profile_combo_enabled)
            window_shell.setEnabledIfChanged(self.profile, next.profile_combo_enabled);
        if (prev == null or prev.?.clear_search_enabled != next.clear_search_enabled)
            window_shell.setEnabledIfChanged(self.clear_search_button, next.clear_search_enabled);
        if (prev == null or prev.?.insert_enabled != next.insert_enabled)
            window_shell.setEnabledIfChanged(self.insert_button, next.insert_enabled);
        if (prev == null or prev.?.profile_menu_enabled != next.profile_menu_enabled)
            window_shell.setEnabledIfChanged(self.profile_menu_button, next.profile_menu_enabled);
        if (prev == null or prev.?.add_item_enabled != next.add_item_enabled)
            window_shell.setEnabledIfChanged(self.add_item_button, next.add_item_enabled);
        if (prev == null or prev.?.edit_item_enabled != next.edit_item_enabled)
            window_shell.setEnabledIfChanged(self.edit_item_button, next.edit_item_enabled);
        if (prev == null or prev.?.assign_item_enabled != next.assign_item_enabled)
            window_shell.setEnabledIfChanged(self.assign_item_button, next.assign_item_enabled);
        if (prev == null or prev.?.item_menu_enabled != next.item_menu_enabled)
            window_shell.setEnabledIfChanged(self.item_menu_button, next.item_menu_enabled);

        if (prev_quick != next.quick_insert_enabled and self.list != null and win.IsWindowVisible(self.list) != 0) {
            if (self.interaction.hover_index) |idx| if (idx < self.rows.len) windows.listRedrawItem(self.list, idx);
            if (self.selectedIndex()) |idx| if (idx < self.rows.len) windows.listRedrawItem(self.list, idx);
        }
    }

    pub fn isSearchComposing(self: *const DanmakuTab) bool {
        return self.interaction.search_composing;
    }

    pub fn clearHoverState(self: *DanmakuTab) void {
        self.interaction.clearHover(self.list, self.rows.len);
    }

    pub fn clearSnapshot(self: *DanmakuTab) void {
        self.source_snapshot = null;
        self.setActiveProfileId("");
        self.refresh_state.flags.clearSnapshot();
        if (self.rows_storage) |store| store.clearPublished();
        self.rows = &.{};
        self.rows_truncated = false;
        self.published_profile_name = "";
        self.clearHoverState();
        self.items_revision +%= 1;
        self.rendered_items_sig = null;
    }

    pub fn deferHiddenRefreshSnapshot(self: *DanmakuTab, snapshot: *storage.Snapshot, effective_profile_id: []const u8) void {
        self.cancelSearchDebounce();
        self.source_snapshot = snapshot;
        self.setActiveProfileId(if (effective_profile_id.len != 0)
            if (snapshot.data.findProfile(effective_profile_id)) |p| p.id else ""
        else
            "");
        self.refresh_state.flags.deferHidden();
        if (self.rows_storage) |store| {
            if (store.deferred_list_position == null and self.list != null and store.publishedRowCount() > 0) {
                store.deferred_list_position = self.captureListPosition();
            }
            store.clearPublished();
        }
        self.rows = &.{};
        self.rows_truncated = false;
        self.published_profile_name = "";
        self.clearHoverState();
        self.items_revision +%= 1;
        self.rendered_items_sig = null;
        if (self.refresh_state.items_coalescer.active) self.refresh_state.items_coalescer.pending = true;
    }

    pub fn refreshSnapshot(self: *DanmakuTab, snapshot: *storage.Snapshot, effective_profile_id: []const u8) bool {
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
        if (self.parent == null) {
            self.refresh_state.flags.saved_pending = true;
            return false;
        }
        const had_debounced_search = self.search_debounce_pending;
        self.cancelSearchDebounce();
        if (had_debounced_search) self.rendered_items_sig = null;
        const refreshing = self.refresh_state.flags.refreshing;
        const was_saved_refresh_pending = self.refresh_state.flags.saved_pending;
        var skip_reconcile = false;
        self.refresh_state.flags.refreshing = true;
        defer {
            self.refresh_state.flags.refreshing = refreshing;
            if (!refreshing and !skip_reconcile) self.send(.reconcile_ui);
        }
        self.refresh_state.flags.saved_pending = false;
        const scope_was_failed = self.refresh_state.flags.scope_failed;
        self.refresh_state.flags.scope_failed = false;

        const mode_index: usize = if (data.preferences.auto_mode) 0 else 1;
        const mode_changed = windows.setComboChoiceIfChanged(self.mode, mode_index);
        self.profile_choices.syncComboSnapshot(self.profile, "配信者未選択", snapshot, scope_was_failed) catch {
            self.refresh_state.flags.scope_failed = true;
        };
        _ = windows.setComboChoiceIfChanged(self.profile, selected);

        const mode_str = if (data.preferences.auto_mode) "自動判別" else "手動選択";
        const scope_str = if (selected_profile) |profile| profile.name else "共通の弾幕のみ";
        var label_buf: [256]u8 = undefined;
        const label = windows.fmtTruncate(&label_buf, "{s}：{s}", .{ mode_str, scope_str });
        _ = self.last_input_context.set(self.input_context, label);

        var pre_synced_shortcut_hash: ?u64 = null;
        const shortcut_hash = if (self.rows_storage) |store| blk: {
            const h = store.shortcut_labels.sync(&data.preferences);
            pre_synced_shortcut_hash = h;
            break :blk h;
        } else ShortcutLabels.computeHash(&data.preferences);
        const next_sig = ItemsSignature.compute(snapshot.items_rev, selected_profile, shortcut_hash, self.sort_order, self.scope_filter);
        if (!self.refresh_state.flags.failed and !self.refresh_state.flags.scope_failed and !self.refresh_state.items_coalescer.pending and
            self.rendered_items_sig != null and std.meta.eql(self.rendered_items_sig.?, next_sig))
        {
            if (!was_saved_refresh_pending and !scope_was_failed and !mode_changed) skip_reconcile = true;
            return true;
        }
        self.refreshItemsWithProfile(selected_profile, pre_synced_shortcut_hash);
        return true;
    }

    pub fn cancelSearchDebounce(self: *DanmakuTab) void {
        if (!self.search_debounce_pending) return;
        self.search_debounce_pending = false;
        if (self.parent != null) _ = win.KillTimer(self.parent, search_debounce_timer_id);
    }

    pub fn flushPendingSearch(self: *DanmakuTab) void {
        if (!self.search_debounce_pending) return;
        self.cancelSearchDebounce();
        if (!self.isSuspended()) self.refreshItems();
    }

    pub fn queueSearch(self: *DanmakuTab) void {
        self.send(.clear_operation_error);
        self.rendered_items_sig = null;
        self.send(.reconcile_ui);
        if (self.refresh_state.flags.refreshing) {
            self.cancelSearchDebounce();
            self.refresh_state.items_coalescer.pending = true;
            return;
        }
        // Debounce interactive typing while keeping programmatic SetWindowTextW synchronous.
        if (self.parent != null and self.search != null and win.GetFocus() == self.search and
            win.SetTimer(self.parent, search_debounce_timer_id, search_debounce_ms, null) != 0)
        {
            self.search_debounce_pending = true;
            return;
        }
        self.cancelSearchDebounce();
        self.refreshItems();
    }

    pub fn clearSearchInteractive(self: *DanmakuTab) void {
        if (self.search == null) return;
        self.cancelSearchDebounce();
        if (win.GetWindowTextLengthW(self.search) == 0) return;
        _ = win.SetWindowTextW(self.search, windows.wide(""));
        self.send(.reconcile_ui);
        _ = win.SetFocus(self.search);
    }

    pub fn resetSearch(self: *DanmakuTab) void {
        self.cancelSearchDebounce();
        if (self.parent == null) {
            self.selected_id.clearRetainingCapacity();
            self.selection_intent = .automatic;
            self.rendered_items_sig = null;
            return;
        }
        self.send(.clear_operation_error);
        {
            self.refresh_state.flags.resetting_search = true;
            defer self.refresh_state.flags.resetting_search = false;
            self.send(.reconcile_ui);
            _ = win.SetWindowTextW(self.search, windows.wide(""));
            if (self.rows_storage) |store| store.clearSearchText();
        }
        self.selected_id.clearRetainingCapacity();
        self.selection_intent = .automatic;
        self.rendered_items_sig = null;
        self.send(.reconcile_ui);
    }

    pub fn markSearchDirty(self: *DanmakuTab) void {
        if (self.rows_storage) |store| store.markSearchDirty();
        self.rendered_items_sig = null;
    }

    pub fn selectItemById(self: *DanmakuTab, id: []const u8) void {
        if (id.len == 0) return;
        self.selected_id.clearRetainingCapacity();
        self.selected_id.appendSlice(allocator, id) catch return;
        self.selection_intent = .automatic;
    }

    pub fn selectedIndex(self: *const DanmakuTab) ?usize {
        if (self.list == null or self.refresh_state.flags.saved_pending) return null;
        const revision = self.items_revision;
        const list_count = win.SendMessageW(self.list, win.LVM_GETITEMCOUNT, 0, 0);
        const index = windows.listSelectedIndex(self.list) orelse return null;
        if (self.refresh_state.items_coalescer.pending or self.items_revision != revision or list_count < 0 or
            @as(usize, @intCast(list_count)) != self.rows.len or index >= self.rows.len) return null;
        return index;
    }

    pub fn selectedRow(self: *const DanmakuTab) ?Row {
        if (self.refresh_state.flags.refreshing or self.isSuspended() or self.refresh_state.flags.failed) return null;
        const index = self.selectedIndex() orelse return null;
        return self.rows[index];
    }

    pub fn setSelectedIndex(self: *DanmakuTab, index: ?usize) void {
        windows.listSetSingleSelection(self.list, index, false);
    }

    pub fn stepListSelection(self: *DanmakuTab, delta: i32) void {
        self.flushPendingSearch();
        if (self.refresh_state.flags.failed or self.isSuspended()) return;
        const next = danmaku_view.stepSelection(self.selectedIndex(), self.rows.len, delta) orelse return;
        windows.listSetSingleSelection(self.list, next, true);
        self.selectionChanged();
    }

    pub fn scrollToTopIndex(self: *DanmakuTab, top: usize, font_line_height: i32) void {
        if (self.rows.len == 0) return;
        const target = @min(top, self.rows.len - 1);
        const current = win.SendMessageW(self.list, win.LVM_GETTOPINDEX, 0, 0);
        if (current < 0 or @as(usize, @intCast(current)) == target) return;
        var rect: win.RECT = undefined;
        rect.left = win.LVIR_BOUNDS;
        const row_h: i32 = if (win.SendMessageW(self.list, win.LVM_GETITEMRECT, 0, @bitCast(@intFromPtr(&rect))) != 0)
            rect.bottom - rect.top
        else
            card_renderer.cardHeightPx(self.dpi, font_line_height);
        if (row_h <= 0) return;
        const delta: i32 = (@as(i32, @intCast(target)) - @as(i32, @intCast(current))) * row_h;
        _ = win.SendMessageW(self.list, win.LVM_SCROLL, 0, delta);
    }

    pub fn cardHeightPx(self: *const DanmakuTab, font_line_height: i32) i32 {
        return card_renderer.cardHeightPx(self.dpi, font_line_height);
    }

    pub fn syncCardMetrics(self: *DanmakuTab, dpi: windows.Dpi, font_line_height: i32) void {
        self.dpi = dpi;
        if (self.list == null) return;
        if (self.last_card_dpi == dpi.value and self.last_card_line_height == font_line_height) return;
        self.last_card_dpi = dpi.value;
        self.last_card_line_height = font_line_height;
        windows.refreshOwnerDrawListMetrics(self.list);
    }

    pub fn syncListColumnWidth(self: *DanmakuTab) void {
        if (self.list == null) return;
        var list_rect: win.RECT = undefined;
        if (win.GetClientRect(self.list, &list_rect) == 0) return;
        const full_px = list_rect.right - list_rect.left;
        if (full_px > 0 and full_px != self.last_list_width) {
            self.last_list_width = full_px;
            _ = win.SendMessageW(self.list, win.LVM_SETCOLUMNWIDTH, 0, full_px);
        }
    }

    pub fn addTargetScope(self: *const DanmakuTab) []const u8 {
        if (self.scope_filter == .shared_only) return "";
        return self.activeProfileId();
    }

    pub fn canReorderRow(self: *const DanmakuTab, row: Row, up: bool) bool {
        if (self.sort_order != .saved) return false;
        if (self.hasSearchText()) return false;
        const items = self.currentData().itemsFor(row.profile_id) catch return false;
        const idx = storage.findItemId(items, row.item.id) orelse return false;
        return if (up) idx > 0 else idx + 1 < items.len;
    }

    pub fn canMoveRowScope(self: *const DanmakuTab, row: Row) bool {
        return row.profile_id.len != 0 or self.currentData().profiles.len != 0;
    }

    pub fn changeSort(self: *DanmakuTab) void {
        self.cancelSearchDebounce();
        const selected = windows.getComboChoice(self.sort_selector) orelse return;
        if (selected >= std.meta.tags(SortOrder).len) return;
        const order: SortOrder = @enumFromInt(selected);
        if (order == self.sort_order) return;
        self.sort_order = order;
        if (self.refresh_state.flags.refreshing) {
            self.refresh_state.items_coalescer.pending = true;
        } else self.refreshItems();
    }

    pub fn changeScopeFilter(self: *DanmakuTab) void {
        self.cancelSearchDebounce();
        const selected = windows.getComboChoice(self.scope_filter_selector) orelse return;
        if (selected >= std.meta.tags(ScopeFilter).len) return;
        const filter: ScopeFilter = @enumFromInt(selected);
        if (filter == self.scope_filter) return;
        self.scope_filter = filter;
        if (self.refresh_state.flags.refreshing) {
            self.refresh_state.items_coalescer.pending = true;
        } else self.refreshItems();
    }

    pub fn refreshItems(self: *DanmakuTab) void {
        self.refreshItemsWithProfile(null, null);
    }

    fn refreshItemsWithProfile(self: *DanmakuTab, resolved_profile: ?*const storage.Profile, synced_shortcut_hash: ?u64) void {
        if (self.list == null or self.refresh_state.flags.saved_pending) return;
        if (!self.refresh_state.items_coalescer.beginOrDefer()) return;
        const had_debounced_search = self.search_debounce_pending;
        self.cancelSearchDebounce();
        if (had_debounced_search) self.rendered_items_sig = null;
        const refreshing = self.refresh_state.flags.refreshing;
        self.refresh_state.flags.refreshing = true;
        var hint_toggled = false;
        defer {
            self.refresh_state.items_coalescer.active = false;
            self.refresh_state.flags.refreshing = refreshing;
            if (!refreshing) {
                if (hint_toggled) self.send(.request_layout);
                self.send(.reconcile_ui);
            }
        }
        var position = if (self.rows_storage) |store|
            store.takeDeferredListPosition() orelse self.captureListPosition()
        else
            self.captureListPosition();
        defer position.deinit();
        var hint_profile = resolved_profile;
        var hint_hash = synced_shortcut_hash;
        while (!self.refresh_state.flags.saved_pending) {
            const prev_hint_vis = self.search_hint_visible;
            _ = self.refreshItemsPass(&position, hint_profile, hint_hash);
            if (self.search_hint_visible != prev_hint_vis) hint_toggled = true;
            hint_profile = null;
            hint_hash = null;
            if (!self.refresh_state.items_coalescer.nextPass()) break;
        }
    }

    fn captureListPosition(self: *const DanmakuTab) ListPosition {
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

    fn restoreListPosition(self: *DanmakuTab, position: *const ListPosition) void {
        const store = self.rows_storage orelse return;
        const fallback = @min(position.top, self.rows.len - 1);
        const top = if (position.slice()) |id| store.findPublishedId(id) orelse fallback else fallback;
        self.scrollToTopIndex(top, self.last_card_line_height);
    }

    fn updateCountLabel(self: *DanmakuTab, count: usize, truncated: bool) void {
        if (self.count_label == null) return;
        var buf: [48]u8 = undefined;
        _ = self.last_count_label.set(self.count_label, danmaku_view.formatCountLabel(count, truncated, &buf));
    }

    fn refreshItemsPass(self: *DanmakuTab, position: *const ListPosition, resolved_profile: ?*const storage.Profile, synced_shortcut_hash: ?u64) ??usize {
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
        const include_profile = self.scope_filter != .shared_only;
        const include_shared = self.scope_filter != .profile_only;
        const profile_truncated = if (include_profile) (if (profile) |value|
            model.collectMatching(staging, &next_count, profile_items, value.id, query_plan, &store.search_scratch_w, &store.search_scratch_u8)
        else
            false) else false;
        const profile_count = next_count;
        const shared_truncated = if (include_shared)
            model.collectMatching(staging, &next_count, shared_items, "", query_plan, &store.search_scratch_w, &store.search_scratch_u8)
        else
            false;
        const truncated = profile_truncated or shared_truncated;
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
        self.rows_truncated = truncated;
        self.published_profile_name = profile_name;
        self.interaction.resetHoverSilent();
        self.items_revision +%= 1;
        if (self.refresh_state.flags.completeRefreshPass()) self.send(.refresh_succeeded);
        self.rendered_items_sig = if (self.refresh_state.flags.failed) null else ItemsSignature.compute(snap.items_rev, profile, shortcut_hash, self.sort_order, self.scope_filter);
        self.updateCountLabel(self.rows.len, truncated);
        const scope_kind: danmaku_view.ScopeKind = switch (self.scope_filter) {
            .all => .all,
            .profile_only => .profile_only,
            .shared_only => .shared_only,
        };
        self.search_guidance = danmaku_view.resolveGuidance(truncated, self.rows.len, scope_kind, profile != null, query.len != 0);

        const retained = if (self.selected_id.items.len != 0) for (self.rows, 0..) |row, n| {
            if (std.mem.eql(u8, row.item.id, self.selected_id.items)) break n;
        } else null else null;
        const resolved = danmaku_view.resolveSelection(retained, self.rows.len, self.selection_intent);
        self.selection_intent = resolved.next_intent;
        const selection = resolved.selection;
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

    fn failItemRefresh(self: *DanmakuTab) void {
        if (self.refresh_state.items_coalescer.pending) return;
        self.refresh_state.flags.markFailed();
        self.rendered_items_sig = null;
        if (self.rows_storage) |store| store.clearPublished();
        self.rows = &.{};
        self.rows_truncated = false;
        self.published_profile_name = "";
        self.clearHoverState();
        self.items_revision +%= 1;
        _ = windows.setVirtualListCount(self.list, 0, win.LVSICF_NOINVALIDATEALL);
        self.updateCountLabel(0, false);
        self.search_guidance = danmaku_view.refresh_failed_guidance;
        self.showSelection();
    }

    fn showSelection(self: *DanmakuTab) void {
        if (self.refresh_state.items_coalescer.pending) return;
        self.showSelectionFor(self.selectedIndex());
    }

    fn showSelectionFor(self: *DanmakuTab, selected: ?usize) void {
        if (self.refresh_state.items_coalescer.pending) return;
        const item = if (selected) |index| self.rows[index].item else null;
        const preview_text = if (item) |value| value.text else "";
        _ = self.last_preview.set(self.preview, preview_text);
        if (self.refresh_state.items_coalescer.pending) return;
        const hint_toggled = self.updateSearchHintState();
        if (hint_toggled and !self.refresh_state.flags.refreshing) {
            self.send(.request_layout);
            self.send(.reconcile_ui);
        }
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

    fn updateSearchHintState(self: *DanmakuTab) bool {
        var message: [512]u8 = undefined;
        const hint = danmaku_view.formatSearchHint(
            self.refresh_state.flags.failed,
            self.rows.len,
            self.selection_intent,
            self.search_guidance,
            &message,
        );
        _ = self.last_search_hint.set(self.search_hint, hint.text);
        const toggled = self.search_hint_visible != hint.visible;
        self.search_hint_visible = hint.visible;
        return toggled;
    }

    pub fn selectionChanged(self: *DanmakuTab) void {
        if (self.refresh_state.flags.refreshing) return;
        const selected = self.selectedIndex();
        if (selected != null) self.selection_intent = .explicit;
        self.refresh_state.flags.refreshing = true;
        const prev_hint = self.search_hint_visible;
        self.showSelectionFor(selected);
        self.refresh_state.flags.refreshing = false;
        if (self.search_hint_visible != prev_hint) self.send(.request_layout);
        self.send(.reconcile_ui);
        if (self.refresh_state.items_coalescer.pending) self.refreshItems();
    }

    fn formatRowWide(self: *const DanmakuTab, idx: usize, buf: []u16) []const u16 {
        if (idx >= self.rows.len or self.refresh_state.flags.saved_pending) return &.{};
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

    fn formatNameOnlyWide(self: *const DanmakuTab, idx: usize, buf: []u16) []const u16 {
        if (idx >= self.rows.len or self.refresh_state.flags.saved_pending) return &.{};
        var pos: usize = 0;
        windows.appendText(buf, &pos, self.rows[idx].item.name);
        return buf[0..pos];
    }

    pub fn drawCard(self: *const DanmakuTab, font: windows.GuiFont, dis: *const win.DRAWITEMSTRUCT) void {
        card_renderer.drawCardItem(.{
            .dpi = self.dpi,
            .font = font,
            .list_hwnd = self.list,
            .rows = self.rows,
            .shortcut_labels = if (self.rows_storage) |store| &store.shortcut_labels else null,
            .published_profile_name = self.published_profile_name,
            .saved_pending = self.refresh_state.flags.saved_pending,
            .hover_index = self.interaction.hover_index,
            .hover_insert = self.interaction.hover_insert,
            .can_quick_insert = self.quick_insert_enabled,
        }, dis);
    }

    pub fn notify(self: *DanmakuTab, header: *const win.NMHDR) win.LRESULT {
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
                const full = windows.handleVirtualFindItem(find, self.rows.len, self, formatRowWide);
                if (full >= 0) return full;
                return windows.handleVirtualFindItem(find, self.rows.len, self, formatNameOnlyWide);
            },
            windows.lvn_itemchanged => {
                if (self.isSuspended() or self.refresh_state.flags.refreshing) return 0;
                const item_change: *const win.NMLISTVIEW = @ptrCast(@alignCast(header));
                if ((item_change.uChanged & win.LVIF_STATE) != 0 and
                    ((item_change.uOldState ^ item_change.uNewState) & win.LVIS_SELECTED) != 0)
                {
                    self.selectionChanged();
                }
            },
            windows.nm_click => {
                if (self.isSuspended() or self.refresh_state.flags.refreshing) return 0;
                if (self.selectedIndex() != null) self.selection_intent = .explicit;
            },
            windows.nm_dblclk => {
                if (self.isSuspended()) return 0;
                self.send(.insert_requested);
            },
            windows.nm_rclick => {
                if (self.isSuspended() or self.refresh_state.flags.refreshing) return 0;
                if (self.selectedIndex() != null) {
                    self.selection_intent = .explicit;
                    self.send(.context_menu_requested);
                }
            },
            else => {},
        }
        return 0;
    }

    pub fn layout(self: *const DanmakuTab, stack: *layout_ui.VStack, compact: bool, dpi: windows.Dpi, font_line_height: i32, m: layout_ui.Metrics.Resolved, p: anytype) void {
        const Space = layout_ui.Space;
        const search_hint_h = @max(36, m.caption * 2);
        const preview_h = @max(42, m.label * 2 + Space.xs);

        if (compact) {
            var mode_row = layout_ui.HStack.init(stack.row(m.button), Space.sm);
            p.place(self.mode, layout_ui.comboDropdown(mode_row.fixed(Tokens.mode_combo_w).withHeight(m.combo), Tokens.mode_drop_h));
            p.place(self.profile, layout_ui.comboDropdown(mode_row.fill().withHeight(m.combo), Tokens.profile_drop_h));
            var ctx_row = layout_ui.HStack.init(stack.row(m.button), Space.sm);
            p.place(self.profile_menu_button, ctx_row.fixedRight(Tokens.profile_menu_compact));
            p.place(self.count_label, ctx_row.fixedRight(Tokens.count_label_compact).withHeight(m.caption));
            p.place(self.input_context, ctx_row.fill().withHeight(m.caption));
        } else {
            var profile_row = layout_ui.HStack.init(stack.row(m.button), Space.sm);
            p.place(self.mode, layout_ui.comboDropdown(profile_row.fixed(Tokens.mode_combo_w).withHeight(m.combo), Tokens.mode_drop_h));
            p.place(self.profile_menu_button, profile_row.fixedRight(Tokens.profile_menu_regular));
            p.place(self.profile, layout_ui.comboDropdown(profile_row.fill().withHeight(m.combo), Tokens.profile_drop_h));
            var ctx_row = layout_ui.HStack.init(stack.row(m.caption), Space.sm);
            p.place(self.count_label, ctx_row.fixedRight(Tokens.count_label_regular));
            p.place(self.input_context, ctx_row.fill());
        }
        if (compact) {
            var search_row = layout_ui.HStack.init(stack.row(@max(m.input, m.button)), Space.xs);
            p.place(self.add_item_button, search_row.fixedRight(Tokens.add_item_compact).withHeight(m.button));
            p.place(self.clear_search_button, search_row.fixedRight(Tokens.clear_search_w).withHeight(m.input));
            p.place(self.search, search_row.fill().withHeight(m.input));
            var filter_row = layout_ui.HStack.init(stack.row(m.combo), Space.sm);
            const halves = filter_row.splitEqual(2);
            p.place(self.scope_filter_selector, layout_ui.comboDropdown(halves[0], Tokens.scope_drop_h));
            p.place(self.sort_selector, layout_ui.comboDropdown(halves[1], Tokens.sort_drop_h));
        } else {
            var bar = layout_ui.HStack.init(stack.row(@max(m.input, m.button)), Space.xs);
            p.place(self.add_item_button, bar.fixedRight(Tokens.add_item_regular).withHeight(m.button));
            p.place(self.sort_selector, layout_ui.comboDropdown(bar.fixedRight(Tokens.sort_combo_regular).withHeight(m.combo), Tokens.sort_drop_h));
            p.place(self.scope_filter_selector, layout_ui.comboDropdown(bar.fixedRight(Tokens.scope_filter_regular).withHeight(m.combo), Tokens.scope_drop_h));
            p.place(self.clear_search_button, bar.fixedRight(Tokens.clear_search_w).withHeight(m.input));
            p.place(self.search, bar.fill().withHeight(m.input));
        }
        if (stack.optionalRow(self.search_hint_visible, search_hint_h)) |hint_rect| {
            p.place(self.search_hint, hint_rect);
        }

        stack.bottomSpacer(Space.xs);
        if (compact) {
            var edit_row = layout_ui.HStack.init(stack.bottomRow(m.button), Space.xs);
            const thirds = edit_row.splitEqual(3);
            p.place(self.edit_item_button, thirds[0]);
            p.place(self.assign_item_button, thirds[1]);
            p.place(self.item_menu_button, thirds[2]);
            var ins_row = layout_ui.HStack.init(stack.bottomRow(m.button), Space.sm);
            p.place(self.insert_button, ins_row.fill());
        } else {
            var action_row = layout_ui.HStack.init(stack.bottomRow(m.button), Space.xs);
            p.place(self.insert_button, action_row.fixed(Tokens.insert_button_regular));
            p.place(self.item_menu_button, action_row.fixedRight(Tokens.item_menu_regular));
            p.place(self.assign_item_button, action_row.fixedRight(Tokens.assign_item_regular));
            p.place(self.edit_item_button, action_row.fixedRight(Tokens.edit_item_regular));
        }
        stack.bottomSpacer(Space.xs);
        p.place(self.preview, stack.bottomRow(preview_h));
        p.place(self.preview_label, stack.bottomRow(m.label));
        const min_list_h = @max(148, dpi.fittingUnits(card_renderer.cardHeightPx(dpi, font_line_height)) * 3);
        p.place(self.list, stack.fill(min_list_h));
    }
};
