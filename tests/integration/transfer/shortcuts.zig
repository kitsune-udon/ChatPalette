//! Shortcut dialog validation, chord capture, wheel scrolling, commit-failure retry, and restart scenarios.
const std = @import("std");
const windows = @import("desktop_win");
const ui_contract = @import("ui_contract");
const win = windows.api;
const ui = @import("../harness.zig");
const viewport = @import("../transfer_viewport.zig");
const support = @import("tool_support");
const files = support.files;
const storage = @import("storage");
const common = @import("common.zig");
const Report = common.Report;
const ShortcutKeys = common.ShortcutKeys;
const OwnedProduct = common.OwnedProduct;
const PaletteKey = common.PaletteKey;

pub fn remappedKeys(original: ShortcutKeys) ShortcutKeys {
    var keys = original;
    keys[@intFromEnum(storage.Action.palette)] = PaletteKey.initial.setting();
    keys[@intFromEnum(storage.Action.profile1)] = "";
    keys[@intFromEnum(storage.Action.stop)] = "^+F10";
    std.mem.swap([]const u8, &keys[@intFromEnum(storage.Action.chat_focus)], &keys[@intFromEnum(storage.Action.chat_clear)]);
    return keys;
}

pub fn retriedKeys(committed: ShortcutKeys) ShortcutKeys {
    var keys = committed;
    keys[@intFromEnum(storage.Action.palette)] = PaletteKey.retry.setting();
    keys[@intFromEnum(storage.Action.stop)] = "^+F9";
    return keys;
}

pub fn expectPublishedShortcuts(scratch: std.mem.Allocator, app: OwnedProduct, parent: win.HWND, expected: ShortcutKeys) !void {
    const editor = try ui.openShortcutEditor(app, parent);
    errdefer ui.cleanupShortcutEditor(app, editor);
    try ui.expectShortcutFields(scratch, editor, expected);
    try ui.postDialogCommand(editor, app.pid, win.IDCANCEL);
    try ui.expectShortcutEditorClosed(app, parent, editor);
}

pub fn exerciseShortcutEditor(scratch: std.mem.Allocator, installation: std.fs.Dir, path: []const u8, app: OwnedProduct, manager: win.HWND, palette: win.HWND, original: storage.Data, report: *Report) !storage.Data {
    report.stage = "shortcut-open";
    const baseline_keys = original.preferences.shortcut_keys;
    const db_digest = try files.readDigest(installation, common.db_path);
    var editor = try ui.openShortcutEditor(app, manager);
    errdefer ui.cleanupShortcutEditor(app, editor);
    try ui.expectShortcutFields(scratch, editor, baseline_keys);
    report.stage = "shortcut-narrow-wheel";
    try verifyShortcutViewport(app, manager, editor, report);
    report.stage = "shortcut-equivalent";
    try waitShortcutButton(editor, win.IDOK, false);
    if (win.GetDlgItem(editor, 200) != null) return error.UnexpectedShortcutItemSection;
    const focus_field = try ui.shortcutField(editor, .chat_focus);
    try ui.setText(focus_field, "!^F");
    try ui.postDialogCommand(editor, app.pid, win.IDOK);
    try waitShortcutButton(editor, win.IDOK, false);
    try ui.waitShortcutStatus(editor, common.shortcut_key_status_id, "未保存の変更はありません");
    if (try ui.message(try ui.shortcutStateField(editor, .chat_focus), win.WM_GETTEXTLENGTH, 0, 0) != 0)
        return error.EquivalentShortcutMarkedDirty;
    try common.expectDigest(installation, common.db_path, db_digest);
    try ui.expectShortcutEditorActive(app, manager, editor);
    try ui.setText(focus_field, baseline_keys[@intFromEnum(storage.Action.chat_focus)]);

    report.stage = "shortcut-duplicate";
    var draft = baseline_keys;
    const clear = @intFromEnum(storage.Action.chat_clear);
    const stop = @intFromEnum(storage.Action.stop);
    draft[clear] = "!^Q";
    try ui.setText(try ui.shortcutField(editor, .chat_clear), draft[clear]);
    try rejectShortcutSave(app, manager, editor, common.duplicate_shortcut_warning);
    try ui.expectShortcutFields(scratch, editor, draft);
    try common.expectDigest(installation, common.db_path, db_digest);
    report.shortcuts.duplicate_rejected = true;

    report.stage = "shortcut-required";
    draft[clear] = baseline_keys[clear];
    draft[stop] = "";
    try ui.setText(try ui.shortcutField(editor, .chat_clear), draft[clear]);
    try ui.setText(try ui.shortcutField(editor, .stop), draft[stop]);
    try rejectShortcutSave(app, manager, editor, "停止にはキーが必要です。");
    try ui.expectShortcutFields(scratch, editor, draft);
    try common.expectDigest(installation, common.db_path, db_digest);
    report.shortcuts.required_rejected = true;

    report.stage = "shortcut-discard-no";
    try ui.postDialogCommand(editor, app.pid, win.IDCANCEL);
    try answerShortcutDiscard(scratch, editor, app.pid, win.IDNO);
    try ui.expectShortcutEditorActive(app, manager, editor);
    try ui.expectShortcutFields(scratch, editor, draft);
    try common.expectDigest(installation, common.db_path, db_digest);
    report.shortcuts.discard_no_preserved_draft = true;

    report.stage = "shortcut-discard-yes";
    try ui.postDialogCommand(editor, app.pid, win.IDCANCEL);
    try answerShortcutDiscard(scratch, editor, app.pid, win.IDYES);
    try ui.expectShortcutEditorClosed(app, manager, editor);
    try common.expectDigest(installation, common.db_path, db_digest);
    try common.expectDb(path, original);
    report.shortcuts.discard_yes_preserved_database = true;

    report.stage = "shortcut-capture";
    editor = try ui.openShortcutEditor(app, manager);
    try ui.expectShortcutFields(scratch, editor, baseline_keys);
    const capture_field = try ui.shortcutField(editor, .palette);
    try injectPaletteChord(app, editor, capture_field, .initial);
    try waitForShortcutField(capture_field, PaletteKey.initial.setting());
    report.shortcuts.chord_captured = true;

    report.stage = "shortcut-save";
    var expected = original;
    expected.preferences.shortcut_keys = remappedKeys(baseline_keys);
    for (expected.preferences.shortcut_keys[1..], baseline_keys[1..], 1..) |key, prior, i| {
        if (!std.mem.eql(u8, prior, key)) try ui.setText(try ui.shortcutField(editor, @enumFromInt(i)), key);
    }
    try ui.expectShortcutFields(scratch, editor, expected.preferences.shortcut_keys);
    const equivalent = try ui.shortcutField(editor, .reactions_show);
    try ui.setText(equivalent, "!^R");
    try ui.postDialogCommand(editor, app.pid, win.IDOK);
    try ui.waitShortcutStatus(editor, common.shortcut_key_status_id, "キー設定を保存し");
    try ui.expectShortcutEditorActive(app, manager, editor);
    try ui.expectShortcutFields(scratch, editor, expected.preferences.shortcut_keys);
    try common.expectDb(path, expected);
    report.shortcuts.equivalent_spelling_preserved = true;
    try waitShortcutButton(editor, win.IDOK, false);
    try ui.postDialogCommand(editor, app.pid, win.IDCANCEL);
    try ui.expectShortcutEditorClosed(app, manager, editor);
    editor = try ui.openShortcutEditor(app, manager);
    try ui.expectShortcutFields(scratch, editor, expected.preferences.shortcut_keys);
    report.shortcuts.saved_and_reopened = true;

    report.stage = "shortcut-reject-after-save";
    const saved_digest = try files.readDigest(installation, common.db_path);
    const clear_field = try ui.shortcutField(editor, .chat_clear);
    try ui.setText(clear_field, "+^f11");
    try rejectShortcutSave(app, manager, editor, common.duplicate_shortcut_warning);
    try ui.setText(clear_field, expected.preferences.shortcut_keys[clear]);
    try ui.postDialogCommand(editor, app.pid, win.IDCANCEL);
    try ui.expectShortcutEditorClosed(app, manager, editor);
    try common.expectDigest(installation, common.db_path, saved_digest);

    report.stage = "shortcut-live-binding";
    const shown = try showPaletteWithShortcut(app, manager, .initial);
    if (shown != palette) return error.PaletteWindowReplacedDuringShortcut;
    report.shortcuts.live_palette_uses_new_key = true;
    report.shortcuts.rejected_draft_kept_live_key = true;
    try hidePalette(app, palette);
    return exerciseShortcutCommitFailure(scratch, installation, path, app, manager, palette, expected, report);
}

fn exerciseShortcutCommitFailure(scratch: std.mem.Allocator, installation: std.fs.Dir, path: []const u8, app: OwnedProduct, manager: win.HWND, palette: win.HWND, committed: storage.Data, report: *Report) !storage.Data {
    const previous = committed.preferences.shortcut_keys;
    var expected = committed;
    const draft = retriedKeys(previous);
    expected.preferences.shortcut_keys = draft;
    const digest = try files.readDigest(installation, common.db_path);
    var editor: win.HWND = null;
    errdefer ui.cleanupShortcutEditor(app, editor);

    // Once the old binding is observed outside the modal editor, reproduce the
    // same error again so retry can use the unchanged, still-open draft.
    for (0..2) |iteration| {
        report.stage = if (iteration == 0) "shortcut-commit-failure" else "shortcut-commit-failure-for-retry";
        editor = try ui.openShortcutEditor(app, manager);
        try ui.expectShortcutFields(scratch, editor, previous);
        try ui.setText(try ui.shortcutField(editor, .palette), PaletteKey.retry.setting());
        try ui.setText(try ui.shortcutField(editor, .stop), draft[@intFromEnum(storage.Action.stop)]);
        try ui.expectShortcutFields(scratch, editor, draft);

        {
            var reader = try common.holdShortcutReadLock(path);
            defer reader.close();
            defer reader.rollback();
            try common.proveShortcutCommitBlocked(path, PaletteKey.retry.setting());
            try ui.postDialogCommand(editor, app.pid, win.IDOK);
            const notice = try ui.waitWindow(windows.wide("#32770"), windows.wide("操作に失敗しました"), app.pid);
            errdefer _ = win.PostMessageW(notice, win.WM_CLOSE, 0, 0);
            const message = try common.modalText(scratch, notice);
            if (win.GetWindow(notice, win.GW_OWNER) != editor or
                !std.mem.eql(u8, message, @errorName(error.DatabaseLocked)))
                return error.UnexpectedShortcutCommitFailure;
            report.shortcuts.commit_failure_notification = message;
            try common.closeOk(notice, app.pid);
            try ui.expectShortcutEditorActive(app, manager, editor);
            try ui.expectShortcutFields(scratch, editor, draft);
            try common.expectDigest(installation, common.db_path, digest);
            try reader.exec("ROLLBACK");
        }
        try common.expectDb(path, committed);
        report.shortcuts.commit_failure_count += 1;
        report.shortcuts.commit_failure_kept_draft_and_db = true;
        if (iteration != 0) break;

        report.stage = "shortcut-commit-failure-live-key";
        try ui.postDialogCommand(editor, app.pid, win.IDCANCEL);
        try answerShortcutDiscard(scratch, editor, app.pid, win.IDYES);
        try ui.expectShortcutEditorClosed(app, manager, editor);
        if (try showPaletteWithShortcut(app, manager, .initial) != palette)
            return error.FailedCommitChangedLivePaletteBinding;
        try hidePalette(app, palette);
        report.shortcuts.commit_failure_kept_live_key = true;
    }

    report.stage = "shortcut-commit-retry";
    try ui.postDialogCommand(editor, app.pid, win.IDOK);
    try ui.waitShortcutStatus(editor, common.shortcut_key_status_id, "キー設定を保存し");
    try ui.expectShortcutEditorActive(app, manager, editor);
    try ui.expectShortcutFields(scratch, editor, draft);
    try ui.postDialogCommand(editor, app.pid, win.IDCANCEL);
    try ui.expectShortcutEditorClosed(app, manager, editor);
    try common.expectDb(path, expected);
    editor = try ui.openShortcutEditor(app, manager);
    try ui.expectShortcutFields(scratch, editor, draft);
    try ui.postDialogCommand(editor, app.pid, win.IDCANCEL);
    try ui.expectShortcutEditorClosed(app, manager, editor);
    report.shortcuts.commit_retry_saved_retained_draft = true;
    if (try showPaletteWithShortcut(app, manager, .retry) != palette)
        return error.ShortcutRetryDidNotPublishLivePaletteBinding;
    report.shortcuts.commit_retry_live_key = true;
    return expected;
}

fn hidePalette(app: OwnedProduct, palette: win.HWND) !void {
    try app.checkWindow(palette);
    _ = try ui.message(palette, win.WM_CLOSE, 0, 0);
    try ui.waitClosed(palette, app.pid);
}

pub fn observeShortcutRestart(scratch: std.mem.Allocator, installation: std.fs.Dir, installation_path: []const u8, exe: []const u8, report: *Report) !void {
    report.stage = "shortcut-restart";
    const app = try OwnedProduct.wait(scratch, installation_path, exe);
    defer _ = win.CloseHandle(app.handle);
    errdefer app.abort();
    if (app.pid == report.process.first_app_pid.?) return error.RestartReusedOriginalProcess;
    report.process.shortcut_restart_pid = app.pid;
    const manager = try ui.management(app.host, app.pid);
    const editor = try ui.openShortcutEditor(app, manager);
    errdefer ui.cleanupShortcutEditor(app, editor);
    try ui.expectShortcutFields(scratch, editor, retriedKeys(remappedKeys(common.baseline().preferences.shortcut_keys)));
    try ui.postDialogCommand(editor, app.pid, win.IDCANCEL);
    try ui.expectShortcutEditorClosed(app, manager, editor);
    report.shortcuts.keys_after_restart = true;
    report.stage = "shortcut-restart-binding";
    _ = try showPaletteWithShortcut(app, manager, .retry);
    report.shortcuts.restarted_palette_uses_new_key = true;
    try app.quit();
    const digest = files.hex(try files.readDigest(installation, common.db_path));
    if (!std.mem.eql(u8, &digest, &report.shortcuts.db_sha256.?)) return error.RestartChangedSavedValues;
}

fn verifyShortcutViewport(app: OwnedProduct, manager: win.HWND, editor: win.HWND, report: *Report) !void {
    report.viewport.shortcut_minimum_track = try viewport.observeMinimumTrack(editor);
    const previous = win.SetThreadDpiAwarenessContext(win.GetWindowDpiAwarenessContext(editor)) orelse
        return error.CannotMatchProductDpiCoordinates;
    defer _ = win.SetThreadDpiAwarenessContext(previous);
    const restore = try viewport.windowExtent(editor);
    errdefer viewport.resizeWithTrackLimits(editor, restore) catch {};
    const dpi: windows.Dpi = .{ .value = report.viewport.shortcut_minimum_track.?.window_dpi };
    const notch = dpi.pixels(96);
    try viewport.resizeWithTrackLimits(editor, .{ .width = dpi.pixels(380), .height = dpi.pixels(220) });
    const save = try ui.control(editor, win.IDOK);
    _ = try ui.message(editor, win.WM_VSCROLL, win.SB_TOP, 0);
    if (try viewport.clientContains(editor, save, false)) return error.ShortcutViewportWasNotNarrowed;
    const start = try shortcutScrollInfo(editor);
    const last = start.nMax + 1 - @as(i32, @intCast(start.nPage));
    if (start.nPos != 0 or last < notch) return error.ShortcutViewportHasNoWheelRange;

    try postShortcutWheel(try ui.shortcutField(editor, .palette), app, -win.WHEEL_DELTA);
    try waitShortcutScroll(editor, notch);
    report.viewport.shortcut_focused_key_field_wheel_scrolled = true;
    report.viewport.shortcut_wheel_pixels_per_notch = notch;
    try postShortcutWheel(editor, app, -8 * win.WHEEL_DELTA);
    try waitShortcutScroll(editor, last);
    if (!try viewport.clientContains(editor, save, false)) return error.ShortcutWheelDidNotRevealSave;
    try viewport.resizeWithTrackLimits(editor, restore);
    _ = try ui.message(editor, win.WM_VSCROLL, win.SB_TOP, 0);
    try ui.expectShortcutEditorActive(app, manager, editor);
    report.viewport.shortcut_wheel_reached_save_button = true;
}

fn shortcutScrollInfo(editor: win.HWND) !win.SCROLLINFO {
    var info = std.mem.zeroes(win.SCROLLINFO);
    info.cbSize = @sizeOf(win.SCROLLINFO);
    info.fMask = win.SIF_POS | win.SIF_PAGE | win.SIF_RANGE;
    if (win.GetScrollInfo(editor, win.SB_VERT, &info) == 0) return error.ShortcutViewportScrollInformationMissing;
    return info;
}

fn postShortcutWheel(target: win.HWND, app: OwnedProduct, delta: i16) !void {
    try app.checkWindow(target);
    const unsigned: u16 = @bitCast(delta);
    if (win.PostMessageW(target, win.WM_MOUSEWHEEL, @as(usize, unsigned) << 16, 0) == 0)
        return error.CannotPostShortcutWheel;
}

fn waitShortcutScroll(editor: win.HWND, expected: i32) !void {
    const started = win.GetTickCount64();
    while (win.GetTickCount64() - started < 1500) {
        if ((try shortcutScrollInfo(editor)).nPos == expected) {
            // The UI thread publishes scroll info before moving the child windows.
            _ = try ui.message(editor, win.WM_NULL, 0, 0);
            if ((try shortcutScrollInfo(editor)).nPos == expected) return;
        }
        std.Thread.sleep(15 * std.time.ns_per_ms);
    }
    return error.ShortcutWheelDidNotMoveViewport;
}

fn rejectShortcutSave(app: OwnedProduct, parent: win.HWND, editor: win.HWND, expected: []const u8) !void {
    try ui.postDialogCommand(editor, app.pid, win.IDOK);
    try ui.waitShortcutStatus(editor, common.shortcut_key_status_id, expected);
    try waitShortcutButton(editor, win.IDOK, false);
    try ui.expectShortcutEditorActive(app, parent, editor);
}

fn answerShortcutDiscard(scratch: std.mem.Allocator, editor: win.HWND, pid: u32, answer: c_int) !void {
    const prompt = try ui.waitWindow(windows.wide("#32770"), common.shortcut_title, pid);
    errdefer if (ui.windowPid(prompt) == pid) ui.clickDialog(prompt, win.IDYES) catch {};
    if (win.GetWindow(prompt, win.GW_OWNER) != editor or
        !common.includes(try common.modalText(scratch, prompt), "未保存の変更を破棄して閉じますか？"))
        return error.UnexpectedShortcutDiscardPrompt;
    try ui.clickDialog(prompt, answer);
    try ui.waitClosed(prompt, pid);
}

fn waitShortcutButton(editor: win.HWND, id: c_int, enabled: bool) !void {
    const button = try ui.control(editor, id);
    const start = win.GetTickCount64();
    while (win.GetTickCount64() - start < common.step_timeout_ms) {
        if ((win.IsWindowEnabled(button) != 0) == enabled) return;
        std.Thread.sleep(20 * std.time.ns_per_ms);
    }
    return error.UnexpectedShortcutButtonState;
}

fn waitForShortcutField(field: win.HWND, expected: []const u8) !void {
    const start = win.GetTickCount64();
    while (win.GetTickCount64() - start < common.step_timeout_ms) {
        if (try ui.message(field, win.WM_GETTEXTLENGTH, 0, 0) > 0) {
            var poll = std.heap.ArenaAllocator.init(common.allocator);
            defer poll.deinit();
            if (std.mem.eql(u8, try ui.readText(poll.allocator(), field), expected)) return;
        }
        std.Thread.sleep(20 * std.time.ns_per_ms);
    }
    return error.PaletteChordWasNotCaptured;
}

fn showPaletteWithShortcut(app: OwnedProduct, parent: win.HWND, key: PaletteKey) !win.HWND {
    var before: win.HWND = null;
    while (win.FindWindowExW(null, before, ui_contract.palette_class, null)) |window| {
        before = window;
        if (ui.windowPid(window) == app.pid and win.IsWindowVisible(window) != 0)
            return error.PaletteAlreadyVisibleBeforeShortcut;
    }
    try injectPaletteChord(app, parent, null, key);
    return ui.waitWindow(ui_contract.palette_class, null, app.pid);
}

fn injectPaletteChord(app: OwnedProduct, window: win.HWND, capture_field: win.HWND, key: PaletteKey) !void {
    try noInterferingKeys(key);
    try activateShortcutTarget(app, window);
    try noInterferingKeys(key);
    try app.checkWindow(window);
    if (capture_field != null) {
        try app.checkWindow(capture_field);
        const thread = win.GetWindowThreadProcessId(window, null);
        var info = std.mem.zeroes(win.GUITHREADINFO);
        info.cbSize = @sizeOf(win.GUITHREADINFO);
        if (win.GetGUIThreadInfo(thread, &info) == 0 or info.hwndFocus != capture_field) return error.ShortcutFieldNotFocused;
    }
    const vk = @intFromEnum(key);
    const keys = [_]u16{ win.VK_LCONTROL, win.VK_LSHIFT, vk, vk, win.VK_LSHIFT, win.VK_LCONTROL };
    var events: [keys.len]win.INPUT = @splat(std.mem.zeroes(win.INPUT));
    const released_start = keys.len / 2;
    for (keys, &events, 0..) |virtual_key, *event, index| {
        event.type = win.INPUT_KEYBOARD;
        event.u.ki.wVk = virtual_key;
        event.u.ki.dwFlags = if (index >= released_start) win.KEYEVENTF_KEYUP else 0;
    }
    try app.checkWindow(window);
    if (win.GetForegroundWindow() != window) return error.ShortcutTargetNotForeground;
    const sent = win.SendInput(events.len, &events, @sizeOf(win.INPUT));
    if (sent == events.len) return;
    // Release only the keys that this trial pressed and did not already release.
    const remaining = if (sent <= released_start) events[events.len - sent ..] else events[sent..];
    if (remaining.len != 0) _ = win.SendInput(@intCast(remaining.len), remaining.ptr, @sizeOf(win.INPUT));
    return error.ShortcutInputWasIncomplete;
}

fn noInterferingKeys(key: PaletteKey) !void {
    for ([_]c_int{ win.VK_CONTROL, win.VK_SHIFT, win.VK_MENU, win.VK_LWIN, win.VK_RWIN, @intFromEnum(key) }) |virtual_key| {
        if (win.GetAsyncKeyState(virtual_key) < 0) return error.ShortcutTestKeyAlreadyHeld;
    }
}

fn activateShortcutTarget(app: OwnedProduct, window: win.HWND) !void {
    try app.checkWindow(window);
    if (win.IsWindowEnabled(window) == 0) return error.ShortcutTargetNotReady;
    ui.activateOwnedWindow(window, app.pid, 600) catch |failure| return switch (failure) {
        error.WindowNotReady => error.ShortcutTargetNotReady,
        error.WindowNotForeground => error.ShortcutTargetNotForeground,
        else => failure,
    };
    try app.checkWindow(window);
}
