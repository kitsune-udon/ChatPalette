//! Zero-`@cImport` UI contract shared between Desktop screens and integration test harnesses.
//! Single source of truth for window class names, control IDs, menu IDs, and `WM_APP` message constants.
const std = @import("std");

pub fn wide(comptime text: []const u8) [:0]const u16 {
    return std.unicode.utf8ToUtf16LeStringLiteral(text);
}

pub const instance_class = wide("ChatPalette.Host");
pub const palette_class = wide("ChatPalette.Palette");
pub const management_class = wide("ChatPalette.Management");
pub const management_editor_class = wide("ChatPalette.LibraryEditor");
pub const shortcut_dialog_class = wide("ChatPalette.Shortcuts");
pub const reaction_progress_class = wide("ChatPalette.ReactionProgress");
pub const status_tip_class = wide("ChatPalette.StatusTip");
pub const modal_dialog_property = wide("ChatPalette.ModalDialog");

pub const key_status_id: c_int = 204;
pub const shortcut_ok_id: u16 = 1;
pub const shortcut_reset_id: u16 = 5;
pub const shortcut_edit_base_id = 100;
pub const shortcut_state_base_id = 300;
pub const shortcut_cancel_id: u16 = 2;
pub const reaction_progress_stop_id: u16 = 1;
pub const reaction_progress_summary_id: u16 = 2;

pub const PaletteId = enum(u16) {
    search = 101,
    list,
    insert,
    stop,
    manage,
    support,
    auto_mode,
    profile,
    start,
    reaction_kind,
    reaction_count,
    reaction_interval,
    save_defaults,
    load_defaults,
    link,
    sort,
    reaction_menu,
};

pub const menu_open: u16 = 1;
pub const menu_quit: u16 = 2;
pub const menu_restart: u16 = 3;
pub const menu_manage: u16 = 4;
pub const menu_keys: u16 = 5;
pub const menu_import: u16 = 8;
pub const menu_export: u16 = 9;
pub const menu_capture: u16 = 10;
pub const menu_check: u16 = 11;

pub const wm_app_base: u32 = 0x8000;
pub const wm_tray: u32 = wm_app_base + 2;
pub const wm_instance_recall: u32 = wm_app_base + 5;
pub const wm_instance_present: u32 = wm_app_base + 6;
/// Explicit read-only synchronous host observation query: returns 1 if `app.canEdit()` is true, else 0.
pub const wm_management_edit_allowed: u32 = wm_app_base + 23;
/// Explicit read-only synchronous host observation query: returns packed `ReactionProgressSnapshot`.
pub const wm_reaction_progress_state: u32 = wm_app_base + 24;
pub const wm_management_selection_sync: u32 = wm_app_base + 28;
pub const wm_host_event: u32 = wm_app_base + 30;
pub const wm_viewport_focus_changed: u32 = wm_app_base + 55;
pub const wm_viewport_reflow: u32 = wm_app_base + 56;

pub const EditorId = enum(u16) {
    confirm = 1, // IDOK
    cancel = 2, // IDCANCEL
    name = 220,
    body,
    choice,
};

pub const ManagementId = enum(u16) {
    confirm = @intFromEnum(EditorId.confirm),
    cancel = @intFromEnum(EditorId.cancel),
    name = @intFromEnum(EditorId.name),
    body = @intFromEnum(EditorId.body),
    choice = @intFromEnum(EditorId.choice),
    scope = @intFromEnum(EditorId.choice) + 1,
    list,
    add_profile,
    profile_menu,
    add,
    edit,
    duplicate,
    delete,
    up,
    down,
    move,
    assignment,
    support,
    back,
    notice,
};

/// Structured read-only observation snapshot returned via `wm_reaction_progress_state`.
pub const ReactionProgressPhase = enum(u4) {
    idle = 0,
    starting = 1,
    preparing = 2,
    sending = 3,
    stopping = 4,
    finished = 5,
};

pub const ReactionProgressReason = enum(u8) {
    none = 0,
    completed = 1,
    stopped = 2,
    unknown = 3,
    wrong_window = 4,
    changed = 5,
    not_registered = 6,
    menu_closed = 7,
    unsupported = 8,
    unavailable = 9,
    sync_failed = 10,
    save_failed = 11,
    saved = 12,
    saved_sync_failed = 13,
    ready = 14,
};

pub const ReactionProgressSnapshot = struct {
    phase: ReactionProgressPhase = .idle,
    reason: ReactionProgressReason = .none,
    completed: u16 = 0,
    total: u16 = 0,

    pub fn pack(self: ReactionProgressSnapshot) usize {
        return (@as(usize, @intFromEnum(self.phase)) & 0xF) |
            ((@as(usize, @intFromEnum(self.reason)) & 0xFF) << 4) |
            ((@as(usize, self.completed) & 0xFFFF) << 12) |
            ((@as(usize, self.total) & 0xFFFF) << 28);
    }

    pub fn unpack(raw: usize) ?ReactionProgressSnapshot {
        const phase_raw: u4 = @truncate(raw & 0xF);
        const reason_raw: u8 = @truncate((raw >> 4) & 0xFF);
        const phase = std.meta.intToEnum(ReactionProgressPhase, phase_raw) catch return null;
        const reason = std.meta.intToEnum(ReactionProgressReason, reason_raw) catch return null;
        return .{
            .phase = phase,
            .reason = reason,
            .completed = @truncate((raw >> 12) & 0xFFFF),
            .total = @truncate((raw >> 28) & 0xFFFF),
        };
    }

    comptime {
        if (@bitSizeOf(usize) < 44) @compileError("ReactionProgressSnapshot.pack requires >= 44-bit usize");
    }
};

comptime {
    const wm_ids = [_]u32{
        wm_tray,
        wm_instance_recall,
        wm_instance_present,
        wm_management_edit_allowed,
        wm_reaction_progress_state,
        wm_management_selection_sync,
        wm_host_event,
        wm_viewport_focus_changed,
        wm_viewport_reflow,
    };
    for (wm_ids, 0..) |va, i| {
        if (va < wm_app_base) @compileError("WM_APP message id below wm_app_base");
        for (wm_ids[i + 1 ..]) |vb| {
            if (va == vb) @compileError("duplicate WM_APP message id in ui_contract");
        }
    }
}

/// Single source of truth for primary user-visible UI labels shared by desktop screens, integration tests, and user docs checks.
pub const ui_labels = struct {
    pub const manage_button = "弾幕を管理…";
    pub const reaction_menu_button = "ボタン設定…";
    pub const reaction_start_button = "3秒後にリアクション開始";
    pub const reaction_save_defaults = "既定として保存";
    pub const reaction_load_defaults = "既定に戻す";
    pub const reaction_menu_register = "① ボタンを登録…";
    pub const reaction_menu_check = "② 送らずに確認";
    pub const context_menu_restart = "アプリを再起動";
    pub const context_menu_quit = "終了";
};
