//! Form-specific control creation, scope choices, layout, choice updates, and dirty detection
//! for the modal library editor (`management_editor.zig`).
const std = @import("std");
const storage = @import("storage");
const shortcuts = @import("shortcuts.zig");
const windows = @import("desktop_win");
const viewport = @import("viewport.zig");
const desktop_core = @import("desktop_core");
const layout_ui = desktop_core.layout;
const EditorTokens = desktop_core.ui_tokens.EditorTokens;
const window_shell = @import("window_shell.zig");
const WindowShell = window_shell.WindowShell;
const win = windows.api;
const allocator = windows.heap;

pub const Id = @import("ui_contract").EditorId;
pub const ScopeChoice = struct { id: []const u8, name: []const u8 };

/// Storage handles shared between `PaletteLibrary` and `Editor`.
pub const StorageContext = struct {
    db: *storage.Store,
    snapshot: *storage.Snapshot,
};

/// Mode-specific controls and metadata represented as a closed tagged union,
/// eliminating mutually-exclusive nullable fields and unchecked `.?` unwraps.
pub const Form = union(enum) {
    item_form: struct {
        is_edit: bool,
        id: []const u8 = "",
        original_name: []const u8 = "",
        original_text: []const u8 = "",
        original_slot: u8 = 0,
        name_label: win.HWND = null,
        name: win.HWND = null,
        body_label: win.HWND = null,
        text: win.HWND = null,
        choice_label: win.HWND = null,
        choice: win.HWND = null,
    },
    move_item: struct {
        id: []const u8 = "",
        original_name: []const u8 = "",
        scopes: []const ScopeChoice = &.{},
        choice_label: win.HWND = null,
        choice: win.HWND = null,
    },
    profile_name: struct {
        is_rename: bool,
        original_name: []const u8 = "",
        name_label: win.HWND = null,
        name: win.HWND = null,
    },
    link_profile: struct {
        original_name: []const u8 = "",
        channel: []const u8 = "",
        browser_target: usize = 0,
        browser_pid: u32 = 0,
        scopes: []const ScopeChoice = &.{},
        choice_label: win.HWND = null,
        choice: win.HWND = null,
        name_label: win.HWND = null,
        name: win.HWND = null,
        details: win.HWND = null,
    },

    pub fn initialFocus(self: Form) win.HWND {
        return switch (self) {
            .move_item => |f| f.choice,
            .link_profile => |f| f.choice,
            .item_form => |f| f.name,
            .profile_name => |f| f.name,
        };
    }
};

pub fn originSlotOwner(st: StorageContext, origin: []const u8, slot: u8) ?storage.Item {
    const rows = st.snapshot.data.itemsFor(origin) catch return null;
    const idx = storage.findItemSlot(rows, slot) orelse return null;
    return rows[idx];
}

pub fn fillScopes(
    owned: std.mem.Allocator,
    st: StorageContext,
    origin: []const u8,
    choice_hwnd: win.HWND,
    link: bool,
    link_channel: []const u8,
) ![]const ScopeChoice {
    const profiles = st.snapshot.data.profiles;
    const scopes = try owned.alloc(ScopeChoice, profiles.len + 1);
    var count: usize = 0;
    if (link or origin.len != 0) {
        scopes[0] = .{ .id = "", .name = if (link) "新しい配信者を登録" else "共通の弾幕" };
        count = 1;
    }
    var selected: usize = 0;
    for (profiles) |profile| {
        const is_origin = std.mem.eql(u8, profile.id, origin);
        if (!link and is_origin) continue;
        if (link and (is_origin or (origin.len == 0 and std.mem.eql(u8, profile.channel, link_channel)))) selected = count;
        scopes[count] = .{ .id = try owned.dupe(u8, profile.id), .name = try owned.dupe(u8, profile.name) };
        count += 1;
    }
    // Each displayed label and its ID come from the same snapshot.
    windows.fillComboChoices(choice_hwnd, scopes[0..count], null) catch return error.ManagementChoices;
    if (count != 0) windows.setComboChoice(choice_hwnd, selected);
    return scopes[0..count];
}

pub fn createFormControls(
    form: *Form,
    owned: std.mem.Allocator,
    st: StorageContext,
    origin: []const u8,
    parent: win.HWND,
) !void {
    switch (form.*) {
        .item_form => |*f| {
            f.name_label = try viewport.createControl(parent, "STATIC", "弾幕名", 0, null);
            f.name = try viewport.createControl(parent, "EDIT", "", win.WS_TABSTOP | win.WS_BORDER | win.ES_AUTOHSCROLL, Id.name);
            f.body_label = try viewport.createControl(parent, "STATIC", "入力する本文（1行）", 0, null);
            f.text = try viewport.createControl(parent, "EDIT", "", win.WS_TABSTOP | win.WS_BORDER | win.ES_AUTOHSCROLL, Id.body);
            f.choice_label = try viewport.createControl(parent, "STATIC", "ショートカット枠の割当", 0, null);
            f.choice = try viewport.createControl(parent, "COMBOBOX", "", win.CBS_DROPDOWNLIST | win.WS_TABSTOP, Id.choice);
            windows.addComboChoice(f.choice, "割当なし") catch return error.ManagementChoices;
            const prefs = st.snapshot.data.preferences;
            var slot_names = [2][]const u8{ "未割当", "未割当" };
            if (originSlotOwner(st, origin, 1)) |owner| slot_names[0] = owner.name;
            if (originSlotOwner(st, origin, 2)) |owner| slot_names[1] = owner.name;
            for (0..2) |i| {
                var key_buffer: [48]u8 = undefined;
                var choice_buf: [256]u8 = undefined;
                const key = shortcuts.slotText(&key_buffer, prefs.shortcut_keys, origin.len != 0, @intCast(i + 1));
                const choice = windows.fmtTruncate(&choice_buf, "{d}  {s} — {s}", .{ i + 1, key, slot_names[i] });
                windows.addComboChoice(f.choice, choice) catch return error.ManagementChoices;
            }
            windows.setComboChoice(f.choice, f.original_slot);
            _ = win.SendMessageW(f.name, win.EM_LIMITTEXT, 16 * 1024 * 1024, 0);
            windows.setText(f.name, f.original_name);
            _ = win.SendMessageW(f.text, win.EM_LIMITTEXT, 16 * 1024 * 1024, 0);
            windows.setText(f.text, f.original_text);
        },
        .move_item => |*f| {
            f.choice_label = try viewport.createControl(parent, "STATIC", "移動先の対象を選んでください（移動するとショートカット枠の割当は解除されます）。", 0, null);
            f.choice = try viewport.createControl(parent, "COMBOBOX", "", win.CBS_DROPDOWNLIST | win.WS_TABSTOP, Id.choice);
            f.scopes = try fillScopes(owned, st, origin, f.choice, false, "");
        },
        .profile_name => |*f| {
            f.name_label = try viewport.createControl(parent, "STATIC", "配信者名", 0, null);
            f.name = try viewport.createControl(parent, "EDIT", "", win.WS_TABSTOP | win.WS_BORDER | win.ES_AUTOHSCROLL, Id.name);
            _ = win.SendMessageW(f.name, win.EM_LIMITTEXT, 16 * 1024 * 1024, 0);
            windows.setText(f.name, f.original_name);
        },
        .link_profile => |*f| {
            f.choice_label = try viewport.createControl(parent, "STATIC", "このチャンネルで自動選択する配信者", 0, null);
            f.choice = try viewport.createControl(parent, "COMBOBOX", "", win.CBS_DROPDOWNLIST | win.WS_TABSTOP, Id.choice);
            f.scopes = try fillScopes(owned, st, origin, f.choice, true, f.channel);
            f.name_label = try viewport.createControl(parent, "STATIC", "アプリ内で表示する名前", 0, null);
            f.name = try viewport.createControl(parent, "EDIT", "", win.WS_TABSTOP | win.WS_BORDER | win.ES_AUTOHSCROLL, Id.name);
            f.details = try viewport.createControl(parent, "STATIC", "", win.SS_NOPREFIX, null);
            _ = win.SendMessageW(f.name, win.EM_LIMITTEXT, 16 * 1024 * 1024, 0);
            windows.setText(f.name, f.original_name);
        },
    }
}

/// Updates form-dependent enable states & detail preview; returns an optional status notice
/// for `item_form` slot reassignment (null means leave status untouched).
pub fn updateFormChoice(form: Form, st: ?StorageContext, origin: []const u8) ?[]const u8 {
    switch (form) {
        .link_profile => |f| {
            const selected = windows.getComboChoice(f.choice);
            const enable = selected != null and selected.? == 0;
            window_shell.setEnabledIfChanged(f.name, enable);
            window_shell.setEnabledIfChanged(f.name_label, enable);
            const index = selected orelse return null;
            if (index >= f.scopes.len) return null;
            const live_st = st orelse return null;
            const profile = live_st.snapshot.data.findProfile(f.scopes[index].id);
            const prior = if (profile) |value| value.channel else "";
            var details: [640]u8 = undefined;
            const summary = desktop_core.library_view.formatLinkProfileSummary(index == 0, prior, f.channel, &details);
            windows.setText(f.details, summary);
            return null;
        },
        .item_form => |f| {
            const slot = windows.getComboChoice(f.choice) orelse return null;
            if (slot != f.original_slot and slot != 0 and slot <= 2) {
                if (st) |live_st| {
                    if (originSlotOwner(live_st, origin, @intCast(slot)) != null)
                        return "保存すると、この弾幕にキーを付け替えます。";
                }
            }
            return "";
        },
        .move_item, .profile_name => return null,
    }
}

pub fn layoutForm(form: Form, stack: *layout_ui.VStack, m: layout_ui.Metrics.Resolved, p: layout_ui.Placer(WindowShell)) void {
    const Space = layout_ui.Space;
    switch (form) {
        .item_form => |f| {
            p.place(f.name_label, stack.row(m.label));
            p.place(f.name, stack.row(m.input));
            stack.spacer(Space.xs);
            p.place(f.body_label, stack.row(m.label));
            p.place(f.text, stack.row(m.input));
            stack.spacer(Space.xs);
            p.place(f.choice_label, stack.row(m.label));
            p.place(f.choice, layout_ui.comboDropdown(stack.row(m.combo), EditorTokens.combo_slot_drop_h));
        },
        .move_item => |f| {
            p.place(f.choice_label, stack.row(@max(EditorTokens.choice_label_min_h, m.caption * 2)));
            p.place(f.choice, layout_ui.comboDropdown(stack.row(m.combo), EditorTokens.combo_scope_drop_h));
        },
        .profile_name => |f| {
            p.place(f.name_label, stack.row(m.label));
            p.place(f.name, stack.row(m.input));
        },
        .link_profile => |f| {
            p.place(f.choice_label, stack.row(m.label));
            p.place(f.choice, layout_ui.comboDropdown(stack.row(m.combo), EditorTokens.combo_scope_drop_h));
            stack.spacer(Space.xs);
            p.place(f.name_label, stack.row(m.label));
            p.place(f.name, stack.row(m.input));
            stack.spacer(Space.xs);
            p.place(f.details, stack.row(@max(EditorTokens.link_details_min_h, m.caption * 5)));
        },
    }
}

fn controlTextDiffers(control_hwnd: win.HWND, expected: []const u8) !bool {
    const raw_len = win.GetWindowTextLengthW(control_hwnd);
    if (raw_len < 0) return true;
    const utf16_len: usize = @intCast(raw_len);
    if (utf16_len == 0) return expected.len != 0;
    // Every UTF-16 unit encodes 1..3 UTF-8 bytes, so out-of-range lengths cannot match.
    if (utf16_len > expected.len or utf16_len * 3 < expected.len) return true;
    var stack = std.heap.stackFallback(512, allocator);
    const alloc = stack.get();
    const value = try windows.text(control_hwnd, alloc);
    defer alloc.free(value);
    return !std.mem.eql(u8, value, expected);
}

pub fn isFormDirty(form: Form) !bool {
    return switch (form) {
        .item_form => |f| (try controlTextDiffers(f.name, f.original_name)) or
            windows.getComboChoice(f.choice) != f.original_slot or
            (try controlTextDiffers(f.text, f.original_text)),
        .profile_name => |f| controlTextDiffers(f.name, f.original_name),
        .link_profile => |f| controlTextDiffers(f.name, f.original_name),
        .move_item => false,
    };
}
