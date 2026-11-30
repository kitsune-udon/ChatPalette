const std = @import("std");
const windows = @import("desktop_win");
const win = windows.api;

pub const MenuSource = enum { tray, palette, management };

const ui_contract = @import("ui_contract");
pub const menu_open = ui_contract.menu_open;
pub const menu_quit = ui_contract.menu_quit;
pub const menu_restart = ui_contract.menu_restart;
pub const menu_manage = ui_contract.menu_manage;
pub const menu_keys = ui_contract.menu_keys;
pub const menu_help = ui_contract.menu_help;
pub const menu_diag = ui_contract.menu_diag;
pub const menu_import = ui_contract.menu_import;
pub const menu_export = ui_contract.menu_export;
pub const menu_capture = ui_contract.menu_capture;
pub const menu_check = ui_contract.menu_check;
pub const menu_reaction_result = ui_contract.menu_reaction_result;

pub const Tray = struct {
    installed: bool = false,
    last_tip: [128]u16 = @splat(0),
    last_tip_len: usize = 0,

    fn iconData(window: win.HWND) windows.NOTIFYICONDATAW {
        var icon: windows.NOTIFYICONDATAW = .{};
        icon.cbSize = @sizeOf(windows.NOTIFYICONDATAW);
        icon.hWnd = window;
        icon.uID = 1;
        return icon;
    }

    pub fn formatTip(profile_name: ?[]const u8, dest: []u16) usize {
        const prefix = windows.wide("ChatPalette：");
        @memcpy(dest[0..prefix.len], prefix);
        windows.copyText(dest[prefix.len..], profile_name orelse "配信者未選択");
        return std.mem.indexOfScalar(u16, dest, 0) orelse dest.len;
    }

    pub fn install(self: *Tray, window: win.HWND, callback_message: win.UINT, profile_name: ?[]const u8) void {
        var icon = iconData(window);
        icon.uFlags = windows.NIF_ICON | windows.NIF_TIP | windows.NIF_MESSAGE;
        icon.uCallbackMessage = callback_message;
        icon.hIcon = win.LoadIconW(null, @ptrFromInt(32512));
        const len = formatTip(profile_name, &icon.szTip);
        const added = windows.Shell_NotifyIconW(windows.NIM_ADD, &icon) != 0;
        const ok = added or (self.installed and windows.Shell_NotifyIconW(windows.NIM_MODIFY, &icon) != 0);
        self.installed = ok;
        if (ok) {
            @memcpy(self.last_tip[0..len], icon.szTip[0..len]);
            self.last_tip_len = len;
        }
    }

    pub fn refresh(self: *Tray, window: win.HWND, profile_name: ?[]const u8) void {
        if (!self.installed) return;
        var tip: [128]u16 = @splat(0);
        const len = formatTip(profile_name, &tip);
        if (len == self.last_tip_len and std.mem.eql(u16, self.last_tip[0..len], tip[0..len])) return;
        var icon = iconData(window);
        icon.uFlags = windows.NIF_TIP;
        @memcpy(icon.szTip[0..tip.len], &tip);
        if (windows.Shell_NotifyIconW(windows.NIM_MODIFY, &icon) != 0) {
            @memcpy(self.last_tip[0..len], tip[0..len]);
            self.last_tip_len = len;
        }
    }

    pub fn announceBusyRecall(self: *const Tray, window: win.HWND, message: []const u8) bool {
        if (!self.installed) return false;
        var icon = iconData(window);
        icon.uFlags = windows.NIF_INFO;
        windows.copyText(&icon.szInfo, message);
        return windows.Shell_NotifyIconW(windows.NIM_MODIFY, &icon) != 0;
    }

    pub fn remove(self: *Tray, window: win.HWND) void {
        if (!self.installed) return;
        var icon = iconData(window);
        _ = windows.Shell_NotifyIconW(windows.NIM_DELETE, &icon);
        self.installed = false;
        self.last_tip_len = 0;
    }
};

pub fn buildContextMenu(source: MenuSource) ?win.HMENU {
    const menu = win.CreatePopupMenu() orelse return null;
    if (source == .tray) {
        _ = win.AppendMenuW(menu, win.MF_STRING, menu_open, windows.wide("ChatPaletteを開く"));
        _ = win.AppendMenuW(menu, win.MF_STRING, menu_manage, windows.wide("弾幕を管理…"));
        _ = win.AppendMenuW(menu, win.MF_SEPARATOR, 0, null);
    }
    _ = win.AppendMenuW(menu, win.MF_STRING, menu_keys, windows.wide("ショートカットを管理…"));
    if (source != .palette) {
        _ = win.AppendMenuW(menu, win.MF_SEPARATOR, 0, null);
        _ = win.AppendMenuW(menu, win.MF_STRING, menu_capture, windows.wide("リアクション：① ボタンを登録…"));
        _ = win.AppendMenuW(menu, win.MF_STRING, menu_check, windows.wide("リアクション：② 送らずに確認"));
        _ = win.AppendMenuW(menu, win.MF_STRING, menu_reaction_result, windows.wide("リアクションの実行結果"));
    }
    _ = win.AppendMenuW(menu, win.MF_SEPARATOR, 0, null);
    _ = win.AppendMenuW(menu, win.MF_STRING, menu_help, windows.wide("使い方"));
    _ = win.AppendMenuW(menu, win.MF_STRING, menu_diag, windows.wide("診断情報"));
    _ = win.AppendMenuW(menu, win.MF_SEPARATOR, 0, null);
    _ = win.AppendMenuW(menu, win.MF_STRING, menu_import, windows.wide("ユーザーデータをインポート…"));
    _ = win.AppendMenuW(menu, win.MF_STRING, menu_export, windows.wide("ユーザーデータをエクスポート…"));
    _ = win.AppendMenuW(menu, win.MF_SEPARATOR, 0, null);
    _ = win.AppendMenuW(menu, win.MF_STRING, menu_restart, windows.wide("アプリを再起動"));
    _ = win.AppendMenuW(menu, win.MF_STRING, menu_quit, windows.wide("終了"));
    return menu;
}

pub fn chooseContextMenu(parent: win.HWND, source: MenuSource, anchor: win.HWND) u16 {
    const menu = buildContextMenu(source) orelse return 0;
    defer _ = win.DestroyMenu(menu);
    return @intCast(windows.trackAnchoredPopupMenu(parent, anchor, menu, win.TPM_RIGHTBUTTON));
}

pub fn chooseReactionMenu(parent: win.HWND, anchor: win.HWND) u16 {
    const menu = win.CreatePopupMenu() orelse return 0;
    defer _ = win.DestroyMenu(menu);
    _ = win.AppendMenuW(menu, win.MF_STRING, menu_capture, windows.wide("① ボタンを登録…"));
    _ = win.AppendMenuW(menu, win.MF_STRING, menu_check, windows.wide("② 送らずに確認"));
    _ = win.AppendMenuW(menu, win.MF_SEPARATOR, 0, null);
    _ = win.AppendMenuW(menu, win.MF_STRING, menu_reaction_result, windows.wide("リアクションの実行結果"));
    return @intCast(windows.trackAnchoredPopupMenu(parent, anchor, menu, win.TPM_RIGHTBUTTON));
}
