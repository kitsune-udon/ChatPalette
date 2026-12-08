//! Palette-integrated Reaction tab controls, layout, projection application, and choice builder.
const std = @import("std");
const storage = @import("storage");
const windows = @import("desktop_win");
const desktop_core = @import("desktop_core");
const layout_ui = desktop_core.layout;
const ui_tokens = desktop_core.ui_tokens;
const ui_state = desktop_core.ui_state;
const reaction_progress = @import("reaction_progress.zig");
const viewport = @import("viewport.zig");
const host_bridge = @import("host_bridge.zig");
const window_shell = @import("window_shell.zig");
const ui_contract = @import("ui_contract");
const win = windows.api;

const Id = ui_contract.PaletteId;
const Tokens = ui_tokens.PaletteTokens;
const reaction_counts = storage.Preferences.reaction_counts;
const reaction_intervals = storage.Preferences.reaction_intervals;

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

pub const ReactionTab = struct {
    heading: win.HWND = null,
    menu_button: win.HWND = null,
    registration: win.HWND = null,
    kind: win.HWND = null,
    count: win.HWND = null,
    interval: win.HWND = null,
    interval_hint: win.HWND = null,
    start_button: win.HWND = null,
    stop_button: win.HWND = null,
    save_defaults: win.HWND = null,
    load_defaults: win.HWND = null,
    last_registration: windows.CachedText = .{},
    last_interval_is_zero: ?bool = null,

    pub const role_entry_count = 3;

    pub fn create(self: *ReactionTab, parent: win.HWND) !void {
        self.heading = try viewport.createControlHidden(parent, "STATIC", "リアクション連打（今回の設定）", 0, null);
        self.menu_button = try viewport.createControlHidden(parent, "BUTTON", ui_contract.ui_labels.reaction_menu_button, win.WS_TABSTOP, Id.reaction_menu);
        self.registration = try viewport.createControlHidden(parent, "STATIC", "対象ブラウザー：未選択", win.SS_NOPREFIX, null);
        self.kind = try viewport.createControlHidden(parent, "COMBOBOX", "", win.CBS_DROPDOWNLIST | win.WS_TABSTOP, Id.reaction_kind);
        self.count = try viewport.createControlHidden(parent, "COMBOBOX", "", win.CBS_DROPDOWNLIST | win.WS_TABSTOP, Id.reaction_count);
        self.interval = try viewport.createControlHidden(parent, "COMBOBOX", "", win.CBS_DROPDOWNLIST | win.WS_TABSTOP, Id.reaction_interval);
        self.interval_hint = try viewport.createControlHidden(parent, "STATIC", "", win.SS_NOPREFIX, null);
        self.start_button = try viewport.createControlHidden(parent, "BUTTON", ui_contract.ui_labels.reaction_start_button, win.WS_TABSTOP, Id.start);
        self.stop_button = try viewport.createControlHidden(parent, "BUTTON", "停止", win.WS_TABSTOP | win.WS_DISABLED, Id.stop);
        self.save_defaults = try viewport.createControlHidden(parent, "BUTTON", ui_contract.ui_labels.reaction_save_defaults, win.WS_TABSTOP, Id.save_defaults);
        self.load_defaults = try viewport.createControlHidden(parent, "BUTTON", ui_contract.ui_labels.reaction_load_defaults, win.WS_TABSTOP, Id.load_defaults);
        for (reaction_kind_labels_w) |label|
            if (!windows.addComboWide(self.kind, label)) return error.CreatePaletteControl;
        for (reaction_count_labels_w) |label|
            if (!windows.addComboWide(self.count, label)) return error.CreatePaletteControl;
        for (reaction_interval_labels_w) |label|
            if (!windows.addComboWide(self.interval, label)) return error.CreatePaletteControl;
    }

    pub fn setVisible(self: *const ReactionTab, visible: bool) void {
        for ([_]win.HWND{
            self.heading,       self.menu_button, self.registration,
            self.kind,          self.count,       self.interval,
            self.interval_hint, self.start_button, self.stop_button,
            self.save_defaults, self.load_defaults,
        }) |hwnd| {
            window_shell.setVisibleIfChanged(hwnd, visible);
        }
    }

    pub fn applyProjection(self: *const ReactionTab, prev: ?ui_state.PaletteUiProjection, next: ui_state.PaletteUiProjection) void {
        if (prev == null or prev.?.reaction_visible != next.reaction_visible) {
            self.setVisible(next.reaction_visible);
        }
        if (prev == null or prev.?.reaction_start_enabled != next.reaction_start_enabled) {
            window_shell.setEnabledIfChanged(self.start_button, next.reaction_start_enabled);
        }
        if (prev == null or prev.?.reaction_stop_enabled != next.reaction_stop_enabled) {
            window_shell.setEnabledIfChanged(self.stop_button, next.reaction_stop_enabled);
        }
        if (prev == null or prev.?.reaction_save_defaults_enabled != next.reaction_save_defaults_enabled) {
            window_shell.setEnabledIfChanged(self.save_defaults, next.reaction_save_defaults_enabled);
        }
    }

    pub fn firstControl(self: *const ReactionTab) win.HWND {
        return self.kind;
    }

    pub fn fillRoleEntries(self: *const ReactionTab, out: []window_shell.RoleEntry) usize {
        out[0] = .{ .hwnd = self.heading, .role = .heading };
        out[1] = .{ .hwnd = self.registration, .role = .caption_muted };
        out[2] = .{ .hwnd = self.interval_hint, .role = .caption_muted };
        return role_entry_count;
    }

    pub fn reset(self: *ReactionTab, defaults: storage.Preferences) void {
        if (self.kind == null) return;
        const kind_index: usize = if (defaults.reaction_kind > 0) defaults.reaction_kind - 1 else 0;
        windows.setComboChoice(self.kind, kind_index);
        windows.setComboChoice(self.count, std.mem.indexOfScalar(u32, &reaction_counts, defaults.reaction_count) orelse 0);
        windows.setComboChoice(self.interval, std.mem.indexOfScalar(u32, &reaction_intervals, defaults.reaction_interval_ms) orelse 0);
        self.updateIntervalHint();
    }

    pub fn updateIntervalHint(self: *ReactionTab) void {
        if (self.interval == null or self.interval_hint == null) return;
        const is_zero = windows.getComboChoice(self.interval) == 0;
        if (self.last_interval_is_zero == is_zero) return;
        self.last_interval_is_zero = is_zero;
        windows.setText(self.interval_hint, if (is_zero)
            "前の操作が終わり次第、待機なしで次を実行します。"
        else
            "指定間隔には1回あたりの処理時間を含みます。");
    }

    pub fn setRegistrationStatus(self: *ReactionTab, value: []const u8) void {
        if (self.registration == null) return;
        _ = self.last_registration.set(self.registration, value);
    }

    pub fn buildChoice(self: *const ReactionTab) ?host_bridge.ReactionChoice {
        if (self.kind == null or self.count == null or self.interval == null) return null;
        const kind_idx = windows.getComboChoice(self.kind) orelse return null;
        const count_idx = windows.getComboChoice(self.count) orelse return null;
        const interval_idx = windows.getComboChoice(self.interval) orelse return null;
        if (kind_idx >= 6 or count_idx >= reaction_counts.len or interval_idx >= reaction_intervals.len) return null;
        return .{
            .kind = @intCast(kind_idx + 1),
            .count = reaction_counts[count_idx],
            .interval = reaction_intervals[interval_idx],
        };
    }

    pub fn layout(self: *const ReactionTab, stack: *layout_ui.VStack, compact: bool, m: layout_ui.Metrics.Resolved, p: anytype) void {
        const Space = layout_ui.Space;
        stack.spacer(Space.sm);
        {
            var rx_head_row = layout_ui.HStack.init(stack.row(m.button), Space.sm);
            p.place(self.menu_button, rx_head_row.fixedRight(Tokens.reaction_menu_w));
            p.place(self.heading, rx_head_row.fill().withHeight(m.heading));
        }
        p.place(self.registration, stack.row(m.caption));
        stack.spacer(Space.xs);
        {
            var rx_row = layout_ui.HStack.init(stack.row(m.combo), Space.sm);
            const kind_width: i32 = if (compact) Tokens.reaction_kind_compact else Tokens.reaction_kind_regular;
            const count_width: i32 = if (compact) Tokens.reaction_count_compact else Tokens.reaction_count_regular;
            const interval_width: i32 = if (compact) Tokens.reaction_interval_compact else Tokens.reaction_interval_regular;
            p.place(self.kind, layout_ui.comboDropdown(rx_row.fixed(kind_width), Tokens.reaction_kind_drop_h));
            p.place(self.count, layout_ui.comboDropdown(rx_row.fixed(count_width), Tokens.reaction_count_drop_h));
            p.place(self.interval, layout_ui.comboDropdown(rx_row.fixed(interval_width), Tokens.reaction_interval_drop_h));
        }
        p.place(self.interval_hint, stack.row(m.caption));
        stack.spacer(Space.xs);
        {
            var btn_row = layout_ui.HStack.init(stack.row(m.button), Space.sm);
            p.place(self.start_button, btn_row.fixed(Tokens.reaction_start_w));
            p.place(self.stop_button, btn_row.fixed(Tokens.reaction_stop_w));
            if (!compact) {
                p.place(self.save_defaults, btn_row.fixed(Tokens.reaction_save_w));
                p.place(self.load_defaults, btn_row.fixed(Tokens.reaction_load_w));
            }
        }
        if (compact) {
            var defaults_row = layout_ui.HStack.init(stack.row(m.button), Space.sm);
            p.place(self.save_defaults, defaults_row.fixed(Tokens.reaction_save_w));
            p.place(self.load_defaults, defaults_row.fixed(Tokens.reaction_load_w));
        }
    }
};
