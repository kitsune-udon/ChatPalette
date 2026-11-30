const std = @import("std");
const shortcut_draft = @import("shortcut_draft.zig");
const ShortcutDraft = shortcut_draft.ShortcutDraft;
const sameKey = shortcut_draft.sameKey;
const sameKeys = shortcut_draft.sameKeys;
const windows = @import("desktop_win");
const storage = @import("storage");
const bindings = @import("shortcuts.zig");
const viewport = @import("viewport.zig");
const layout_ui = @import("layout.zig");
const support_document = @import("support_document.zig");
const window_shell = @import("window_shell.zig");
const WindowShell = window_shell.WindowShell;
const NoticeBanner = window_shell.NoticeBanner;
const win = windows.api;
const allocator = windows.heap;

const ui_contract = @import("ui_contract");
pub const class_name = ui_contract.shortcut_dialog_class;
pub const document_class_name = support_document.class_name;
const ok_id = ui_contract.shortcut_ok_id;
const cancel_id = support_document.cancel_id;
pub const copy_id = support_document.copy_id;
pub const refresh_document_id = support_document.refresh_document_id;
const reset_id = ui_contract.shortcut_reset_id;
pub const document_id = support_document.document_id;
pub const shortcut_edit_base_id = ui_contract.shortcut_edit_base_id;
pub const key_status_id = ui_contract.key_status_id;
pub const shortcut_state_base_id = ui_contract.shortcut_state_base_id;

pub const Document = support_document.Document;

const action_labels = [_][]const u8{
    "パレットを開く",             "配信者の弾幕 1",        "配信者の弾幕 2",          "共通の弾幕 1",           "共通の弾幕 2",
    "チャット欄へフォーカス", "チャット欄をクリア", "リアクションUIを表示", "リアクションを実行", "チャット送信",
    "停止",
};

/// Returns true once the caller has committed the draft. On failure the
/// caller can display its error using the still-open editor as the owner.
pub const ShortcutSaver = *const fn (context: *anyopaque, dialog: win.HWND, keys: [storage.action_count][]const u8) bool;
pub const OnClosed = *const fn (context: *anyopaque) void;
const ParsedKey = bindings.Parsed;

pub const ConfirmFn = *const fn (*anyopaque, win.HWND, [:0]const u16, [:0]const u16, win.UINT) bool;

pub const ShortcutSink = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        save: ShortcutSaver,
        onClosed: ?OnClosed = null,
        confirm: ?ConfirmFn = null,
        onNestedLoop: ?*const fn (*anyopaque, bool, bool) void = null,
    };
};

const ShortcutEditor = struct {
    baseline: ShortcutDraft,
    baseline_parsed: [storage.action_count]ParsedKey,
    context: *anyopaque,
    vtable: ShortcutSink.VTable,
};

fn keyError(failure: anyerror) []const u8 {
    return switch (failure) {
        error.DuplicateShortcut => "キーの割当が重複しています。",
        else => "キーの割当を確認してください。パレット、リアクションの実行、停止にはキーが必要です。",
    };
}

const KeyStateKind = enum { unset, empty, changed, duplicate };

pub const ShortcutDialog = struct {
    window: win.HWND = null,
    owner: windows.ModalOwner = .{},
    original_focus: win.HWND = null,
    close_requested: bool = false,
    shell: WindowShell = .{},
    labels: [storage.action_count]win.HWND = @splat(null),
    edits: [storage.action_count]win.HWND = @splat(null),
    key_states: [storage.action_count]win.HWND = @splat(null),
    key_state_kinds: [storage.action_count]KeyStateKind = @splat(.unset),
    alert_handles: [storage.action_count + 1]win.HWND = @splat(null),
    alert_count: usize = 0,
    key_status: win.HWND = null,
    key_status_banner: NoticeBanner = .{ .always_visible = true },
    key_status_buf: [192]u8 = undefined,
    last_save_enabled: ?bool = null,
    instructions: win.HWND = null,
    reset: win.HWND = null,
    save: win.HWND = null,
    cancel: win.HWND = null,
    editor: ?ShortcutEditor = null,
    finishing: bool = false,

    pub fn isOpen(self: *const ShortcutDialog) bool {
        return self.window != null and !self.close_requested;
    }

    pub fn windowAwayFrom(self: *const ShortcutDialog, foreground: win.HWND) win.HWND {
        const editor = self.window orelse return null;
        if (foreground == null or win.IsWindowVisible(editor) == 0) return null;
        var owner = foreground;
        while (owner != null) : (owner = win.GetWindow(owner, win.GW_OWNER)) {
            if (owner == editor) return null;
        }
        return editor;
    }

    pub fn openDialog(
        self: *ShortcutDialog,
        parent: win.HWND,
        snapshot: *const storage.Snapshot,
        context: *anyopaque,
        save: ShortcutSaver,
        on_closed: ?OnClosed,
    ) !void {
        return self.openDialogWithConfirm(parent, snapshot, context, save, on_closed, null);
    }

    pub fn openDialogWithConfirm(
        self: *ShortcutDialog,
        parent: win.HWND,
        snapshot: *const storage.Snapshot,
        context: *anyopaque,
        save: ShortcutSaver,
        on_closed: ?OnClosed,
        confirm: ?ConfirmFn,
    ) !void {
        const vtable: ShortcutSink.VTable = .{
            .save = save,
            .onClosed = on_closed,
            .confirm = confirm,
        };
        return self.openDialogWithSink(parent, snapshot, .{ .context = context, .vtable = &vtable });
    }

    pub fn openDialogWithSink(
        self: *ShortcutDialog,
        parent: win.HWND,
        snapshot: *const storage.Snapshot,
        sink: ShortcutSink,
    ) !void {
        if (self.window != null) {
            windows.recallOwnedWindow(self.window);
            return;
        }
        const current_keys = snapshot.data.preferences.shortcut_keys;
        self.* = .{
            .editor = .{
                .baseline = try ShortcutDraft.copy(current_keys),
                .baseline_parsed = ParsedKey.parseAll(current_keys),
                .context = sink.context,
                .vtable = sink.vtable.*,
            },
        };
        errdefer self.close();
        try self.openWindow(parent);
        try self.createControls(current_keys);
        self.updateKeys();
        self.applyFonts();
        WindowShell.fitAndResizeOnce(self.window, parent, self, resizeErased);
        self.original_focus = win.GetFocus();
        self.owner.lockInPlace(parent);
        if (self.window == null) return;
        _ = win.ShowWindow(self.window, win.SW_SHOW);
        if (self.window == null) return;
        if (win.IsWindowVisible(self.window) == 0) return error.ShowSupportWindow;
        windows.bringToForeground(self.window);
        if (win.GetForegroundWindow() == self.window) _ = win.SetFocus(self.edits[0]);
    }

    fn openWindow(self: *ShortcutDialog, parent: win.HWND) !void {
        if (!windows.registerClass(class_name, handleShortcutWindow)) return error.RegisterSupportDialog;
        const style: win.DWORD = windows.ws_popup | win.WS_CAPTION | win.WS_SYSMENU | win.WS_CLIPCHILDREN | win.WS_THICKFRAME;
        self.window = self.shell.createOwnedDialog(
            class_name,
            windows.wide("ショートカットを管理"),
            style,
            560,
            548,
            parent,
            self,
        ) catch |err| return if (err == error.CreateWindowFailed) error.CreateSupportDialog else err;
        _ = win.SetPropW(self.window, windows.modal_dialog_property, self.window);
    }

    fn createControls(self: *ShortcutDialog, current_keys: [storage.action_count][]const u8) !void {
        self.instructions = try viewport.createControl(self.window, "STATIC", "入力欄をクリックし、Ctrl+Alt または Ctrl+Shift と任意のキーを同時に押して設定します。", 0, 0);
        for (action_labels, current_keys, &self.labels, &self.edits, &self.key_states, 0..) |label, value, *label_window, *edit, *state, index| {
            label_window.* = try viewport.createControlUtf8(self.window, "STATIC", label, 0, 0);
            edit.* = try viewport.createControlUtf8(self.window, "EDIT", value, win.WS_TABSTOP | win.WS_BORDER | win.ES_AUTOHSCROLL, index + shortcut_edit_base_id);
            state.* = try viewport.createControl(self.window, "STATIC", "", 0, index + shortcut_state_base_id);
        }
        self.key_status = try viewport.createControl(self.window, "STATIC", "", 0, key_status_id);
        self.save = try viewport.createControl(self.window, "BUTTON", "キー設定を保存", win.WS_TABSTOP | win.BS_DEFPUSHBUTTON, ok_id);
        self.reset = try viewport.createControl(self.window, "BUTTON", "初期キーに戻す", win.WS_TABSTOP, reset_id);
        self.cancel = try viewport.createControl(self.window, "BUTTON", "閉じる", win.WS_TABSTOP, cancel_id);
    }

    fn applyFonts(self: *ShortcutDialog) void {
        self.shell.font.applyHierarchy(self.window, &.{}, &.{ self.instructions, self.key_status });
    }

    pub fn close(self: *ShortcutDialog) void {
        if (self.window != null) {
            _ = self.releaseParent();
        }
        self.shell.closeWindowWithProp(&self.window, windows.modal_dialog_property);
        if (self.editor) |*ed| ed.baseline.deinit();
        self.* = .{};
    }

    fn draftWith(self: *const ShortcutDialog, alloc: std.mem.Allocator) ![storage.action_count][]const u8 {
        var keys: [storage.action_count][]const u8 = undefined;
        for (self.edits, &keys, 0..) |edit, *value, i| {
            value.* = windows.text(edit, alloc) catch |failure| {
                for (keys[0..i]) |owned| alloc.free(owned);
                return failure;
            };
        }
        return keys;
    }

    fn draft(self: *const ShortcutDialog) !ShortcutDraft {
        return .{ .keys = try self.draftWith(allocator) };
    }

    fn setSaveEnabled(self: *ShortcutDialog, enabled: bool) void {
        if (self.save == null or self.last_save_enabled == enabled) return;
        self.last_save_enabled = enabled;
        _ = win.EnableWindow(self.save, @intFromBool(enabled));
    }

    fn setKeyStatus(self: *ShortcutDialog, value: []const u8, is_error: bool) void {
        const was_alert = self.key_status_banner.isAlert();
        _ = self.key_status_banner.setCached(&self.key_status_buf, self.key_status, value, is_error);
        if (was_alert != self.key_status_banner.isAlert()) self.rebuildAlertHandles();
    }

    fn readFailure(self: *ShortcutDialog) void {
        self.setKeyStatus("変更したキーを読み取れませんでした。", true);
        self.setSaveEnabled(false);
    }

    fn askDiscard(self: *ShortcutDialog, prompt: [:0]const u16) bool {
        const title = windows.wide("ショートカットを管理");
        const flags: win.UINT = win.MB_YESNO | win.MB_ICONQUESTION | win.MB_DEFBUTTON2;
        if (self.editor) |ed| {
            if (ed.vtable.confirm) |cb| return cb(ed.context, self.window, prompt, title, flags);
        }
        return windows.messageBoxW(self.window, prompt, title, flags) == win.IDYES;
    }

    fn requestClose(self: *ShortcutDialog) void {
        if (self.finishing or self.close_requested) return;
        const initial_ed = self.editor orelse return;
        self.finishing = true;
        var closed = false;
        defer if (!closed) {
            self.finishing = false;
        };
        var draft_stack = std.heap.stackFallback(1024, allocator);
        const draft_alloc = draft_stack.get();
        const pending_keys = self.draftWith(draft_alloc) catch return self.readFailure();
        defer for (pending_keys) |owned| draft_alloc.free(owned);
        if (!sameKeys(initial_ed.baseline.keys, pending_keys) and
            !self.askDiscard(windows.wide("未保存の変更を破棄して閉じますか？"))) return;
        // MessageBoxW runs a nested modal loop; re-validate liveness before touching self/editor.
        if (self.window == null or self.editor == null or self.close_requested) {
            closed = true;
            return;
        }
        const ed = self.editor.?;
        // Mark closing BEFORE releaseParent() so synchronous WM_ACTIVATE on parent sees isOpen() == false.
        self.close_requested = true;
        if (!self.releaseParent()) {
            self.close_requested = false;
            windows.setText(self.window, "親画面を有効にできませんでした。「閉じる」で再試行");
            return;
        }
        const on_closed = ed.vtable.onClosed;
        const ctx = ed.context;
        closed = true;
        self.close();
        if (on_closed) |cb| cb(ctx);
    }

    fn saveKeys(self: *ShortcutDialog) void {
        if (self.finishing) return;
        const initial_ed = self.editor orelse return;
        self.finishing = true;
        defer self.finishing = false;
        var pending = self.draft() catch return self.readFailure();
        var published = false;
        defer if (!published) pending.deinit();
        if (sameKeys(initial_ed.baseline.keys, pending.keys)) return;
        _ = bindings.validate(pending.keys) catch |failure| {
            self.setKeyStatus(keyError(failure), true);
            return;
        };
        const rewritten = pending.preserveEquivalent(initial_ed.baseline) catch return self.readFailure();
        if (!initial_ed.vtable.save(initial_ed.context, self.window, pending.keys)) {
            if (self.window == null or self.editor == null) return;
            self.setKeyStatus("キー設定を保存できませんでした。", true);
            return;
        }
        // Callback may have run a nested modal loop or destroyed this dialog.
        if (self.window == null or self.editor == null) return;
        const ed = &(self.editor.?);
        ed.baseline.deinit();
        ed.baseline = pending;
        ed.baseline_parsed = ParsedKey.parseAll(pending.keys);
        published = true;
        for (self.edits, pending.keys, rewritten) |field, key, changed| {
            if (changed) windows.setText(field, key);
        }
        self.refreshKeyStatus(true);
    }

    fn updateKeys(self: *ShortcutDialog) void {
        self.refreshKeyStatus(false);
    }

    fn rebuildAlertHandles(self: *ShortcutDialog) void {
        var count: usize = 0;
        if (self.key_status_banner.isAlert() and self.key_status != null) {
            self.alert_handles[count] = self.key_status;
            count += 1;
        }
        for (self.key_states, self.key_state_kinds) |state, kind| {
            if (kind == .duplicate and state != null) {
                self.alert_handles[count] = state;
                count += 1;
            }
        }
        self.alert_count = count;
    }

    fn refreshKeyStatus(self: *ShortcutDialog, just_saved: bool) void {
        if (self.key_status == null or self.edits[self.edits.len - 1] == null) return;
        const ed = self.editor orelse return;
        var draft_stack = std.heap.stackFallback(1024, allocator);
        const draft_alloc = draft_stack.get();
        const pending_keys = self.draftWith(draft_alloc) catch return self.readFailure();
        defer for (pending_keys) |owned| draft_alloc.free(owned);
        const inspected = bindings.inspect(pending_keys);
        var dirty = false;
        var alerts_changed = false;
        for (pending_keys, ed.baseline.keys, ed.baseline_parsed, self.key_states, &self.key_state_kinds, inspected.parsed, inspected.duplicates) |draft_key, saved, saved_parsed, state, *prev_kind, cur, duplicate| {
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
            if ((prev_kind.* == .duplicate) != duplicate) alerts_changed = true;
            if (prev_kind.* != next_kind) {
                prev_kind.* = next_kind;
                windows.setText(state, switch (next_kind) {
                    .duplicate => "重複",
                    .changed => "変更あり",
                    .empty, .unset => "",
                });
            }
        }
        if (alerts_changed) self.rebuildAlertHandles();
        if (inspected.err) |failure| {
            self.setSaveEnabled(false);
            self.setKeyStatus(keyError(failure), true);
            return;
        }
        self.setSaveEnabled(dirty);
        self.setKeyStatus(if (dirty) "未保存のキー変更があります。" else if (just_saved) "キー設定を保存し、反映しました。" else "キー設定に未保存の変更はありません。", false);
    }

    fn placeRect(self: *ShortcutDialog, hwnd: win.HWND, rect: layout_ui.Rect) void {
        self.shell.placeRect(hwnd, rect);
    }

    fn resize(self: *ShortcutDialog) void {
        if (self.cancel == null) return;
        self.shell.arrangeWithCapacity(self.window, 40, self, placeControlsErased);
    }

    fn measureMinHeightErased(ctx: *anyopaque) i32 {
        return @as(*ShortcutDialog, @ptrCast(@alignCast(ctx))).layoutPass(424, 0, false);
    }

    fn placeControlsErased(ctx: *anyopaque) void {
        const self: *ShortcutDialog = @ptrCast(@alignCast(ctx));
        const min_h = self.shell.cachedMinHeightSingle(0, self, measureMinHeightErased);
        const content = self.shell.viewport.layout(self.window, self.shell.dpi, .{ .width = 424, .height = min_h }, null) orelse return;
        _ = self.layoutPass(self.shell.dpi.fittingUnits(content.width), self.shell.dpi.fittingUnits(content.height), true);
    }

    fn layoutPass(self: *ShortcutDialog, width: i32, height: i32, apply: bool) i32 {
        const Space = layout_ui.Space;
        const m = layout_ui.Metrics.fromFont(self.shell.dpi, self.shell.font.line_height);
        const inner = (layout_ui.Rect{ .x = 0, .y = 0, .width = width, .height = height }).inset(Space.lg);
        var stack = if (apply) layout_ui.VStack.init(inner, Space.xs) else layout_ui.VStack.measure(inner.width, Space.xs);
        const input_width = @min(166, @divTrunc(width, 3));

        const instr_rect = stack.row(@max(34, m.caption * 2));
        if (apply) self.placeRect(self.instructions, instr_rect);
        for (self.labels, self.edits, self.key_states) |label, edit, state| {
            var row = layout_ui.HStack.init(stack.row(m.input), Space.sm);
            const state_rect = row.fixedRight(74);
            const edit_rect = row.fixedRight(input_width);
            const label_rect = row.fill();
            if (apply) {
                self.placeRect(state, state_rect);
                self.placeRect(edit, edit_rect);
                self.placeRect(label, label_rect);
            }
        }
        const status_rect = stack.row(@max(38, m.caption * 2));
        if (apply) self.placeRect(self.key_status, status_rect);
        {
            var footer_row = layout_ui.HStack.init(stack.bottomRow(m.button), Space.sm);
            const save_rect = footer_row.fixed(146);
            const reset_rect = footer_row.fixed(140);
            const cancel_rect = footer_row.fixedRight(90);
            if (apply) {
                self.placeRect(self.save, save_rect);
                self.placeRect(self.reset, reset_rect);
                self.placeRect(self.cancel, cancel_rect);
            }
        }
        return stack.requiredHeight(Space.lg);
    }

    fn releaseParent(self: *ShortcutDialog) bool {
        return self.owner.releaseAndRestoreFocus(self.window, support_document.modeless_document_property, self.original_focus);
    }

    fn requestCloseErased(ctx: *anyopaque) void {
        @as(*ShortcutDialog, @ptrCast(@alignCast(ctx))).requestClose();
    }

    fn applyFontsErased(ctx: *anyopaque) void {
        @as(*ShortcutDialog, @ptrCast(@alignCast(ctx))).applyFonts();
    }

    fn resizeErased(ctx: *anyopaque) void {
        @as(*ShortcutDialog, @ptrCast(@alignCast(ctx))).resize();
    }

    fn filterMessage(self: *ShortcutDialog, message: *win.MSG) bool {
        return self.shell.filterMessage(self.window, message, true, self, requestCloseErased, resizeErased);
    }

    pub fn handleDialogMessage(self: *ShortcutDialog, message: *win.MSG) bool {
        if (self.window == null or self.finishing or win.IsWindowVisible(self.window) == 0 or win.IsWindowEnabled(self.window) == 0) return false;
        if (self.scrollShortcutsWithWheel(message.*)) return true;
        if (self.capture(message.*)) return true;
        if (self.filterMessage(message)) return true;
        return false;
    }

    pub fn handleDialogMessageForRoot(self: *ShortcutDialog, root: win.HWND, message: *win.MSG) bool {
        if (self.window == null or self.window != root or self.finishing or
            win.IsWindowVisible(self.window) == 0 or win.IsWindowEnabled(self.window) == 0) return false;
        if (self.scrollShortcutsWithWheel(message.*)) return true;
        if (self.capture(message.*)) return true;
        return self.shell.filterMessageVerified(self.window, message, true, self, requestCloseErased, resizeErased);
    }

    fn scrollShortcutsWithWheel(self: *ShortcutDialog, message: win.MSG) bool {
        if (message.message != win.WM_MOUSEWHEEL or
            (message.hwnd != self.window and win.IsChild(self.window, message.hwnd) == 0)) return false;
        if (self.shell.viewport.wheel(self.window, message.wParam, self.shell.dpi)) self.resize();
        return true;
    }

    fn capture(self: *ShortcutDialog, message: win.MSG) bool {
        if (message.message != win.WM_KEYDOWN and message.message != win.WM_SYSKEYDOWN) return false;
        const focused = win.GetFocus();
        for (self.edits, 0..) |edit, index| {
            if (edit == null or edit != focused) continue;
            if (message.wParam == win.VK_ESCAPE and index == @intFromEnum(storage.Action.stop)) {
                windows.setText(edit, "Esc");
                return true;
            }
            const ctrl = win.GetKeyState(win.VK_CONTROL) < 0;
            const alt = win.GetKeyState(win.VK_MENU) < 0;
            const shift = win.GetKeyState(win.VK_SHIFT) < 0;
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

    fn ctlColorErased(ctx: *anyopaque, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) ?win.LRESULT {
        const self: *ShortcutDialog = @ptrCast(@alignCast(ctx));
        return windows.handleCtlColorRoles(message, wparam, lparam, .{
            .muted = &.{ self.instructions, self.key_status },
            .alert = self.alert_handles[0..self.alert_count],
        });
    }

    fn onNestedLoopErased(ctx: *anyopaque, entering: bool, is_menu: bool) void {
        const self: *ShortcutDialog = @ptrCast(@alignCast(ctx));
        if (self.editor) |ed| {
            if (ed.vtable.onNestedLoop) |cb| cb(ed.context, entering, is_menu);
        }
    }

    fn onDestroyErased(ctx: *anyopaque, hwnd: win.HWND) void {
        const self: *ShortcutDialog = @ptrCast(@alignCast(ctx));
        _ = win.RemovePropW(hwnd, windows.modal_dialog_property);
        self.close_requested = true;
        _ = self.releaseParent();
        var on_closed: ?*const fn (*anyopaque) void = null;
        var cb_ctx: *anyopaque = undefined;
        if (self.editor) |*ed| {
            on_closed = ed.vtable.onClosed;
            cb_ctx = ed.context;
            ed.baseline.deinit();
        }
        self.shell.deinit();
        self.* = .{};
        if (on_closed) |cb| cb(cb_ctx);
    }

    const window_hooks: window_shell.WindowHooks = .{
        .ctlColor = ctlColorErased,
        .applyFonts = applyFontsErased,
        .resize = resizeErased,
        .onNestedLoop = onNestedLoopErased,
        .onDestroy = onDestroyErased,
    };

    fn handleShortcutWindow(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) callconv(.winapi) win.LRESULT {
        const self = windows.bindWindow(ShortcutDialog, hwnd, message, lparam) orelse
            return WindowShell.handleUnboundWindow(hwnd, message, wparam, lparam, true);
        if (self.shell.handleCommon(hwnd, message, wparam, lparam, true, self, &window_hooks)) |result| return result;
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
                reset_id => if (notification == win.BN_CLICKED and !self.finishing) {
                    self.finishing = true;
                    for (self.edits, storage.default_shortcut_keys) |edit, key| windows.setText(edit, key);
                    self.finishing = false;
                    self.updateKeys();
                },
                shortcut_edit_base_id...(shortcut_edit_base_id + storage.action_count - 1) => if (notification == win.EN_CHANGE and !self.finishing) self.updateKeys(),
                else => return win.DefWindowProcW(hwnd, message, wparam, lparam),
            }
            return 0;
        }
        return win.DefWindowProcW(hwnd, message, wparam, lparam);
    }
};

pub fn selectJson(parent: win.HWND, export_data: bool) !?[]const u8 {
    const name = try allocator.alloc(u16, 32768);
    defer allocator.free(name);
    @memset(name, 0);
    if (export_data) {
        const proposed = windows.wide("ChatPalette.json");
        @memcpy(name[0..proposed.len], proposed);
    }
    var params: windows.OPENFILENAMEW = .{};
    params.lStructSize = @sizeOf(windows.OPENFILENAMEW);
    params.hwndOwner = parent;
    params.lpstrFilter = windows.wide("ChatPalette JSON (*.json)\x00*.json\x00");
    params.lpstrFile = @ptrCast(name.ptr);
    params.nMaxFile = @intCast(name.len);
    params.lpstrDefExt = windows.wide("json");
    const base_flags: win.DWORD = windows.OFN_EXPLORER | windows.OFN_PATHMUSTEXIST | windows.OFN_NOCHANGEDIR;
    const path_flags: win.DWORD = if (export_data) windows.OFN_NOREADONLYRETURN else windows.OFN_FILEMUSTEXIST;
    params.Flags = base_flags | path_flags;
    if (!windows.selectFileDialog(&params, export_data)) {
        if (windows.CommDlgExtendedError() != 0) return error.JsonFileDialog;
        return null;
    }
    const end = std.mem.indexOfScalar(u16, name, 0) orelse return error.JsonFileDialog;
    return try std.unicode.utf16LeToUtf8Alloc(allocator, name[0..end]);
}
