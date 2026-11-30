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
pub const document_class = wide("ChatPalette.Document");
pub const reaction_progress_class = wide("ChatPalette.ReactionProgress");
pub const status_tip_class = wide("ChatPalette.StatusTip");
pub const modeless_document_property = wide("ChatPalette.ModelessDocument");
pub const modal_dialog_property = wide("ChatPalette.ModalDialog");

pub const key_status_id: c_int = 204;
pub const shortcut_ok_id: u16 = 1;
pub const shortcut_reset_id: u16 = 5;
pub const shortcut_edit_base_id = 100;
pub const shortcut_state_base_id = 300;
pub const document_cancel_id: u16 = 2;
pub const document_copy_id: u16 = 3;
pub const document_refresh_id: u16 = 4;
pub const document_edit_id: u16 = 100;
pub const reaction_progress_stop_id: u16 = 1;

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
pub const menu_help: u16 = 6;
pub const menu_diag: u16 = 7;
pub const menu_import: u16 = 8;
pub const menu_export: u16 = 9;
pub const menu_capture: u16 = 10;
pub const menu_check: u16 = 11;
pub const menu_reaction_result: u16 = 12;

pub const wm_app_base: u32 = 0x8000;
pub const wm_tray: u32 = wm_app_base + 2;
pub const wm_advance_reaction: u32 = wm_app_base + 4;
pub const wm_instance_recall: u32 = wm_app_base + 5;
pub const wm_instance_present: u32 = wm_app_base + 6;
pub const wm_palette_manage: u32 = wm_app_base + 12;
pub const wm_palette_support: u32 = wm_app_base + 13;
pub const wm_management_back: u32 = wm_app_base + 21;
pub const wm_management_edit_allowed: u32 = wm_app_base + 23;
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
    undo,
    support,
    back,
    notice,
};
