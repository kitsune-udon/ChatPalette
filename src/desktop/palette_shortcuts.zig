//! Palette-integrated shortcut settings tab controller and pure shortcut draft validation.
const std = @import("std");
const windows = @import("desktop_win");
const storage = @import("storage");
const bindings = @import("shortcuts.zig");
const viewport = @import("viewport.zig");
const desktop_core = @import("desktop_core");
const layout_ui = desktop_core.layout;
const ui_state = desktop_core.ui_state;
const ui_tokens = desktop_core.ui_tokens;
const host_bridge = @import("host_bridge.zig");
const window_shell = @import("window_shell.zig");
const modal_shell = @import("modal_shell.zig");
const ui_contract = @import("ui_contract");
const win = windows.api;
const allocator = windows.heap;

pub const edit_base_id: u16 = ui_contract.shortcut_edit_base_id;
pub const state_base_id: u16 = ui_contract.shortcut_state_base_id;

pub const action_labels = [_][]const u8{
    "パレットを開く",             "配信者の弾幕 1",        "配信者の弾幕 2",          "共通の弾幕 1",           "共通の弾幕 2",
    "チャット欄へフォーカス", "チャット欄をクリア", "リアクションUIを表示", "リアクションを実行", "チャット送信",
    "停止",
};

const ParsedKey = bindings.Parsed;

pub const ShortcutDraft = struct {
    keys: [storage.action_count][]const u8,

    pub fn copy(keys: [storage.action_count][]const u8) !ShortcutDraft {
        var result: ShortcutDraft = undefined;
        for (keys, &result.keys, 0..) |key, *value, i| {
            value.* = allocator.dupe(u8, key) catch |failure| {
                for (result.keys[0..i]) |owned| allocator.free(owned);
                return failure;
            };
        }
        return result;
    }

    pub fn deinit(self: ShortcutDraft) void {
        for (self.keys) |value| allocator.free(value);
    }

    pub fn preserveEquivalent(self: *ShortcutDraft, baseline: ShortcutDraft) ![storage.action_count]bool {
        var rewritten: [storage.action_count]bool = @splat(false);
        for (&self.keys, baseline.keys, &rewritten) |*value, previous, *changed| {
            if (std.mem.eql(u8, value.*, previous) or !sameKey(previous, value.*)) continue;
            const unchanged = try allocator.dupe(u8, previous);
            allocator.free(value.*);
            value.* = unchanged;
            changed.* = true;
        }
        return rewritten;
    }
};

pub fn sameKey(old: []const u8, new: []const u8) bool {
    if (std.mem.eql(u8, old, new)) return true;
    const previous = bindings.parse(old) catch return false;
    const current = bindings.parse(new) catch return false;
    return std.meta.eql(previous, current);
}

pub fn sameKeys(before: [storage.action_count][]const u8, after: [storage.action_count][]const u8) bool {
    for (before, after) |old, new| if (!sameKey(old, new)) return false;
    return true;
}

pub fn keyError(failure: anyerror) []const u8 {
    return switch (failure) {
        error.DuplicateShortcut => "キーの割当が重複しています。",
        else => "キーの割当を確認してください。パレット、リアクションの実行、停止にはキーが必要です。",
    };
}

pub const KeyStateKind = enum { unset, empty, changed, duplicate };

pub const StatusFeedback = struct {
    alert: []const u8 = "",
    status: []const u8 = "",
};

pub const ShortcutTab = struct {
    instructions: win.HWND = null,
    labels: [storage.action_count]win.HWND = @splat(null),
    edits: [storage.action_count]win.HWND = @splat(null),
    key_states: [storage.action_count]win.HWND = @splat(null),
    key_state_kinds: [storage.action_count]KeyStateKind = @splat(.unset),
    save_button: win.HWND = null,
    reset_button: win.HWND = null,
    discard_button: win.HWND = null,
    baseline: ?ShortcutDraft = null,
    baseline_parsed: [storage.action_count]ParsedKey = undefined,
    live_draft: ?ShortcutDraft = null,
    dirty: bool = false,
    valid: bool = true,
    busy: bool = false,
    last_feedback: StatusFeedback = .{},

    pub fn create(self: *ShortcutTab, parent: win.HWND, current_keys: [storage.action_count][]const u8) !void {
        self.baseline = try ShortcutDraft.copy(current_keys);
        errdefer {
            if (self.baseline) |b| b.deinit();
            self.baseline = null;
        }
        self.live_draft = try ShortcutDraft.copy(current_keys);
        errdefer {
            if (self.live_draft) |l| l.deinit();
            self.live_draft = null;
        }
        self.baseline_parsed = ParsedKey.parseAll(current_keys);
        self.instructions = try viewport.createControlHidden(
            parent,
            "STATIC",
            "入力欄をクリックし、Ctrl+Alt または Ctrl+Shift と任意のキーを同時に押して設定します。",
            0,
            null,
        );
        for (action_labels, current_keys, &self.labels, &self.edits, &self.key_states, 0..) |label, value, *label_hwnd, *edit_hwnd, *state_hwnd, index| {
            var stack = std.heap.stackFallback(256, allocator);
            const scratch = stack.get();
            const label_w = try std.unicode.utf8ToUtf16LeAllocZ(scratch, label);
            defer scratch.free(label_w);
            const value_w = try std.unicode.utf8ToUtf16LeAllocZ(scratch, value);
            defer scratch.free(value_w);
            label_hwnd.* = try viewport.createControlRaw(parent, windows.wide("STATIC"), label_w, 0, 0, false);
            edit_hwnd.* = try viewport.createControlRaw(parent, windows.wide("EDIT"), value_w, win.WS_TABSTOP | win.WS_BORDER | win.ES_AUTOHSCROLL, @intCast(index + edit_base_id), false);
            state_hwnd.* = try viewport.createControlHidden(parent, "STATIC", "", 0, @as(u16, @intCast(index + state_base_id)));
        }
        self.save_button = try viewport.createControlHidden(parent, "BUTTON", "キー設定を保存", win.WS_TABSTOP | win.BS_DEFPUSHBUTTON | win.WS_DISABLED, ui_contract.PaletteId.save_keys);
        self.reset_button = try viewport.createControlHidden(parent, "BUTTON", "初期キーに戻す", win.WS_TABSTOP, ui_contract.PaletteId.reset_keys);
        self.discard_button = try viewport.createControlHidden(parent, "BUTTON", "変更を破棄", win.WS_TABSTOP | win.WS_DISABLED, ui_contract.PaletteId.discard_keys);
        _ = self.refreshKeyStatus(false, null);
    }

    pub fn deinit(self: *ShortcutTab) void {
        if (self.baseline) |b| b.deinit();
        if (self.live_draft) |l| l.deinit();
        self.* = .{};
    }

    pub fn setVisible(self: *const ShortcutTab, visible: bool) void {
        window_shell.setVisibleIfChanged(self.instructions, visible);
        for (self.labels, self.edits, self.key_states) |lbl, edit, st| {
            window_shell.setVisibleIfChanged(lbl, visible);
            window_shell.setVisibleIfChanged(edit, visible);
            window_shell.setVisibleIfChanged(st, visible);
        }
        window_shell.setVisibleIfChanged(self.save_button, visible);
        window_shell.setVisibleIfChanged(self.reset_button, visible);
        window_shell.setVisibleIfChanged(self.discard_button, visible);
    }

    pub fn applyProjection(self: *const ShortcutTab, prev: ?ui_state.PaletteUiProjection, next: ui_state.PaletteUiProjection) void {
        if (prev == null or prev.?.shortcuts_visible != next.shortcuts_visible) {
            self.setVisible(next.shortcuts_visible);
        }
        if (prev == null or prev.?.shortcuts_save_enabled != next.shortcuts_save_enabled) {
            window_shell.setEnabledIfChanged(self.save_button, next.shortcuts_save_enabled);
        }
        if (prev == null or prev.?.shortcuts_discard_enabled != next.shortcuts_discard_enabled) {
            window_shell.setEnabledIfChanged(self.discard_button, next.shortcuts_discard_enabled);
        }
    }

    pub fn isReady(self: *const ShortcutTab) bool {
        return self.baseline != null and self.live_draft != null and self.edits[storage.action_count - 1] != null;
    }

    pub fn isDirty(self: *const ShortcutTab) bool {
        return self.dirty;
    }

    pub fn isValid(self: *const ShortcutTab) bool {
        return self.valid;
    }

    pub fn isKeyEdit(self: *const ShortcutTab, hwnd: win.HWND) bool {
        if (hwnd == null) return false;
        for (self.edits) |edit| {
            if (edit != null and edit == hwnd) return true;
        }
        return false;
    }

    pub fn firstEdit(self: *const ShortcutTab) win.HWND {
        return self.edits[0];
    }

    pub fn syncFromPreferences(self: *ShortcutTab, keys: [storage.action_count][]const u8, force: bool) void {
        if (!self.isReady()) return;
        if (!force and self.dirty) return;
        const baseline = self.baseline orelse return;
        if (!force and sameKeys(baseline.keys, keys)) return;
        const next_base = ShortcutDraft.copy(keys) catch return;
        const next_live = ShortcutDraft.copy(keys) catch {
            next_base.deinit();
            return;
        };
        baseline.deinit();
        if (self.live_draft) |old_live| old_live.deinit();
        self.baseline = next_base;
        self.live_draft = next_live;
        self.baseline_parsed = ParsedKey.parseAll(keys);
        self.busy = true;
        defer self.busy = false;
        for (self.edits, keys) |edit, key| windows.setText(edit, key);
        _ = self.refreshKeyStatus(false, null);
    }

    pub fn layout(self: *const ShortcutTab, stack: *layout_ui.VStack, width: i32, compact: bool, m: layout_ui.Metrics.Resolved, p: anytype) void {
        const Space = layout_ui.Space;
        const Tokens = ui_tokens.ShortcutTokens;
        const input_width = @min(Tokens.input_max_w, @divTrunc(width, 3));
        p.place(self.instructions, stack.row(@max(Tokens.instructions_min_h, m.caption * 2)));
        for (self.labels, self.edits, self.key_states) |label, edit, state| {
            var row = layout_ui.HStack.init(stack.row(m.input), Space.sm);
            p.place(state, row.fixedRight(Tokens.state_w));
            p.place(edit, row.fixedRight(input_width));
            p.place(label, row.fill());
        }
        stack.spacer(Space.xs);
        if (compact) {
            var r1 = layout_ui.HStack.init(stack.row(m.button), Space.sm);
            p.place(self.save_button, r1.fixed(Tokens.save_w));
            p.place(self.reset_button, r1.fixed(Tokens.reset_w));
            var r2 = layout_ui.HStack.init(stack.row(m.button), Space.sm);
            p.place(self.discard_button, r2.fixed(Tokens.discard_compact_w));
        } else {
            var footer = layout_ui.HStack.init(stack.row(m.button), Space.sm);
            p.place(self.save_button, footer.fixed(Tokens.save_w));
            p.place(self.reset_button, footer.fixed(Tokens.reset_w));
            p.place(self.discard_button, footer.fixedRight(Tokens.discard_regular_w));
        }
    }

    pub fn fillRoleEntries(self: *const ShortcutTab, out: []window_shell.RoleEntry) usize {
        var n: usize = 0;
        out[n] = .{ .hwnd = self.instructions, .role = .caption_muted };
        n += 1;
        for (self.key_states, self.key_state_kinds) |state, kind| {
            out[n] = .{
                .hwnd = if (kind == .duplicate) state else null,
                .role = .alert,
            };
            n += 1;
        }
        return n;
    }

    pub fn capture(self: *const ShortcutTab, message: win.MSG) bool {
        if (!self.isReady()) return false;
        if (message.message != win.WM_KEYDOWN and message.message != win.WM_SYSKEYDOWN) return false;
        const focused = win.GetFocus();
        for (self.edits, 0..) |edit, index| {
            if (edit == null or edit != focused) continue;
            if (message.wParam == win.VK_ESCAPE and index == @intFromEnum(storage.Action.stop)) {
                windows.setText(edit, "Esc");
                return true;
            }
            const ctrl = win.GetKeyState(windows.core.VK_CONTROL) < 0;
            const alt = win.GetKeyState(windows.core.VK_MENU) < 0;
            const shift = win.GetKeyState(windows.core.VK_SHIFT) < 0;
            if (!ctrl or !(alt or shift)) return false;
            var key: [3]u8 = undefined;
            const suffix = switch (message.wParam) {
                'A'...'Z', '0'...'9' => blk: {
                    key[0] = std.ascii.toLower(@intCast(message.wParam));
                    break :blk key[0..1];
                },
                win.VK_F1...win.VK_F12 => std.fmt.bufPrint(&key, "F{d}", .{message.wParam - win.VK_F1 + 1}) catch return false,
                else => return false,
            };
            var output: [7]u8 = undefined;
            const value = std.fmt.bufPrint(&output, "^{s}{s}{s}", .{ if (alt) "!" else "", if (shift) "+" else "", suffix }) catch return false;
            windows.setText(edit, value);
            return true;
        }
        return false;
    }

    fn draftWith(self: *const ShortcutTab, alloc: std.mem.Allocator) ![storage.action_count][]const u8 {
        var keys: [storage.action_count][]const u8 = undefined;
        for (self.edits, &keys, 0..) |edit, *value, i| {
            value.* = windows.text(edit, alloc) catch |failure| {
                for (keys[0..i]) |owned| alloc.free(owned);
                return failure;
            };
        }
        return keys;
    }

    fn syncLiveDraft(self: *ShortcutTab, changed_idx: ?usize) !void {
        const live = &(self.live_draft orelse return);
        if (changed_idx) |idx| {
            const next = try windows.text(self.edits[idx], allocator);
            allocator.free(live.keys[idx]);
            live.keys[idx] = next;
            return;
        }
        const next_all = try self.draftWith(allocator);
        live.deinit();
        self.live_draft = .{ .keys = next_all };
    }

    pub fn updateSingleKey(self: *ShortcutTab, idx: usize) StatusFeedback {
        if (self.busy or !self.isReady()) return self.last_feedback;
        return self.refreshKeyStatus(false, idx);
    }

    pub fn resetToDefaults(self: *ShortcutTab) StatusFeedback {
        if (self.busy or !self.isReady()) return self.last_feedback;
        self.busy = true;
        for (self.edits, storage.default_shortcut_keys) |edit, key| windows.setText(edit, key);
        self.busy = false;
        return self.refreshKeyStatus(false, null);
    }

    pub fn discardDraft(self: *ShortcutTab) StatusFeedback {
        if (self.busy or !self.isReady()) return self.last_feedback;
        const baseline = self.baseline orelse return self.last_feedback;
        self.busy = true;
        for (self.edits, baseline.keys) |edit, key| windows.setText(edit, key);
        self.busy = false;
        return self.refreshKeyStatus(false, null);
    }

    pub fn confirmDiscardIfDirty(self: *ShortcutTab, parent: win.HWND, host_port: ?host_bridge.HostPort, prompt: [:0]const u16) bool {
        if (!self.isReady() or !self.dirty) return true;
        const confirmed = modal_shell.ModalDialogShell.confirmWithPort(
            host_port,
            .shortcut_confirm,
            parent,
            prompt,
            windows.wide("キー設定"),
            win.MB_YESNO | win.MB_ICONQUESTION | win.MB_DEFBUTTON2,
        );
        if (!confirmed) return false;
        if (self.isReady()) _ = self.discardDraft();
        return true;
    }

    pub fn saveKeys(self: *ShortcutTab, parent: win.HWND, host_port: ?host_bridge.HostPort) StatusFeedback {
        if (self.busy or !self.isReady()) return self.last_feedback;
        const baseline = self.baseline orelse return self.last_feedback;
        self.busy = true;
        defer self.busy = false;
        var pending: ShortcutDraft = .{ .keys = self.draftWith(allocator) catch {
            self.valid = false;
            self.last_feedback = .{ .alert = "変更したキーを読み取れませんでした。" };
            return self.last_feedback;
        } };
        var published = false;
        defer if (!published) pending.deinit();
        if (sameKeys(baseline.keys, pending.keys)) return self.last_feedback;
        _ = bindings.validate(pending.keys) catch |failure| {
            self.last_feedback = .{ .alert = keyError(failure) };
            return self.last_feedback;
        };
        const rewritten = pending.preserveEquivalent(baseline) catch {
            self.last_feedback = .{ .alert = "変更したキーを読み取れませんでした。" };
            return self.last_feedback;
        };
        const port = host_port orelse return self.last_feedback;
        if (!port.query(.{ .shortcut_save = .{ .dialog = parent, .keys = pending.keys } })) {
            self.last_feedback = .{ .alert = "キー設定を保存できませんでした。" };
            return self.last_feedback;
        }
        if (!self.isReady()) return self.last_feedback;
        if (self.baseline) |old| old.deinit();
        self.baseline = pending;
        self.baseline_parsed = ParsedKey.parseAll(pending.keys);
        published = true;
        for (self.edits, pending.keys, rewritten) |field, key, changed| {
            if (changed) windows.setText(field, key);
        }
        return self.refreshKeyStatus(true, null);
    }

    pub fn refreshKeyStatus(self: *ShortcutTab, just_saved: bool, changed_idx: ?usize) StatusFeedback {
        if (!self.isReady()) return .{};
        const baseline = self.baseline orelse return .{};
        self.syncLiveDraft(changed_idx) catch {
            self.valid = false;
            self.last_feedback = .{ .alert = "変更したキーを読み取れませんでした。" };
            return self.last_feedback;
        };
        const pending_keys = self.live_draft.?.keys;
        const inspected = bindings.inspect(pending_keys);
        var dirty = false;
        for (pending_keys, baseline.keys, self.baseline_parsed, self.key_states, &self.key_state_kinds, inspected.parsed, inspected.duplicates) |draft_key, saved, saved_parsed, state, *prev_kind, cur, duplicate| {
            const changed = if (std.mem.eql(u8, saved, draft_key))
                false
            else switch (cur) {
                .invalid => true,
                .empty => saved_parsed != .empty,
                .chord => |c| switch (saved_parsed) {
                    .chord => |sc| !c.eql(sc),
                    else => true,
                },
            };
            dirty = dirty or changed;
            const next_kind: KeyStateKind = if (duplicate) .duplicate else if (changed) .changed else .empty;
            const alert_toggled = (prev_kind.* == .duplicate) != duplicate;
            if (prev_kind.* != next_kind) {
                prev_kind.* = next_kind;
                windows.setText(state, switch (next_kind) {
                    .duplicate => "重複",
                    .changed => "変更あり",
                    .empty, .unset => "",
                });
                if (alert_toggled) _ = win.InvalidateRect(state, null, 1);
            }
        }
        self.dirty = dirty;
        if (inspected.err) |failure| {
            self.valid = false;
            self.last_feedback = .{ .alert = keyError(failure) };
            return self.last_feedback;
        }
        self.valid = true;
        self.last_feedback = .{
            .alert = "",
            .status = if (dirty)
                "未保存のキー変更があります。"
            else if (just_saved)
                "キー設定を保存し、反映しました。"
            else
                "キー設定に未保存の変更はありません。",
        };
        return self.last_feedback;
    }
};

test "the key editor honors semantic changes, including invalid unsaved drafts" {
    var draft = storage.default_shortcut_keys;
    draft[0] = "!^Q";
    try std.testing.expect(sameKeys(storage.default_shortcut_keys, draft));
    draft[0] = "q";
    try std.testing.expect(!sameKeys(storage.default_shortcut_keys, draft));
    draft[0] = "^+q";
    try std.testing.expect(!sameKeys(storage.default_shortcut_keys, draft));
}

test "saving a mixed key draft retains the spelling of every unchanged chord" {
    var prior = storage.default_shortcut_keys;
    prior[@intFromEnum(storage.Action.chat_focus)] = "!^F";
    prior[@intFromEnum(storage.Action.stop)] = "eSC";
    const saved = try ShortcutDraft.copy(prior);
    defer saved.deinit();
    var staged = storage.default_shortcut_keys;
    staged[@intFromEnum(storage.Action.profile1)] = "";
    var draft = try ShortcutDraft.copy(staged);
    defer draft.deinit();
    try std.testing.expect(!sameKeys(saved.keys, draft.keys));
    const rewritten = try draft.preserveEquivalent(saved);
    try std.testing.expect(rewritten[@intFromEnum(storage.Action.chat_focus)]);
    try std.testing.expect(rewritten[@intFromEnum(storage.Action.stop)]);
    try std.testing.expect(!rewritten[@intFromEnum(storage.Action.profile1)]);
    try std.testing.expectEqualStrings("!^F", draft.keys[@intFromEnum(storage.Action.chat_focus)]);
    try std.testing.expectEqualStrings("eSC", draft.keys[@intFromEnum(storage.Action.stop)]);
    try std.testing.expectEqualStrings("", draft.keys[@intFromEnum(storage.Action.profile1)]);
}
