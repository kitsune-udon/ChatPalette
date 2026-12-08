//! Pure, Win32-free UI state models: priority-ordered `FeedbackState` and declarative
//! `PaletteUiProjection` eliminating scattered imperative visibility/enable/banner mutations.
const std = @import("std");

pub const ActiveTab = enum(u8) {
    danmaku,
    reaction,
    shortcuts,
};

pub const DefaultButton = enum(u8) {
    none,
    insert,
    save_keys,
};

/// Fixed-capacity UTF-8 text slot (zero heap allocation, value semantics, safe across snapshot swaps).
pub const TextSlot = struct {
    buf: [512]u8 = undefined,
    len: u16 = 0,

    pub fn set(self: *TextSlot, value: []const u8) void {
        if (value.len == 0) {
            self.len = 0;
            return;
        }
        var n = @min(value.len, self.buf.len);
        if (n < value.len) {
            while (n > 0 and (value[n] & 0xc0) == 0x80) n -= 1;
        }
        @memcpy(self.buf[0..n], value[0..n]);
        self.len = @intCast(n);
    }

    pub fn clear(self: *TextSlot) void {
        self.len = 0;
    }

    pub fn slice(self: *const TextSlot) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn isEmpty(self: *const TextSlot) bool {
        return self.len == 0;
    }
};

/// Single-owner priority-ordered feedback model for the unified Palette chrome.
/// Top alert banner priority:
///   1. `parent_restore_fault` (persists across saves/closes until parent window is re-enabled)
///   2. `refresh_warning`      (persists until list refresh succeeds)
///   3. `operation_error`      (cleared on close, search change, or successful save)
///   4. `validation_alert`     (active on the Shortcuts tab while keys are invalid/duplicate)
/// Bottom status bar priority:
///   1. `channel_lookup`       (while async channel lookup is in flight)
///   2. `status_line`          (normal guidance / completion status)
pub const FeedbackState = struct {
    parent_restore_fault: TextSlot = .{},
    refresh_warning: TextSlot = .{},
    operation_error: TextSlot = .{},
    validation_alert: TextSlot = .{},
    channel_lookup: TextSlot = .{},
    status_line: TextSlot = .{},

    pub fn resolveAlert(self: *const FeedbackState, active_tab: ActiveTab) []const u8 {
        if (!self.parent_restore_fault.isEmpty()) return self.parent_restore_fault.slice();
        if (!self.refresh_warning.isEmpty()) return self.refresh_warning.slice();
        if (!self.operation_error.isEmpty()) return self.operation_error.slice();
        if (active_tab == .shortcuts and !self.validation_alert.isEmpty()) return self.validation_alert.slice();
        return "";
    }

    pub fn resolveStatus(self: *const FeedbackState) []const u8 {
        if (!self.channel_lookup.isEmpty()) return self.channel_lookup.slice();
        return self.status_line.slice();
    }

    pub fn setParentRestoreFault(self: *FeedbackState, text: []const u8) void {
        self.parent_restore_fault.set(text);
    }

    pub fn setRefreshWarning(self: *FeedbackState, text: []const u8) void {
        self.refresh_warning.set(text);
    }

    pub fn setOperationError(self: *FeedbackState, text: []const u8) void {
        self.operation_error.set(text);
    }

    pub fn setValidationAlert(self: *FeedbackState, text: []const u8) void {
        self.validation_alert.set(text);
    }

    pub fn setChannelLookup(self: *FeedbackState, text: []const u8) void {
        self.channel_lookup.set(text);
    }

    pub fn setStatus(self: *FeedbackState, text: []const u8) void {
        self.status_line.set(text);
    }

    /// Commits a successful library/settings mutation without ever clobbering a pending
    /// `parent_restore_fault` or `refresh_warning`.
    pub fn recordSuccess(self: *FeedbackState, status_msg: []const u8) void {
        self.operation_error.clear();
        if (status_msg.len != 0) self.status_line.set(status_msg);
    }

    /// Clears transient user errors when hiding Palette while preserving unresolved faults.
    pub fn clearTransientOnClose(self: *FeedbackState) void {
        self.operation_error.clear();
        self.validation_alert.clear();
        self.channel_lookup.clear();
    }
};

/// Pure snapshot of Palette UI inputs used to derive all control visibility, enabled states,
/// default button ID, and global hotkey capture suspension in one deterministic pass.
pub const PaletteUiInput = struct {
    active_tab: ActiveTab = .danmaku,
    window_visible: bool = false,
    window_foreground: bool = false,
    auto_mode: bool = true,
    scope_failed: bool = false,
    refresh_failed: bool = false,
    operations_allowed: bool = true,
    stop_active: bool = false,
    is_refreshing: bool = false,
    is_resetting_search: bool = false,
    items_pending: bool = false,
    has_storage: bool = false,
    is_editing_library: bool = false,
    has_selection: bool = false,
    has_search_text: bool = false,
    search_hint_active: bool = false,
    shortcut_edit_focused: bool = false,
    shortcuts_dirty: bool = false,
    shortcuts_valid: bool = true,
    shortcuts_busy: bool = false,
};

pub const PaletteUiProjection = struct {
    active_tab: ActiveTab = .danmaku,
    danmaku_visible: bool = true,
    reaction_visible: bool = false,
    shortcuts_visible: bool = false,
    search_hint_visible: bool = false,

    profile_combo_enabled: bool = false,
    clear_search_enabled: bool = false,
    quick_insert_enabled: bool = false,
    insert_enabled: bool = false,
    profile_menu_enabled: bool = false,
    add_item_enabled: bool = false,
    edit_item_enabled: bool = false,
    assign_item_enabled: bool = false,
    item_menu_enabled: bool = false,

    reaction_start_enabled: bool = true,
    reaction_stop_enabled: bool = false,
    reaction_save_defaults_enabled: bool = true,

    shortcuts_save_enabled: bool = false,
    shortcuts_discard_enabled: bool = false,

    default_button: DefaultButton = .insert,
    key_capture_suspended: bool = false,
};

pub fn derivePaletteProjection(in: PaletteUiInput) PaletteUiProjection {
    const commands_available = in.operations_allowed and !in.is_refreshing and !in.is_resetting_search and !in.items_pending;
    const can_quick_insert = commands_available and !in.refresh_failed;
    const can_insert = can_quick_insert and in.has_selection;
    const can_edit = can_quick_insert and !in.is_editing_library and in.has_storage;
    const can_edit_item = can_edit and can_insert;

    return .{
        .active_tab = in.active_tab,
        .danmaku_visible = in.active_tab == .danmaku,
        .reaction_visible = in.active_tab == .reaction,
        .shortcuts_visible = in.active_tab == .shortcuts,
        .search_hint_visible = in.active_tab == .danmaku and in.search_hint_active,

        .profile_combo_enabled = !in.auto_mode and !in.scope_failed,
        .clear_search_enabled = in.has_search_text,
        .quick_insert_enabled = can_quick_insert,
        .insert_enabled = can_insert,
        .profile_menu_enabled = can_edit,
        .add_item_enabled = can_edit,
        .edit_item_enabled = can_edit_item,
        .assign_item_enabled = can_edit_item,
        .item_menu_enabled = can_edit_item,

        .reaction_start_enabled = commands_available,
        .reaction_stop_enabled = in.stop_active,
        .reaction_save_defaults_enabled = commands_available,

        .shortcuts_save_enabled = !in.shortcuts_busy and in.shortcuts_dirty and in.shortcuts_valid,
        .shortcuts_discard_enabled = !in.shortcuts_busy and in.shortcuts_dirty,

        .default_button = switch (in.active_tab) {
            .danmaku => .insert,
            .shortcuts => .save_keys,
            .reaction => .none,
        },
        .key_capture_suspended = in.window_visible and in.window_foreground and
            in.active_tab == .shortcuts and in.shortcut_edit_focused,
    };
}

/// Declarative projection for the floating reaction progress overlay.
pub const OverlayPhase = enum(u8) {
    running,
    stopping,
    finished,
};

pub const OverlayProjection = struct {
    stop_enabled: bool = true,
    stop_visible: bool = true,
    pointer_passthrough: bool = false,
};

pub fn deriveOverlayProjection(phase: OverlayPhase) OverlayProjection {
    return .{
        .stop_enabled = phase == .running,
        .stop_visible = phase != .finished,
        .pointer_passthrough = phase == .finished,
    };
}

/// Centralized notification routing policy deciding when a host message updates Palette status
/// and/or displays a floating `StatusTip` toast.
pub const NotificationKind = enum(u8) {
    /// Standard transient status / shortcut feedback (suppressed from toast while active reaction overlay is visible).
    status,
    /// High-visibility host notification (shown as toast whenever Palette is hidden).
    important,
};

pub const NotificationTarget = struct {
    update_palette_status: bool = true,
    show_status_tip: bool = false,
};

pub fn routeNotification(
    kind: NotificationKind,
    palette_visible: bool,
    reaction_overlay_active: bool,
) NotificationTarget {
    return .{
        .update_palette_status = true,
        .show_status_tip = !palette_visible and (kind == .important or !reaction_overlay_active),
    };
}

test "FeedbackState enforces alert priority and protects persistent faults across saves and close" {
    var fb: FeedbackState = .{};
    fb.setStatus("待機中");
    try std.testing.expectEqualStrings("", fb.resolveAlert(.danmaku));
    try std.testing.expectEqualStrings("待機中", fb.resolveStatus());

    // Validation alert only surfaces on the Shortcuts tab.
    fb.setValidationAlert("キー重複");
    try std.testing.expectEqualStrings("", fb.resolveAlert(.danmaku));
    try std.testing.expectEqualStrings("キー重複", fb.resolveAlert(.shortcuts));

    // Operation error overrides validation alert, and recordSuccess clears operation error.
    fb.setOperationError("通信失敗");
    try std.testing.expectEqualStrings("通信失敗", fb.resolveAlert(.danmaku));
    fb.recordSuccess("保存しました。");
    try std.testing.expectEqualStrings("", fb.resolveAlert(.danmaku));
    try std.testing.expectEqualStrings("保存しました。", fb.resolveStatus());

    // Parent-restore fault outranks everything and survives both recordSuccess and clearTransientOnClose.
    fb.setParentRestoreFault("親画面復旧失敗");
    fb.setOperationError("別エラー");
    fb.recordSuccess("保存完了");
    try std.testing.expectEqualStrings("親画面復旧失敗", fb.resolveAlert(.danmaku));
    fb.clearTransientOnClose();
    try std.testing.expectEqualStrings("親画面復旧失敗", fb.resolveAlert(.danmaku));
    fb.setParentRestoreFault("");
    try std.testing.expectEqualStrings("", fb.resolveAlert(.danmaku));

    // Channel lookup overrides bottom status without destroying underlying status_line.
    fb.setChannelLookup("確認中…");
    try std.testing.expectEqualStrings("確認中…", fb.resolveStatus());
    fb.setChannelLookup("");
    try std.testing.expectEqualStrings("保存完了", fb.resolveStatus());
}

test "derivePaletteProjection computes consistent visibility, enablement, default button, and key capture" {
    const idle_danmaku = derivePaletteProjection(.{
        .active_tab = .danmaku,
        .window_visible = true,
        .window_foreground = true,
        .auto_mode = false,
        .has_storage = true,
        .has_selection = true,
        .has_search_text = true,
        .search_hint_active = true,
    });
    try std.testing.expect(idle_danmaku.danmaku_visible and !idle_danmaku.reaction_visible and !idle_danmaku.shortcuts_visible);
    try std.testing.expect(idle_danmaku.search_hint_visible);
    try std.testing.expect(idle_danmaku.profile_combo_enabled);
    try std.testing.expect(idle_danmaku.clear_search_enabled);
    try std.testing.expect(idle_danmaku.insert_enabled and idle_danmaku.add_item_enabled and idle_danmaku.edit_item_enabled);
    try std.testing.expectEqual(DefaultButton.insert, idle_danmaku.default_button);
    try std.testing.expect(!idle_danmaku.key_capture_suspended);

    // Editing library modal disables add/edit/profile mutations while keeping read-only preview state clean.
    const editing = derivePaletteProjection(.{
        .active_tab = .danmaku,
        .has_storage = true,
        .has_selection = true,
        .is_editing_library = true,
    });
    try std.testing.expect(!editing.add_item_enabled and !editing.edit_item_enabled and !editing.profile_menu_enabled);

    // Key capture suspends global hotkeys ONLY when Shortcuts tab is visible, foreground, and a key edit has focus.
    const capturing = derivePaletteProjection(.{
        .active_tab = .shortcuts,
        .window_visible = true,
        .window_foreground = true,
        .shortcut_edit_focused = true,
    });
    try std.testing.expect(capturing.shortcuts_visible and !capturing.search_hint_visible);
    try std.testing.expectEqual(DefaultButton.save_keys, capturing.default_button);
    try std.testing.expect(capturing.key_capture_suspended);

    const background = derivePaletteProjection(.{
        .active_tab = .shortcuts,
        .window_visible = true,
        .window_foreground = false,
        .shortcut_edit_focused = true,
        .shortcuts_dirty = true,
        .shortcuts_valid = false,
    });
    try std.testing.expect(!background.key_capture_suspended);
    try std.testing.expect(!background.shortcuts_save_enabled);
    try std.testing.expect(background.shortcuts_discard_enabled);

    const valid_dirty = derivePaletteProjection(.{
        .active_tab = .shortcuts,
        .shortcuts_dirty = true,
        .shortcuts_valid = true,
    });
    try std.testing.expect(valid_dirty.shortcuts_save_enabled);
    try std.testing.expect(valid_dirty.shortcuts_discard_enabled);
}

test "deriveOverlayProjection and routeNotification produce deterministic state transitions" {
    const running = deriveOverlayProjection(.running);
    try std.testing.expect(running.stop_enabled and running.stop_visible and !running.pointer_passthrough);
    const stopping = deriveOverlayProjection(.stopping);
    try std.testing.expect(!stopping.stop_enabled and stopping.stop_visible and !stopping.pointer_passthrough);
    const finished = deriveOverlayProjection(.finished);
    try std.testing.expect(!finished.stop_enabled and !finished.stop_visible and finished.pointer_passthrough);

    const vis = routeNotification(.status, true, false);
    try std.testing.expect(vis.update_palette_status and !vis.show_status_tip);
    const hidden_idle = routeNotification(.status, false, false);
    try std.testing.expect(hidden_idle.update_palette_status and hidden_idle.show_status_tip);
    const hidden_overlay = routeNotification(.status, false, true);
    try std.testing.expect(hidden_overlay.update_palette_status and !hidden_overlay.show_status_tip);
    const hidden_important = routeNotification(.important, false, true);
    try std.testing.expect(hidden_important.update_palette_status and hidden_important.show_status_tip);
}
