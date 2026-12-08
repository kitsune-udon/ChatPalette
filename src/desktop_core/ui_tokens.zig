//! Pure, Win32-free UI design tokens, semantic color palettes, and card geometry rules.
//! Single source of truth for colors, spacing/width tokens, and owner-draw card layout.
const std = @import("std");

/// Win32 `COLORREF`-compatible RGB triplet (0x00BBGGRR) without importing Win32 headers.
pub const Rgb = struct {
    r: u8,
    g: u8,
    b: u8,

    pub inline fn colorRef(self: Rgb) u32 {
        return @as(u32, self.r) | (@as(u32, self.g) << 8) | (@as(u32, self.b) << 16);
    }
};

/// Semantic color tokens for the standard (non-high-contrast) light desktop surface.
/// High-contrast mode resolves exclusively from OS `GetSysColor` roles in the renderer.
pub const CardPalette = struct {
    pub const bg_selected_focused = Rgb{ .r = 0xDC, .g = 0xEB, .b = 0xFA };
    pub const bg_selected_unfocused = Rgb{ .r = 0xE8, .g = 0xF1, .b = 0xFA };
    pub const bg_hovered = Rgb{ .r = 0xEF, .g = 0xF5, .b = 0xFC };
    pub const bg_zebra = Rgb{ .r = 0xFA, .g = 0xFB, .b = 0xFD };

    pub const body_selected = Rgb{ .r = 0x28, .g = 0x33, .b = 0x45 };
    pub const body_normal = Rgb{ .r = 0x52, .g = 0x5A, .b = 0x68 };
    pub const divider = Rgb{ .r = 0xE5, .g = 0xE9, .b = 0xF0 };

    pub const accent_focused = Rgb{ .r = 0x00, .g = 0x67, .b = 0xC0 };
    pub const accent_unfocused = Rgb{ .r = 0x5B, .g = 0x9B, .b = 0xD5 };

    pub const action_fill_hot = Rgb{ .r = 0x00, .g = 0x67, .b = 0xC0 };
    pub const action_fill_normal = Rgb{ .r = 0xFF, .g = 0xFF, .b = 0xFF };
    pub const action_border_hot = Rgb{ .r = 0x00, .g = 0x5A, .b = 0xA8 };
    pub const action_border_normal = Rgb{ .r = 0xB8, .g = 0xC4, .b = 0xD4 };
    pub const action_text_hot = Rgb{ .r = 0xFF, .g = 0xFF, .b = 0xFF };
    pub const action_text_normal = Rgb{ .r = 0x1F, .g = 0x29, .b = 0x37 };

    pub const keycap_fill_selected = Rgb{ .r = 0xFF, .g = 0xFF, .b = 0xFF };
    pub const keycap_fill_normal = Rgb{ .r = 0xF5, .g = 0xF7, .b = 0xFA };
    pub const keycap_border_selected = Rgb{ .r = 0xB4, .g = 0xC6, .b = 0xDB };
    pub const keycap_border_normal = Rgb{ .r = 0xCC, .g = 0xD4, .b = 0xDF };
    pub const keycap_text = Rgb{ .r = 0x37, .g = 0x41, .b = 0x51 };

    pub const badge_profile_fill_selected = Rgb{ .r = 0xD2, .g = 0xE5, .b = 0xFA };
    pub const badge_profile_fill_normal = Rgb{ .r = 0xE3, .g = 0xEF, .b = 0xFC };
    pub const badge_profile_border = Rgb{ .r = 0xB4, .g = 0xD2, .b = 0xF2 };
    pub const badge_profile_text = Rgb{ .r = 0x16, .g = 0x4E, .b = 0x87 };

    pub const badge_shared_fill_selected = Rgb{ .r = 0xE2, .g = 0xE8, .b = 0xF0 };
    pub const badge_shared_fill_normal = Rgb{ .r = 0xEC, .g = 0xEF, .b = 0xF3 };
    pub const badge_shared_border = Rgb{ .r = 0xD2, .g = 0xD9, .b = 0xE2 };
    pub const badge_shared_text = Rgb{ .r = 0x47, .g = 0x54, .b = 0x67 };
};

pub const SystemCardColors = struct {
    window_bg: u32,
    window_text: u32,
    highlight: u32,
    highlight_text: u32,
    shadow: u32,
};

pub const CardVisualState = struct {
    high_contrast: bool = false,
    selected: bool = false,
    list_focused: bool = false,
    hovered: bool = false,
    zebra: bool = false,
    btn_hot: bool = false,
    is_profile: bool = false,
};

pub const ResolvedCardColors = struct {
    bg: u32,
    title: u32,
    body: u32,
    divider: u32,
    accent: u32,
    action_fill: u32,
    action_border: u32,
    action_text: u32,
    key_fill: u32,
    key_border: u32,
    key_text: u32,
    badge_fill: u32,
    badge_border: u32,
    badge_text: u32,
};

/// Pure semantic card color resolver: high-contrast mode resolves strictly from OS system roles;
/// standard mode resolves strictly from `CardPalette` tokens.
pub fn resolveCardColors(sys: SystemCardColors, s: CardVisualState) ResolvedCardColors {
    if (s.high_contrast) {
        const bg = if (s.selected) sys.highlight else sys.window_bg;
        const fg = if (s.selected) sys.highlight_text else sys.window_text;
        return .{
            .bg = bg,
            .title = fg,
            .body = fg,
            .divider = sys.shadow,
            .accent = if (s.selected) sys.highlight_text else sys.highlight,
            .action_fill = if (s.btn_hot) sys.highlight else sys.window_bg,
            .action_border = sys.window_text,
            .action_text = if (s.btn_hot) sys.highlight_text else sys.window_text,
            .key_fill = bg,
            .key_border = fg,
            .key_text = fg,
            .badge_fill = bg,
            .badge_border = fg,
            .badge_text = fg,
        };
    }
    return .{
        .bg = if (s.selected)
            (if (s.list_focused) CardPalette.bg_selected_focused.colorRef() else CardPalette.bg_selected_unfocused.colorRef())
        else if (s.hovered)
            CardPalette.bg_hovered.colorRef()
        else if (s.zebra)
            CardPalette.bg_zebra.colorRef()
        else
            sys.window_bg,
        .title = sys.window_text,
        .body = if (s.selected) CardPalette.body_selected.colorRef() else CardPalette.body_normal.colorRef(),
        .divider = CardPalette.divider.colorRef(),
        .accent = if (s.list_focused) CardPalette.accent_focused.colorRef() else CardPalette.accent_unfocused.colorRef(),
        .action_fill = if (s.btn_hot) CardPalette.action_fill_hot.colorRef() else CardPalette.action_fill_normal.colorRef(),
        .action_border = if (s.btn_hot) CardPalette.action_border_hot.colorRef() else CardPalette.action_border_normal.colorRef(),
        .action_text = if (s.btn_hot) CardPalette.action_text_hot.colorRef() else CardPalette.action_text_normal.colorRef(),
        .key_fill = if (s.selected) CardPalette.keycap_fill_selected.colorRef() else CardPalette.keycap_fill_normal.colorRef(),
        .key_border = if (s.selected) CardPalette.keycap_border_selected.colorRef() else CardPalette.keycap_border_normal.colorRef(),
        .key_text = CardPalette.keycap_text.colorRef(),
        .badge_fill = if (s.is_profile)
            (if (s.selected) CardPalette.badge_profile_fill_selected.colorRef() else CardPalette.badge_profile_fill_normal.colorRef())
        else
            (if (s.selected) CardPalette.badge_shared_fill_selected.colorRef() else CardPalette.badge_shared_fill_normal.colorRef()),
        .badge_border = if (s.is_profile) CardPalette.badge_profile_border.colorRef() else CardPalette.badge_shared_border.colorRef(),
        .badge_text = if (s.is_profile) CardPalette.badge_profile_text.colorRef() else CardPalette.badge_shared_text.colorRef(),
    };
}

/// Logical 96-DPI window & breakpoint tokens for the unified Palette shell.
pub const PaletteTokens = struct {
    pub const initial_width: i32 = 620;
    pub const initial_height: i32 = 680;
    pub const minimum_width: i32 = 344;
    pub const compact_width: i32 = 535;
    pub const viewport_capacity: c_int = 68;

    // Shared header tab widths (compact / regular)
    pub const tab_danmaku_compact: i32 = 60;
    pub const tab_danmaku_regular: i32 = 78;
    pub const tab_reaction_compact: i32 = 94;
    pub const tab_reaction_regular: i32 = 108;
    pub const tab_shortcuts_compact: i32 = 76;
    pub const tab_shortcuts_regular: i32 = 92;
    pub const support_menu_compact: i32 = 76;
    pub const support_menu_regular: i32 = 92;

    // Danmaku toolbar & footer widths
    pub const mode_combo_w: i32 = 136;
    pub const profile_menu_compact: i32 = 88;
    pub const profile_menu_regular: i32 = 94;
    pub const count_label_compact: i32 = 54;
    pub const count_label_regular: i32 = 68;
    pub const add_item_compact: i32 = 84;
    pub const add_item_regular: i32 = 88;
    pub const clear_search_w: i32 = 26;
    pub const scope_filter_regular: i32 = 94;
    pub const sort_combo_regular: i32 = 130;
    pub const insert_button_regular: i32 = 180;
    pub const edit_item_regular: i32 = 72;
    pub const assign_item_regular: i32 = 92;
    pub const item_menu_regular: i32 = 74;
    pub const mode_drop_h: i32 = 160;
    pub const profile_drop_h: i32 = 216;
    pub const scope_drop_h: i32 = 120;
    pub const sort_drop_h: i32 = 140;

    // Reaction tab control widths & dropdown heights
    pub const reaction_menu_w: i32 = 132;
    pub const reaction_kind_compact: i32 = 124;
    pub const reaction_kind_regular: i32 = 142;
    pub const reaction_count_compact: i32 = 76;
    pub const reaction_count_regular: i32 = 100;
    pub const reaction_interval_compact: i32 = 104;
    pub const reaction_interval_regular: i32 = 112;
    pub const reaction_kind_drop_h: i32 = 184;
    pub const reaction_count_drop_h: i32 = 164;
    pub const reaction_interval_drop_h: i32 = 208;
    pub const reaction_start_w: i32 = 184;
    pub const reaction_stop_w: i32 = 58;
    pub const reaction_save_w: i32 = 116;
    pub const reaction_load_w: i32 = 104;
};

/// Logical 96-DPI tokens for the Palette Shortcuts tab.
pub const ShortcutTokens = struct {
    pub const input_max_w: i32 = 166;
    pub const state_w: i32 = 68;
    pub const instructions_min_h: i32 = 34;
    pub const save_w: i32 = 142;
    pub const reset_w: i32 = 132;
    pub const discard_compact_w: i32 = 116;
    pub const discard_regular_w: i32 = 104;
};

/// Logical 96-DPI tokens for the floating ReactionProgress overlay.
pub const OverlayTokens = struct {
    pub const width: i32 = 400;
    pub const min_height: i32 = 230;
    pub const anchor_margin: i32 = 20;
    pub const stop_button_w: i32 = 120;
    pub const hint_min_h: i32 = 38;
    pub const summary_min_h: i32 = 92;
};

/// Logical 96-DPI tokens for the transient StatusTip toast.
pub const StatusTipTokens = struct {
    pub const max_width: i32 = 430;
};

/// Logical 96-DPI tokens for the modal library Editor dialog.
pub const EditorTokens = struct {
    pub const min_width: i32 = 344;
    pub const viewport_capacity: c_int = 14;
    pub const action_button_w: i32 = 112;
    pub const choice_label_min_h: i32 = 38;
    pub const link_details_min_h: i32 = 100;
    pub const status_min_h: i32 = 32;
    pub const combo_slot_drop_h: i32 = 120;
    pub const combo_scope_drop_h: i32 = 140;
};

/// Logical 96-DPI metrics for the 2-line owner-draw danmaku card.
pub const CardTokens = struct {
    pub const min_height: i32 = 52;
    pub const line_pad_total: i32 = 20;
    pub const pad_left: i32 = 12;
    pub const pad_right: i32 = 10;
    pub const pad_top: i32 = 6;
    pub const pad_bottom: i32 = 6;
    pub const row_gap: i32 = 2;
    pub const accent_width: i32 = 3;

    pub const min_action_row_width: i32 = 180;
    pub const min_action_row_height: i32 = 24;
    pub const action_width: i32 = 54;
    pub const action_max_height: i32 = 26;
    pub const action_margin_right: i32 = 8;
    pub const action_gap: i32 = 10;
    pub const action_radius: i32 = 6;

    pub const key_pad_x: i32 = 6;
    pub const key_gap: i32 = 8;
    pub const key_max_height: i32 = 18;
    pub const key_min_name_budget: i32 = 64;
    pub const key_radius: i32 = 4;

    pub const badge_pad_x: i32 = 6;
    pub const badge_gap: i32 = 8;
    pub const badge_max_width: i32 = 116;
    pub const badge_min_width: i32 = 24;
    pub const badge_max_height: i32 = 18;
    pub const badge_min_avail: i32 = 76;
    pub const badge_min_name_w: i32 = 44;
    pub const badge_radius: i32 = 8;
};

pub const Box = struct {
    left: i32 = 0,
    top: i32 = 0,
    right: i32 = 0,
    bottom: i32 = 0,

    pub fn isNonEmpty(self: Box) bool {
        return self.right > self.left and self.bottom > self.top;
    }

    pub fn contains(self: Box, x: i32, y: i32) bool {
        return self.isNonEmpty() and x >= self.left and x < self.right and y >= self.top and y < self.bottom;
    }
};

pub const CardGeometry = struct {
    content_left: i32,
    content_right: i32,
    name_rc: Box,
    badge_rc: ?Box,
    key_rc: ?Box,
    body_rc: Box,
};

pub fn cardHeightPx(dpi: anytype, font_line_height_px: i32) i32 {
    const line_h = @max(font_line_height_px, dpi.pixels(16));
    return @max(dpi.pixels(CardTokens.min_height), line_h * 2 + dpi.pixels(CardTokens.line_pad_total));
}

pub fn computeActionButtonBox(dpi: anytype, item_rc: Box) Box {
    const item_w = item_rc.right - item_rc.left;
    const item_h = item_rc.bottom - item_rc.top;
    if (item_w < dpi.pixels(CardTokens.min_action_row_width) or item_h < dpi.pixels(CardTokens.min_action_row_height)) {
        return .{};
    }
    const btn_w = dpi.pixels(CardTokens.action_width);
    const btn_h = @min(dpi.pixels(CardTokens.action_max_height), item_h - dpi.pixels(10));
    const right = item_rc.right - dpi.pixels(CardTokens.action_margin_right);
    const left = right - btn_w;
    const top = item_rc.top + @divTrunc(item_h - btn_h, 2);
    return .{
        .left = left,
        .top = top,
        .right = right,
        .bottom = top + btn_h,
    };
}

/// Pure card layout calculator: unconditionally reserves the right-edge quick-insert column
/// so hovering or selecting never shifts badges, shortcuts, or text; places the streamer/shared
/// badge immediately after the danmaku name; and aligns the shortcut keycap in a fixed right column.
pub fn computeCardGeometry(
    dpi: anytype,
    rc: Box,
    btn_rc: Box,
    raw_name_w: i32,
    raw_badge_w: i32,
    raw_key_w: i32,
) ?CardGeometry {
    const pad_left = dpi.pixels(CardTokens.pad_left);
    const pad_top = dpi.pixels(CardTokens.pad_top);
    const pad_bottom = dpi.pixels(CardTokens.pad_bottom);
    const row_gap = dpi.pixels(CardTokens.row_gap);
    const content_left = rc.left + pad_left;
    const has_action_col = btn_rc.right > btn_rc.left;
    const content_right = if (has_action_col)
        btn_rc.left - dpi.pixels(CardTokens.action_gap)
    else
        rc.right - dpi.pixels(CardTokens.pad_right);
    if (content_right <= content_left + dpi.pixels(20)) return null;

    const inner_h = @max(4, (rc.bottom - 1 - pad_bottom) - (rc.top + pad_top) - row_gap);
    const row1_h = @divTrunc(inner_h, 2);
    const row1_top = rc.top + pad_top;
    const row1_bottom = row1_top + row1_h;
    const row2_top = row1_bottom + row_gap;
    const row2_bottom = rc.bottom - 1 - pad_bottom;

    var row1_right = content_right;
    var key_rc: ?Box = null;
    if (raw_key_w > 0) {
        const key_pad_x = dpi.pixels(CardTokens.key_pad_x);
        const key_w = raw_key_w + key_pad_x * 2;
        if (row1_right - key_w > content_left + dpi.pixels(CardTokens.key_min_name_budget)) {
            const key_h = @min(row1_h, dpi.pixels(CardTokens.key_max_height));
            const key_top = row1_top + @divTrunc(row1_h - key_h, 2);
            key_rc = .{
                .left = row1_right - key_w,
                .top = key_top,
                .right = row1_right,
                .bottom = key_top + key_h,
            };
            row1_right = key_rc.?.left - dpi.pixels(CardTokens.key_gap);
        }
    }

    const avail_left_w = @max(0, row1_right - content_left);
    const badge_pad_x = dpi.pixels(CardTokens.badge_pad_x);
    const badge_gap = dpi.pixels(CardTokens.badge_gap);
    var badge_w: i32 = 0;
    if (raw_badge_w > 0 and avail_left_w > dpi.pixels(CardTokens.badge_min_avail)) {
        const max_badge_w = @min(dpi.pixels(CardTokens.badge_max_width), @divTrunc(avail_left_w, 3));
        const candidate_w = @min(raw_badge_w + badge_pad_x * 2, max_badge_w);
        if (candidate_w >= dpi.pixels(CardTokens.badge_min_width) and
            avail_left_w >= candidate_w + badge_gap + dpi.pixels(CardTokens.badge_min_name_w))
        {
            badge_w = candidate_w;
        }
    }

    const name_max_w = if (badge_w > 0) @max(0, avail_left_w - badge_gap - badge_w) else avail_left_w;
    const name_draw_w = @min(@max(0, raw_name_w), name_max_w);
    const name_rc: Box = .{
        .left = content_left,
        .top = row1_top,
        .right = content_left + name_draw_w,
        .bottom = row1_bottom,
    };

    var badge_rc: ?Box = null;
    if (badge_w > 0) {
        const badge_h = @min(row1_h, dpi.pixels(CardTokens.badge_max_height));
        const badge_top = row1_top + @divTrunc(row1_h - badge_h, 2);
        const badge_left = name_rc.right + badge_gap;
        badge_rc = .{
            .left = badge_left,
            .top = badge_top,
            .right = badge_left + badge_w,
            .bottom = badge_top + badge_h,
        };
    }

    return .{
        .content_left = content_left,
        .content_right = content_right,
        .name_rc = name_rc,
        .badge_rc = badge_rc,
        .key_rc = key_rc,
        .body_rc = .{ .left = content_left, .top = row2_top, .right = content_right, .bottom = row2_bottom },
    };
}

test "Rgb.colorRef packs Win32 COLORREF in BGR order" {
    try std.testing.expectEqual(@as(u32, 0x00C06700), CardPalette.accent_focused.colorRef());
    try std.testing.expectEqual(@as(u32, 0x00FFFFFF), CardPalette.action_fill_normal.colorRef());
}

test "resolveCardColors respects high-contrast system roles and normal semantic tokens" {
    const sys: SystemCardColors = .{
        .window_bg = 0x000000,
        .window_text = 0xFFFFFF,
        .highlight = 0xFF0000,
        .highlight_text = 0x00FFFF,
        .shadow = 0x808080,
    };
    const hc_sel = resolveCardColors(sys, .{ .high_contrast = true, .selected = true, .btn_hot = true });
    try std.testing.expectEqual(sys.highlight, hc_sel.bg);
    try std.testing.expectEqual(sys.highlight_text, hc_sel.title);
    try std.testing.expectEqual(sys.highlight_text, hc_sel.action_text);
    try std.testing.expectEqual(sys.window_text, hc_sel.action_border);

    const normal_sel = resolveCardColors(sys, .{ .selected = true, .list_focused = true, .is_profile = true, .btn_hot = true });
    try std.testing.expectEqual(CardPalette.bg_selected_focused.colorRef(), normal_sel.bg);
    try std.testing.expectEqual(CardPalette.accent_focused.colorRef(), normal_sel.accent);
    try std.testing.expectEqual(CardPalette.badge_profile_fill_selected.colorRef(), normal_sel.badge_fill);
    try std.testing.expectEqual(CardPalette.action_fill_hot.colorRef(), normal_sel.action_fill);

    const normal_zebra = resolveCardColors(sys, .{ .zebra = true, .is_profile = false });
    try std.testing.expectEqual(CardPalette.bg_zebra.colorRef(), normal_zebra.bg);
    try std.testing.expectEqual(CardPalette.badge_shared_fill_normal.colorRef(), normal_zebra.badge_fill);
}

test "computeCardGeometry preserves left alignment, badge trailing, fixed right columns, and non-overlap" {
    const MockDpi = struct {
        scale: i32,
        pub fn pixels(self: @This(), dip: i32) i32 {
            return @divFloor(dip * self.scale + 48, 96);
        }
    };
    const dpi: MockDpi = .{ .scale = 96 };
    const rc: Box = .{ .left = 0, .top = 0, .right = 540, .bottom = cardHeightPx(dpi, 16) };
    const btn_rc = computeActionButtonBox(dpi, rc);
    try std.testing.expect(btn_rc.isNonEmpty());

    const with_key = computeCardGeometry(dpi, rc, btn_rc, 48, 36, 72) orelse return error.MissingCardGeometry;
    const without_key = computeCardGeometry(dpi, rc, btn_rc, 48, 36, 0) orelse return error.MissingCardGeometry;
    try std.testing.expectEqual(with_key.content_left, with_key.name_rc.left);
    try std.testing.expectEqual(with_key.name_rc.left, with_key.body_rc.left);
    try std.testing.expectEqual(with_key.content_right, without_key.content_right);
    try std.testing.expect(with_key.content_right < btn_rc.left);
    try std.testing.expect(with_key.name_rc.bottom < with_key.body_rc.top);

    const key_rc = with_key.key_rc orelse return error.MissingKeyRect;
    try std.testing.expectEqual(with_key.content_right, key_rc.right);
    try std.testing.expect(without_key.key_rc == null);

    const badge_with = with_key.badge_rc orelse return error.MissingBadgeRect;
    const badge_without = without_key.badge_rc orelse return error.MissingBadgeRect;
    try std.testing.expectEqual(badge_with, badge_without);
    try std.testing.expect(badge_with.left > with_key.name_rc.right);
    try std.testing.expect(badge_with.right < key_rc.left);

    // Long name truncates cleanly without overlapping badge or keycap.
    const long_name = computeCardGeometry(dpi, rc, btn_rc, 900, 64, 72) orelse return error.MissingCardGeometry;
    try std.testing.expect(long_name.name_rc.right < long_name.badge_rc.?.left);
    try std.testing.expect(long_name.badge_rc.?.right < long_name.key_rc.?.left);

    // Narrow card below action-column threshold drops action button without crashing.
    const narrow: Box = .{ .left = 0, .top = 0, .right = 150, .bottom = 52 };
    const narrow_btn = computeActionButtonBox(dpi, narrow);
    try std.testing.expect(!narrow_btn.isNonEmpty());
    const narrow_geom = computeCardGeometry(dpi, narrow, narrow_btn, 40, 30, 0) orelse return error.MissingCardGeometry;
    try std.testing.expect(narrow_geom.name_rc.right <= narrow_geom.content_right);
}
