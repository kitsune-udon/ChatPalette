const std = @import("std");
const windows = @import("desktop_win");
const storage = @import("storage");
const bindings = @import("shortcuts.zig");
const viewport = @import("viewport.zig");
const layout_ui = @import("desktop_core").layout;
const host_bridge = @import("host_bridge.zig");
const window_shell = @import("window_shell.zig");
const WindowShell = window_shell.WindowShell;
const NoticeBanner = window_shell.NoticeBanner;
const win = windows.api;
const allocator = windows.heap;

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

const ui_contract = @import("ui_contract");
pub const class_name = ui_contract.shortcut_dialog_class;
const ok_id = ui_contract.shortcut_ok_id;
const cancel_id = ui_contract.shortcut_cancel_id;
const reset_id = ui_contract.shortcut_reset_id;
pub const shortcut_edit_base_id = ui_contract.shortcut_edit_base_id;
pub const key_status_id = ui_contract.key_status_id;
pub const shortcut_state_base_id = ui_contract.shortcut_state_base_id;

const action_labels = [_][]const u8{
    "パレットを開く",             "配信者の弾幕 1",        "配信者の弾幕 2",          "共通の弾幕 1",           "共通の弾幕 2",
    "チャット欄へフォーカス", "チャット欄をクリア", "リアクションUIを表示", "リアクションを実行", "チャット送信",
    "停止",
};

const ParsedKey = bindings.Parsed;

const ShortcutEditor = struct {
    baseline: ShortcutDraft,
    baseline_parsed: [storage.action_count]ParsedKey,
    live_draft: ShortcutDraft,
};

fn keyError(failure: anyerror) []const u8 {
    return switch (failure) {
        error.DuplicateShortcut => "キーの割当が重複しています。",
        else => "キーの割当を確認してください。パレット、リアクションの実行、停止にはキーが必要です。",
    };
}

const KeyStateKind = enum { unset, empty, changed, duplicate };

const OpenDialog = struct {
    owner: windows.ModalOwner = .{},
    original_focus: win.HWND = null,
    shell: WindowShell = .{},
    labels: [storage.action_count]win.HWND = @splat(null),
    edits: [storage.action_count]win.HWND = @splat(null),
    key_states: [storage.action_count]win.HWND = @splat(null),
    key_state_kinds: [storage.action_count]KeyStateKind = @splat(.unset),
    key_status: win.HWND = null,
    key_status_banner: NoticeBanner = .{ .always_visible = true },
    last_save_enabled: ?bool = null,
    instructions: win.HWND = null,
    reset: win.HWND = null,
    save: win.HWND = null,
    cancel: win.HWND = null,
    host_notified_open: bool = false,
    editor: ShortcutEditor,
};

pub const ShortcutDialog = struct {
    lifecycle: window_shell.ParentLockedLifecycle = .{},
    open: ?*OpenDialog = null,

    const ClosingState = struct {
        hwnd: win.HWND,
        open: *OpenDialog,
    };

    pub fn hwnd(self: *const ShortcutDialog) win.HWND {
        return self.lifecycle.window;
    }

    /// Atomically transitions `ShortcutDialog` to `.closed` and transfers heap ownership of `*OpenDialog`
    /// BEFORE any Win32 destroy / `EnableWindow` / focus-restore / callback runs, preventing
    /// synchronous `WM_ACTIVATE` from observing `isOpen() == true` or reentrant double-free.
    fn takeClosingState(self: *ShortcutDialog) ?ClosingState {
        const open_dlg = self.open orelse {
            self.lifecycle.markClosed();
            return null;
        };
        const dlg_hwnd = self.lifecycle.window;
        self.open = null;
        self.lifecycle.markClosed();
        return .{ .hwnd = dlg_hwnd, .open = open_dlg };
    }

    fn beginBusy(self: *ShortcutDialog) bool {
        return self.lifecycle.beginBusy();
    }

    fn endBusy(self: *ShortcutDialog, expected_gen: u64) void {
        _ = self.lifecycle.endBusy(expected_gen);
    }

    pub fn modalOwnerParent(self: *const ShortcutDialog) win.HWND {
        const d = self.open orelse return null;
        return d.owner.parent;
    }

    pub fn firstEdit(self: *const ShortcutDialog) win.HWND {
        const d = self.open orelse return null;
        return d.edits[0];
    }

    pub fn isOpen(self: *const ShortcutDialog) bool {
        return self.open != null and self.lifecycle.window != null and self.lifecycle.isActive();
    }

    pub fn windowAwayFrom(self: *const ShortcutDialog, foreground: win.HWND) win.HWND {
        const editor = self.lifecycle.window orelse return null;
        if (foreground == null or win.IsWindowVisible(editor) == 0) return null;
        var owner = foreground;
        while (owner != null) : (owner = win.GetWindow(owner, win.GW_OWNER)) {
            if (owner == editor) return null;
        }
        return editor;
    }

    pub fn openDialogWithPort(
        self: *ShortcutDialog,
        parent: win.HWND,
        snapshot: *const storage.Snapshot,
        port: host_bridge.HostPort,
    ) !bool {
        if (self.lifecycle.window != null) {
            windows.recallOwnedWindow(self.lifecycle.window);
            return true;
        }
        const next_generation = self.lifecycle.beginOpen();
        var open_committed = false;
        errdefer if (!open_committed and self.lifecycle.generation == next_generation) {
            self.lifecycle.markClosed();
        };
        const current_keys = snapshot.data.preferences.shortcut_keys;
        const open_ptr = try allocator.create(OpenDialog);
        errdefer if (!open_committed) allocator.destroy(open_ptr);
        const baseline = try ShortcutDraft.copy(current_keys);
        errdefer if (!open_committed) baseline.deinit();
        const live_draft = try ShortcutDraft.copy(current_keys);
        errdefer if (!open_committed) live_draft.deinit();
        open_ptr.* = .{
            .shell = .{
                .host_port = port,
            },
            .host_notified_open = true,
            .editor = .{
                .baseline = baseline,
                .baseline_parsed = ParsedKey.parseAll(current_keys),
                .live_draft = live_draft,
            },
        };
        self.lifecycle.window = null;
        self.open = open_ptr;
        open_committed = true;
        var open_succeeded = false;
        defer if (!open_succeeded and self.lifecycle.generation == next_generation) self.close();
        port.send(.{ .shortcut_opened = parent });
        try self.openWindow(parent);
        const dialog_window = self.lifecycle.window;
        try self.createControls(current_keys);
        self.updateKeys();
        const d = self.open orelse return false;
        window_shell.applyRoleFonts(d.shell.font, dialog_window, &roleEntries(d), true);
        d.original_focus = win.GetFocus();
        if (!try window_shell.ModalDialogShell.presentLocked(
            &self.lifecycle,
            next_generation,
            .{
                .parent = parent,
                .owner = &d.owner,
                .show_cmd = win.SW_SHOW,
                .show_err = error.ShowSupportWindow,
            },
            self,
            ShortcutDialog.resize,
        )) return false;
        if (!self.lifecycle.markOpen(next_generation)) return false;
        if (self.open) |live| {
            if (win.GetForegroundWindow() == dialog_window) _ = win.SetFocus(live.edits[0]);
        }
        open_succeeded = true;
        return true;
    }

    fn openWindow(self: *ShortcutDialog, parent: win.HWND) !void {
        const d = self.open orelse return error.CreateSupportDialog;
        if (!windows.registerClass(class_name, handleShortcutWindow)) return error.RegisterSupportDialog;
        const style: win.DWORD = win.WS_POPUP | win.WS_CAPTION | win.WS_SYSMENU | win.WS_CLIPCHILDREN | win.WS_THICKFRAME;
        self.lifecycle.window = d.shell.createOwnedDialog(
            class_name,
            windows.wide("ショートカットを管理"),
            style,
            560,
            548,
            parent,
            self,
        ) catch |err| return if (err == error.CreateWindowFailed) error.CreateSupportDialog else err;
        _ = win.SetPropW(self.lifecycle.window, windows.modal_dialog_property, self.lifecycle.window);
    }

    fn createControls(self: *ShortcutDialog, current_keys: [storage.action_count][]const u8) !void {
        const d = self.open orelse return;
        const win_hwnd = self.lifecycle.window;
        d.instructions = try viewport.createControl(win_hwnd, "STATIC", "入力欄をクリックし、Ctrl+Alt または Ctrl+Shift と任意のキーを同時に押して設定します。", 0, 0);
        for (action_labels, current_keys, &d.labels, &d.edits, &d.key_states, 0..) |label, value, *label_window, *edit, *state, index| {
            label_window.* = try viewport.createControlUtf8(win_hwnd, "STATIC", label, 0, 0);
            edit.* = try viewport.createControlUtf8(win_hwnd, "EDIT", value, win.WS_TABSTOP | win.WS_BORDER | win.ES_AUTOHSCROLL, index + shortcut_edit_base_id);
            state.* = try viewport.createControl(win_hwnd, "STATIC", "", 0, index + shortcut_state_base_id);
        }
        d.key_status = try viewport.createControl(win_hwnd, "STATIC", "", 0, key_status_id);
        d.save = try viewport.createControl(win_hwnd, "BUTTON", "キー設定を保存", win.WS_TABSTOP | win.BS_DEFPUSHBUTTON, ok_id);
        d.reset = try viewport.createControl(win_hwnd, "BUTTON", "初期キーに戻す", win.WS_TABSTOP, reset_id);
        d.cancel = try viewport.createControl(win_hwnd, "BUTTON", "閉じる", win.WS_TABSTOP, cancel_id);
    }

    fn roleEntries(d: *const OpenDialog) [2 + storage.action_count]window_shell.RoleEntry {
        var entries: [2 + storage.action_count]window_shell.RoleEntry = undefined;
        entries[0] = .{ .hwnd = d.instructions, .role = .caption_muted };
        entries[1] = .{ .hwnd = d.key_status, .role = .caption_dynamic_alert, .alert = d.key_status_banner.isAlert() };
        for (d.key_states, d.key_state_kinds, 0..) |state, kind, i| {
            entries[2 + i] = .{
                .hwnd = if (kind == .duplicate) state else null,
                .role = .alert,
            };
        }
        return entries;
    }

    fn roleEntriesForHooks(self: *const ShortcutDialog) ?[2 + storage.action_count]window_shell.RoleEntry {
        const d = self.open orelse return null;
        return roleEntries(d);
    }

    pub fn close(self: *ShortcutDialog) void {
        const closing = self.takeClosingState() orelse return;
        defer {
            closing.open.editor.baseline.deinit();
            closing.open.editor.live_draft.deinit();
            allocator.destroy(closing.open);
        }
        const port = closing.open.shell.host_port;
        const notify_closed = closing.open.host_notified_open;
        var restore_failed_parent: win.HWND = null;
        if (closing.hwnd != null) {
            const outcome = window_shell.ModalDialogShell.closeAndRelease(
                &closing.open.shell,
                &closing.open.owner,
                closing.hwnd,
                closing.open.original_focus,
            );
            if (outcome.had_enabled_parent and !outcome.unlocked) {
                restore_failed_parent = outcome.parent;
            }
        } else {
            closing.open.shell.deinit();
        }
        if (notify_closed) {
            if (port) |p| p.send(.shortcut_closed);
        }
        if (restore_failed_parent != null) {
            if (port) |p| p.send(.{ .shortcut_parent_restore_failed = restore_failed_parent });
        }
    }

    fn draftWith(d: *const OpenDialog, alloc: std.mem.Allocator) ![storage.action_count][]const u8 {
        var keys: [storage.action_count][]const u8 = undefined;
        for (d.edits, &keys, 0..) |edit, *value, i| {
            value.* = windows.text(edit, alloc) catch |failure| {
                for (keys[0..i]) |owned| alloc.free(owned);
                return failure;
            };
        }
        return keys;
    }

    fn draft(d: *const OpenDialog) !ShortcutDraft {
        return .{ .keys = try draftWith(d, allocator) };
    }

    fn setSaveEnabled(d: *OpenDialog, enabled: bool) void {
        if (d.save == null or d.last_save_enabled == enabled) return;
        d.last_save_enabled = enabled;
        _ = win.EnableWindow(d.save, @intFromBool(enabled));
    }

    fn setKeyStatus(d: *OpenDialog, value: []const u8, is_error: bool) void {
        _ = d.key_status_banner.set(d.key_status, value, is_error);
    }

    fn readFailure(d: *OpenDialog) void {
        setKeyStatus(d, "変更したキーを読み取れませんでした。", true);
        setSaveEnabled(d, false);
    }

    fn askDiscard(self: *ShortcutDialog, d: *const OpenDialog, prompt: [:0]const u16) bool {
        return window_shell.ModalDialogShell.confirmWithPort(
            d.shell.host_port,
            .shortcut_confirm,
            self.lifecycle.window,
            prompt,
            windows.wide("ショートカットを管理"),
            win.MB_YESNO | win.MB_ICONQUESTION | win.MB_DEFBUTTON2,
        );
    }

    fn requestClose(self: *ShortcutDialog) void {
        const d = self.open orelse return;
        if (!self.beginBusy()) return;
        const generation = self.lifecycle.generation;
        const initial_window = self.lifecycle.window;
        var closed = false;
        defer if (!closed) {
            self.endBusy(generation);
        };
        var draft_stack = std.heap.stackFallback(1024, allocator);
        const draft_alloc = draft_stack.get();
        const pending_keys = draftWith(d, draft_alloc) catch return readFailure(d);
        defer for (pending_keys) |owned| draft_alloc.free(owned);
        if (!sameKeys(d.editor.baseline.keys, pending_keys) and
            !self.askDiscard(d, windows.wide("未保存の変更を破棄して閉じますか？"))) return;
        // MessageBoxW runs a nested modal loop; re-validate generation and liveness before touching self.
        if (self.lifecycle.generation != generation or self.lifecycle.window == null or self.lifecycle.window != initial_window) {
            closed = true;
            return;
        }
        if (self.open == null) {
            closed = true;
            return;
        }
        if (!self.lifecycle.beginClosing()) {
            closed = true;
            return;
        }
        if (!self.releaseParent()) {
            // Re-validate after synchronous Win32 EnableWindow/SetFocus dispatch.
            if (self.lifecycle.generation == generation and self.lifecycle.window == initial_window and self.open != null) {
                self.lifecycle.cancelClosing(generation);
                windows.setText(self.lifecycle.window, "親画面を有効にできませんでした。「閉じる」で再試行");
            } else {
                closed = true;
            }
            return;
        }
        closed = true;
        // If WM_NCDESTROY already fired synchronously during releaseParent(), finishDestroyed
        // already tore down state and notified `shortcut_closed` — do NOT double-notify.
        if (self.lifecycle.generation != generation or self.lifecycle.window != initial_window) return;
        self.close();
    }

    fn saveKeys(self: *ShortcutDialog) void {
        const d = self.open orelse return;
        if (!self.beginBusy()) return;
        const generation = self.lifecycle.generation;
        const initial_window = self.lifecycle.window;
        defer self.endBusy(generation);
        var pending = draft(d) catch return readFailure(d);
        var published = false;
        defer if (!published) pending.deinit();
        if (sameKeys(d.editor.baseline.keys, pending.keys)) return;
        _ = bindings.validate(pending.keys) catch |failure| {
            setKeyStatus(d, keyError(failure), true);
            return;
        };
        const rewritten = pending.preserveEquivalent(d.editor.baseline) catch return readFailure(d);
        const port = d.shell.host_port orelse return;
        if (!port.query(.{ .shortcut_save = .{ .dialog = self.lifecycle.window, .keys = pending.keys } })) {
            if (self.lifecycle.generation != generation or self.lifecycle.window == null or self.lifecycle.window != initial_window) return;
            const live = self.open orelse return;
            setKeyStatus(live, "キー設定を保存できませんでした。", true);
            return;
        }
        // Callback may have run a nested modal loop or destroyed/reopened this dialog.
        if (self.lifecycle.generation != generation or self.lifecycle.window == null or self.lifecycle.window != initial_window) return;
        const live = self.open orelse return;
        live.editor.baseline.deinit();
        live.editor.baseline = pending;
        live.editor.baseline_parsed = ParsedKey.parseAll(pending.keys);
        published = true;
        for (live.edits, pending.keys, rewritten) |field, key, changed| {
            if (changed) windows.setText(field, key);
        }
        self.refreshKeyStatus(true, null);
    }

    fn updateKeys(self: *ShortcutDialog) void {
        self.refreshKeyStatus(false, null);
    }

    fn updateSingleKey(self: *ShortcutDialog, idx: usize) void {
        self.refreshKeyStatus(false, idx);
    }

    fn syncLiveDraft(d: *OpenDialog, changed_idx: ?usize) !void {
        if (changed_idx) |idx| {
            const next = try windows.text(d.edits[idx], allocator);
            allocator.free(d.editor.live_draft.keys[idx]);
            d.editor.live_draft.keys[idx] = next;
            return;
        }
        const next_all = try draftWith(d, allocator);
        d.editor.live_draft.deinit();
        d.editor.live_draft = .{ .keys = next_all };
    }

    fn refreshKeyStatus(self: *ShortcutDialog, just_saved: bool, changed_idx: ?usize) void {
        const d = self.open orelse return;
        if (d.key_status == null or d.edits[d.edits.len - 1] == null) return;
        syncLiveDraft(d, changed_idx) catch return readFailure(d);
        const pending_keys = d.editor.live_draft.keys;
        const inspected = bindings.inspect(pending_keys);
        var dirty = false;
        for (pending_keys, d.editor.baseline.keys, d.editor.baseline_parsed, d.key_states, &d.key_state_kinds, inspected.parsed, inspected.duplicates) |draft_key, saved, saved_parsed, state, *prev_kind, cur, duplicate| {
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
        if (inspected.err) |failure| {
            setSaveEnabled(d, false);
            setKeyStatus(d, keyError(failure), true);
            return;
        }
        setSaveEnabled(d, dirty);
        setKeyStatus(d, if (dirty) "未保存のキー変更があります。" else if (just_saved) "キー設定を保存し、反映しました。" else "キー設定に未保存の変更はありません。", false);
    }

    fn resize(self: *ShortcutDialog) void {
        const d = self.open orelse return;
        if (d.cancel == null) return;
        d.shell.arrangeLayout(self.lifecycle.window, 40, 424, null, 0, self, layoutPass);
    }

    fn layoutPass(self: *ShortcutDialog, width: i32, height: i32, apply: bool) i32 {
        const d = self.open orelse return 0;
        const Space = layout_ui.Space;
        const m = layout_ui.Metrics.fromFont(d.shell.dpi, d.shell.font.line_height);
        const inner = (layout_ui.Rect{ .x = 0, .y = 0, .width = width, .height = height }).inset(Space.lg);
        const p = layout_ui.Placer(WindowShell).init(if (apply) &d.shell else null);
        var stack = p.stack(inner, Space.xs);
        const input_width = @min(166, @divTrunc(width, 3));

        p.place(d.instructions, stack.row(@max(34, m.caption * 2)));
        for (d.labels, d.edits, d.key_states) |label, edit, state| {
            var row = layout_ui.HStack.init(stack.row(m.input), Space.sm);
            p.place(state, row.fixedRight(74));
            p.place(edit, row.fixedRight(input_width));
            p.place(label, row.fill());
        }
        p.place(d.key_status, stack.row(@max(38, m.caption * 2)));
        {
            var footer_row = layout_ui.HStack.init(stack.bottomRow(m.button), Space.sm);
            p.place(d.save, footer_row.fixed(146));
            p.place(d.reset, footer_row.fixed(140));
            p.place(d.cancel, footer_row.fixedRight(90));
        }
        return stack.requiredHeight(Space.lg);
    }

    fn releaseParent(self: *ShortcutDialog) bool {
        const d = self.open orelse return true;
        return d.owner.releaseAndRestoreFocus(self.lifecycle.window, d.original_focus);
    }

    pub fn handleDialogMessageForRoot(self: *ShortcutDialog, root: win.HWND, message: *win.MSG) bool {
        const d = self.open orelse return false;
        const win_hwnd = self.lifecycle.window;
        if (win_hwnd == null or win_hwnd != root or !self.lifecycle.isOpen() or self.lifecycle.isBusy() or
            win.IsWindowVisible(win_hwnd) == 0 or win.IsWindowEnabled(win_hwnd) == 0) return false;
        if (self.scrollShortcutsWithWheel(message.*)) return true;
        if (self.capture(message.*)) return true;
        return d.shell.filterMessageForRoot(
            win_hwnd,
            root,
            message,
            true,
            self,
            true,
            window_shell.thunk0(ShortcutDialog, ShortcutDialog.resize),
        );
    }

    fn scrollShortcutsWithWheel(self: *ShortcutDialog, message: win.MSG) bool {
        const d = self.open orelse return false;
        const win_hwnd = self.lifecycle.window;
        if (message.message != win.WM_MOUSEWHEEL or
            (message.hwnd != win_hwnd and win.IsChild(win_hwnd, message.hwnd) == 0)) return false;
        if (d.shell.viewport.wheel(win_hwnd, message.wParam, d.shell.dpi)) self.resize();
        return true;
    }

    fn capture(self: *ShortcutDialog, message: win.MSG) bool {
        const d = self.open orelse return false;
        if (message.message != win.WM_KEYDOWN and message.message != win.WM_SYSKEYDOWN) return false;
        const focused = win.GetFocus();
        for (d.edits, 0..) |edit, index| {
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

    fn finishDestroyed(self: *ShortcutDialog, win_hwnd: win.HWND) void {
        const closing = self.takeClosingState() orelse {
            _ = win.RemovePropW(win_hwnd, windows.modal_dialog_property);
            return;
        };
        const parent = closing.open.owner.parent;
        const had_enabled_parent = closing.open.owner.was_enabled;
        const port = closing.open.shell.host_port;
        const notify_closed = closing.open.host_notified_open;
        defer {
            closing.open.editor.baseline.deinit();
            closing.open.editor.live_draft.deinit();
            allocator.destroy(closing.open);
        }
        const unlocked = window_shell.ModalDialogShell.finishDestroyed(
            &closing.open.shell,
            &closing.open.owner,
            win_hwnd,
            closing.open.original_focus,
        );
        if (notify_closed) {
            if (port) |p| p.send(.shortcut_closed);
        }
        if (had_enabled_parent and !unlocked) {
            if (port) |p| p.send(.{ .shortcut_parent_restore_failed = parent });
        }
    }

    const window_hooks = window_shell.makeWindowHooks(ShortcutDialog, .{
        .roleEntries = roleEntriesForHooks,
        .resize = resize,
    });

    fn liveShell(self: *ShortcutDialog, _: win.HWND) ?*WindowShell {
        const d = self.open orelse return null;
        return &d.shell;
    }

    const handleShortcutWindow = window_shell.makeWndProc(ShortcutDialog, &window_hooks, .{
        .track_minimum = true,
        .unbound_ctl_color = true,
        .shell = liveShell,
        .destroyed = finishDestroyed,
    }, onMessage);

    fn onMessage(self: *ShortcutDialog, win_hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) win.LRESULT {
        const d = self.open orelse return win.DefWindowProcW(win_hwnd, message, wparam, lparam);
        if (message == win.DM_GETDEFID) return windows.defaultButtonResult(ok_id);
        if (message == win.WM_CLOSE) {
            self.requestClose();
            return 0;
        }
        if (message == win.WM_COMMAND) {
            const command = windows.low(wparam);
            const notification = windows.high(wparam);
            switch (command) {
                ok_id => if (notification == win.BN_CLICKED) self.saveKeys(),
                cancel_id => if (notification == win.BN_CLICKED) self.requestClose(),
                reset_id => if (notification == win.BN_CLICKED and self.beginBusy()) {
                    const reset_gen = self.lifecycle.generation;
                    for (d.edits, storage.default_shortcut_keys) |edit, key| windows.setText(edit, key);
                    if (self.lifecycle.generation == reset_gen and self.open != null) {
                        self.endBusy(reset_gen);
                        self.updateKeys();
                    }
                },
                shortcut_edit_base_id...(shortcut_edit_base_id + storage.action_count - 1) => if (notification == win.EN_CHANGE and self.lifecycle.isOpen() and !self.lifecycle.isBusy()) {
                    self.updateSingleKey(@intCast(command - shortcut_edit_base_id));
                },
                else => return win.DefWindowProcW(win_hwnd, message, wparam, lparam),
            }
            return 0;
        }
        return win.DefWindowProcW(win_hwnd, message, wparam, lparam);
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
