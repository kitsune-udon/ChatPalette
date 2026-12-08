//! Owner-draw renderer and hit-test geometry helpers for 2-line Danmaku cards.
//! All normal-mode colors and layout metrics flow strictly from `desktop_core.ui_tokens`;
//! high-contrast mode resolves exclusively from Win32 `GetSysColor` roles.
const windows = @import("desktop_win");
const ui_tokens = @import("desktop_core").ui_tokens;
const model = @import("palette_model.zig");
const win = windows.api;

pub const CardPalette = ui_tokens.CardPalette;
pub const CardTokens = ui_tokens.CardTokens;
pub const Box = ui_tokens.Box;
pub const CardGeometry = ui_tokens.CardGeometry;

pub const CardRenderContext = struct {
    dpi: windows.Dpi,
    font: windows.GuiFont,
    list_hwnd: win.HWND,
    rows: []const model.Row,
    shortcut_labels: ?*const model.ShortcutLabels,
    published_profile_name: []const u8,
    saved_pending: bool,
    hover_index: ?usize,
    hover_insert: bool,
    can_quick_insert: bool,
};

pub fn cardHeightPx(dpi: windows.Dpi, font_line_height_px: i32) i32 {
    return ui_tokens.cardHeightPx(dpi, font_line_height_px);
}

pub fn toBox(rc: win.RECT) Box {
    return .{ .left = rc.left, .top = rc.top, .right = rc.right, .bottom = rc.bottom };
}

pub fn toRect(box: Box) win.RECT {
    return .{ .left = box.left, .top = box.top, .right = box.right, .bottom = box.bottom };
}

pub fn insertActionRect(dpi: windows.Dpi, item_rect: win.RECT) win.RECT {
    return toRect(ui_tokens.computeActionButtonBox(dpi, toBox(item_rect)));
}

pub fn pointInRect(rect: win.RECT, x: i32, y: i32) bool {
    return toBox(rect).contains(x, y);
}

fn measureWideWidth(hdc: win.HDC, text: []const u16) i32 {
    if (text.len == 0) return 0;
    var rc: win.RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
    _ = win.DrawTextW(hdc, text.ptr, @intCast(text.len), &rc, win.DT_CALCRECT | win.DT_SINGLELINE | win.DT_NOPREFIX);
    return rc.right - rc.left;
}

fn fillSolidRect(hdc: win.HDC, rect: *const win.RECT, color: win.COLORREF) void {
    const prev = win.SetDCBrushColor(hdc, color);
    defer _ = win.SetDCBrushColor(hdc, prev);
    const brush: win.HBRUSH = @ptrCast(win.GetStockObject(win.DC_BRUSH));
    _ = win.FillRect(hdc, rect, brush);
}

fn drawRoundedBox(hdc: win.HDC, rect: win.RECT, fill: win.COLORREF, border: win.COLORREF, radius: i32) void {
    const old_brush = win.SelectObject(hdc, win.GetStockObject(win.DC_BRUSH));
    defer _ = win.SelectObject(hdc, old_brush);
    const old_pen = win.SelectObject(hdc, win.GetStockObject(win.DC_PEN));
    defer _ = win.SelectObject(hdc, old_pen);
    const prev_fill = win.SetDCBrushColor(hdc, fill);
    defer _ = win.SetDCBrushColor(hdc, prev_fill);
    const prev_pen = win.SetDCPenColor(hdc, border);
    defer _ = win.SetDCPenColor(hdc, prev_pen);
    _ = win.RoundRect(hdc, rect.left, rect.top, rect.right, rect.bottom, radius, radius);
}

pub fn drawCardItem(ctx: CardRenderContext, dis: *const win.DRAWITEMSTRUCT) void {
    const hdc = dis.hDC;
    const rc = dis.rcItem;
    if (hdc == null or rc.right <= rc.left or rc.bottom <= rc.top) return;

    const high_contrast = windows.isHighContrast();
    const base_bg = win.GetSysColor(win.COLOR_WINDOW);
    if (ctx.saved_pending or dis.itemID >= ctx.rows.len) {
        fillSolidRect(hdc, &rc, base_bg);
        return;
    }
    const idx: usize = dis.itemID;
    const row = ctx.rows[idx];
    const shortcuts = ctx.shortcut_labels orelse {
        fillSolidRect(hdc, &rc, base_bg);
        return;
    };

    const dpi = ctx.dpi;
    const selected = (dis.itemState & win.ODS_SELECTED) != 0;
    const list_focused = win.GetFocus() == ctx.list_hwnd;
    const hovered = ctx.hover_index != null and ctx.hover_index.? == idx;
    const btn_box = ui_tokens.computeActionButtonBox(dpi, toBox(rc));
    const btn_rect = toRect(btn_box);
    const show_btn = (hovered or selected) and ctx.can_quick_insert and btn_box.isNonEmpty();
    const btn_hot = show_btn and hovered and ctx.hover_insert;
    const colors = ui_tokens.resolveCardColors(.{
        .window_bg = base_bg,
        .window_text = win.GetSysColor(win.COLOR_WINDOWTEXT),
        .highlight = win.GetSysColor(win.COLOR_HIGHLIGHT),
        .highlight_text = win.GetSysColor(win.COLOR_HIGHLIGHTTEXT),
        .shadow = win.GetSysColor(win.COLOR_3DSHADOW),
    }, .{
        .high_contrast = high_contrast,
        .selected = selected,
        .list_focused = list_focused,
        .hovered = hovered,
        .zebra = (idx & 1) == 1,
        .btn_hot = btn_hot,
        .is_profile = row.profile_id.len != 0,
    });

    fillSolidRect(hdc, &rc, colors.bg);

    const sep_rect: win.RECT = .{ .left = rc.left, .top = rc.bottom - 1, .right = rc.right, .bottom = rc.bottom };
    fillSolidRect(hdc, &sep_rect, colors.divider);

    if (selected or (high_contrast and hovered)) {
        const accent_w = @max(2, dpi.pixels(CardTokens.accent_width));
        const accent_rect: win.RECT = .{ .left = rc.left, .top = rc.top, .right = rc.left + accent_w, .bottom = rc.bottom - 1 };
        fillSolidRect(hdc, &accent_rect, colors.accent);
    }

    const old_bk = win.SetBkMode(hdc, win.TRANSPARENT);
    defer _ = win.SetBkMode(hdc, old_bk);
    const old_color = win.SetTextColor(hdc, colors.title);
    defer _ = win.SetTextColor(hdc, old_color);
    const old_font = win.SelectObject(hdc, win.gdiObj(ctx.font.handle));
    defer _ = win.SelectObject(hdc, old_font);

    if (show_btn) {
        drawRoundedBox(hdc, btn_rect, colors.action_fill, colors.action_border, dpi.pixels(CardTokens.action_radius));
        _ = win.SelectObject(hdc, win.gdiObj(ctx.font.caption orelse ctx.font.handle));
        _ = win.SetTextColor(hdc, colors.action_text);
        var label_rc = btn_rect;
        const insert_w = windows.wide("入力");
        _ = win.DrawTextW(hdc, insert_w.ptr, @intCast(insert_w.len), &label_rc, win.DT_CENTER | win.DT_VCENTER | win.DT_SINGLELINE | win.DT_NOPREFIX);
    }

    const caption_font = ctx.font.caption orelse ctx.font.handle;
    const title_font = ctx.font.body_bold orelse ctx.font.heading orelse ctx.font.handle;

    const shortcut_raw = shortcuts.forRow(row);
    var key_buf: [48]u16 = undefined;
    var key_pos: usize = 0;
    var raw_key_w: i32 = 0;
    if (shortcut_raw.len != 0) {
        windows.appendText(&key_buf, &key_pos, shortcut_raw);
        _ = win.SelectObject(hdc, win.gdiObj(caption_font));
        raw_key_w = measureWideWidth(hdc, key_buf[0..key_pos]);
    }

    var name_buf: [256]u16 = undefined;
    var name_pos: usize = 0;
    windows.appendText(&name_buf, &name_pos, row.item.name);
    _ = win.SelectObject(hdc, win.gdiObj(title_font));
    const raw_name_w = measureWideWidth(hdc, name_buf[0..name_pos]);

    var badge_buf: [128]u16 = undefined;
    var badge_pos: usize = 0;
    if (row.profile_id.len == 0) {
        windows.appendWide(&badge_buf, &badge_pos, windows.wide("共通"));
    } else {
        windows.appendText(&badge_buf, &badge_pos, ctx.published_profile_name);
    }
    var raw_badge_w: i32 = 0;
    if (badge_pos != 0) {
        _ = win.SelectObject(hdc, win.gdiObj(caption_font));
        raw_badge_w = measureWideWidth(hdc, badge_buf[0..badge_pos]);
    }

    const geom = ui_tokens.computeCardGeometry(dpi, toBox(rc), btn_box, raw_name_w, raw_badge_w, raw_key_w) orelse return;
    const key_pad_x = dpi.pixels(CardTokens.key_pad_x);
    const badge_pad_x = dpi.pixels(CardTokens.badge_pad_x);

    if (geom.key_rc) |key_box| {
        const key_rc = toRect(key_box);
        drawRoundedBox(hdc, key_rc, colors.key_fill, colors.key_border, dpi.pixels(CardTokens.key_radius));
        _ = win.SelectObject(hdc, win.gdiObj(caption_font));
        _ = win.SetTextColor(hdc, colors.key_text);
        var key_text_rc: win.RECT = .{
            .left = key_rc.left + key_pad_x,
            .top = key_rc.top,
            .right = key_rc.right - key_pad_x,
            .bottom = key_rc.bottom,
        };
        _ = win.DrawTextW(hdc, &key_buf, @intCast(key_pos), &key_text_rc, win.DT_CENTER | win.DT_VCENTER | win.DT_SINGLELINE | win.DT_NOPREFIX);
    }

    _ = win.SelectObject(hdc, win.gdiObj(title_font));
    _ = win.SetTextColor(hdc, colors.title);
    var name_rc = toRect(geom.name_rc);
    _ = win.DrawTextW(hdc, &name_buf, @intCast(name_pos), &name_rc, win.DT_LEFT | win.DT_VCENTER | win.DT_SINGLELINE | win.DT_NOPREFIX | win.DT_END_ELLIPSIS);

    if (geom.badge_rc) |badge_box| {
        const badge_rc = toRect(badge_box);
        drawRoundedBox(hdc, badge_rc, colors.badge_fill, colors.badge_border, dpi.pixels(CardTokens.badge_radius));
        _ = win.SelectObject(hdc, win.gdiObj(caption_font));
        _ = win.SetTextColor(hdc, colors.badge_text);
        var badge_text_rc: win.RECT = .{
            .left = badge_rc.left + badge_pad_x,
            .top = badge_rc.top,
            .right = badge_rc.right - badge_pad_x,
            .bottom = badge_rc.bottom,
        };
        _ = win.DrawTextW(hdc, &badge_buf, @intCast(badge_pos), &badge_text_rc, win.DT_CENTER | win.DT_VCENTER | win.DT_SINGLELINE | win.DT_NOPREFIX | win.DT_END_ELLIPSIS);
    }

    var body_buf: [384]u16 = undefined;
    var body_pos: usize = 0;
    windows.appendText(&body_buf, &body_pos, row.item.text);
    _ = win.SelectObject(hdc, win.gdiObj(ctx.font.handle));
    _ = win.SetTextColor(hdc, colors.body);
    var body_rc = toRect(geom.body_rc);
    _ = win.DrawTextW(hdc, &body_buf, @intCast(body_pos), &body_rc, win.DT_LEFT | win.DT_VCENTER | win.DT_SINGLELINE | win.DT_NOPREFIX | win.DT_END_ELLIPSIS);
}
