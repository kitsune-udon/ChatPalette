//! Management editor commit, discard, long-body roundtrip, undo, and native typeahead scenarios.
const std = @import("std");
const windows = @import("desktop_win");
const ui_contract = @import("ui_contract");
const ManagementId = ui_contract.ManagementId;
const win = windows.api;
const ui = @import("../harness.zig");
const support = @import("tool_support");
const files = support.files;
const storage = @import("storage");
const common = @import("common.zig");
const Report = common.Report;
const OwnedProduct = common.OwnedProduct;

pub fn expectNativeManagementSelection(scratch: std.mem.Allocator, app: OwnedProduct, manager: win.HWND, expected: storage.Item) !void {
    try common.chooseShared(manager);
    try common.countRows(manager, 2);
    const list = try ui.control(manager, @intFromEnum(ManagementId.list));
    if (win.GetWindowLongW(list, win.GWL_STYLE) & windows.LVS_OWNERDATA == 0) return error.ManagementListNotVirtual;
    _ = try ui.message(list, win.WM_KEYDOWN, win.VK_HOME, 0);
    _ = try ui.message(list, win.WM_KEYUP, win.VK_HOME, 0);
    if (try common.selectedRow(manager) != 0) return error.CannotChooseFirstManagementRow;
    _ = try ui.message(list, win.WM_CHAR, 'g', 1);
    if (try common.selectedRow(manager) != 1) return error.ManagementTypeaheadDidNotSelectExpectedRow;
    try ui.click(manager, @intFromEnum(ManagementId.edit));
    const editor = try ui.waitWindow(ui_contract.management_editor_class, windows.wide("弾幕を編集"), app.pid);
    try expectEditorValues(scratch, editor, expected.name, expected.text);
    try closeCleanEditor(editor, manager, app.pid);
}

fn longEditorBody(scratch: std.mem.Allocator, ending: []const u8) ![]const u8 {
    const head = "合成本文の先頭🌸：";
    const fragment = "長い日本語の本文／👏👩‍🚀／絵文字🌙と仮名。";
    const repeats = 30_000 / try std.unicode.calcUtf16LeLen(fragment);
    const tail_start = head.len + repeats * fragment.len;
    const body = try scratch.alloc(u8, tail_start + ending.len);
    @memcpy(body[0..head.len], head);
    for (0..repeats) |i| {
        const start = head.len + i * fragment.len;
        @memcpy(body[start..][0..fragment.len], fragment);
    }
    @memcpy(body[tail_start..], ending);
    return body;
}

pub fn addFixtureRow(scratch: std.mem.Allocator, installation: std.fs.Dir, db_absolute: []const u8, manager: win.HWND, pid: u32, before: storage.Data, report: *Report) !storage.Snapshot {
    try common.countRows(manager, 1);
    const before_edit = try files.readDigest(installation, common.db_path);
    try ui.click(manager, @intFromEnum(ManagementId.add));
    const editor = try ui.waitWindow(ui_contract.management_editor_class, null, pid);
    const name = try ui.control(editor, @intFromEnum(ManagementId.name));
    const text = try ui.control(editor, @intFromEnum(ManagementId.body));
    try ui.setText(name, common.created_name);
    try ui.click(editor, win.IDOK);
    if (win.IsWindowVisible(editor) == 0 or !std.mem.eql(u8, try ui.readText(scratch, name), common.created_name))
        return error.RejectedEditLostDraft;
    try common.expectDigest(installation, common.db_path, before_edit);
    report.editor.rejection_preserved_draft = true;

    report.stage = "editor-long-save";
    const created_text = try longEditorBody(scratch, "原文の末尾🎉");
    report.editor.long_text_utf16_units = try std.unicode.calcUtf16LeLen(created_text);
    try ui.setText(text, created_text);
    try expectEditorValues(scratch, editor, common.created_name, created_text);
    try ui.click(editor, win.IDOK);
    try ui.waitClosed(editor, pid);
    try common.countRows(manager, 2);
    var saved = try ui.readDatabase(db_absolute);
    errdefer saved.deinit();
    if (saved.data.shared_items.len != 2) return error.ItemCommitWasNotSingular;
    const added = saved.data.shared_items[1];
    if (added.id.len == 0 or std.mem.eql(u8, added.id, before.shared_items[0].id) or
        !std.mem.eql(u8, added.name, common.created_name) or !std.mem.eql(u8, added.text, created_text) or added.slot != 0)
        return error.SavedItemMismatch;
    var preserved = saved.data;
    preserved.shared_items = preserved.shared_items[0..1];
    if (!before.eql(preserved)) return error.EditChangedOtherValues;
    report.editor.commit_reloaded_once = true;
    return saved;
}

pub fn checkEditorHistory(scratch: std.mem.Allocator, installation: std.fs.Dir, path: []const u8, manager: win.HWND, pid: u32, original: storage.Data, report: *Report) !void {
    report.stage = "editor-long-reopen";
    const initial = original.shared_items[1];
    var editor = try openLastEditor(manager, pid);
    try expectEditorValues(scratch, editor, initial.name, initial.text);
    report.editor.long_text_reopened = true;

    const committed_digest = try files.readDigest(installation, common.db_path);
    const draft_body = try longEditorBody(scratch, "保存しない下書きの末尾🙈");
    try ui.setText(try ui.control(editor, @intFromEnum(ManagementId.name)), common.draft_name);
    try ui.setText(try ui.control(editor, @intFromEnum(ManagementId.body)), draft_body);
    try expectEditorValues(scratch, editor, common.draft_name, draft_body);

    report.stage = "editor-discard-no";
    try answerEditorDiscard(scratch, editor, pid, win.IDNO);
    if (!ui.waitUntilEnabled(editor, pid) or win.IsWindowVisible(editor) == 0 or
        win.IsWindowEnabled(manager) != 0)
        return error.DeclinedDiscardLostEditorModality;
    try expectEditorValues(scratch, editor, common.draft_name, draft_body);
    try common.expectDigest(installation, common.db_path, committed_digest);
    report.editor.discard_no_preserved_draft_and_disabled_parent = true;

    report.stage = "editor-discard-yes";
    try answerEditorDiscard(scratch, editor, pid, win.IDYES);
    try ui.waitClosed(editor, pid);
    if (!ui.waitUntilEnabled(manager, pid)) return error.DiscardDidNotEnableManagement;
    try common.expectDigest(installation, common.db_path, committed_digest);
    try common.expectDb(path, original);
    report.editor.discard_yes_restored_parent = true;

    report.stage = "editor-long-change";
    editor = try openLastEditor(manager, pid);
    try expectEditorValues(scratch, editor, initial.name, initial.text);
    const changed_body = try longEditorBody(scratch, "保存した変更の末尾🧪");
    try ui.setText(try ui.control(editor, @intFromEnum(ManagementId.body)), changed_body);
    try expectEditorValues(scratch, editor, initial.name, changed_body);
    try ui.click(editor, win.IDOK);
    try ui.waitClosed(editor, pid);
    var edited_items = [2]storage.Item{ original.shared_items[0], initial };
    edited_items[1].text = changed_body;
    var edited = original;
    edited.shared_items = &edited_items;
    try common.expectDb(path, edited);
    editor = try openLastEditor(manager, pid);
    try expectEditorValues(scratch, editor, initial.name, changed_body);
    try closeCleanEditor(editor, manager, pid);
    report.editor.long_change_saved_and_reopened = true;

    report.stage = "editor-long-undo";
    if (!ui.waitUntilEnabled(try ui.control(manager, @intFromEnum(ManagementId.undo)), pid)) return error.LongEditDidNotCreateUndo;
    try ui.click(manager, @intFromEnum(ManagementId.undo));
    try common.expectDb(path, original);
    editor = try openLastEditor(manager, pid);
    try expectEditorValues(scratch, editor, initial.name, initial.text);
    try closeCleanEditor(editor, manager, pid);
    report.editor.undo_restored_long_text = true;
}

fn openLastEditor(manager: win.HWND, pid: u32) !win.HWND {
    try common.countRows(manager, 2);
    const list = try ui.control(manager, @intFromEnum(ManagementId.list));
    _ = try ui.message(list, win.WM_KEYDOWN, win.VK_END, 0);
    _ = try ui.message(list, win.WM_KEYUP, win.VK_END, 0);
    if (try common.selectedRow(manager) != 1 or win.IsWindowEnabled(try ui.control(manager, @intFromEnum(ManagementId.edit))) == 0)
        return error.CannotEditSavedRow;
    try ui.click(manager, @intFromEnum(ManagementId.edit));
    const editor = try ui.waitWindow(ui_contract.management_editor_class, windows.wide("弾幕を編集"), pid);
    if (win.GetWindow(editor, win.GW_OWNER) != manager or win.IsWindowEnabled(manager) != 0)
        return error.EditorDidNotDisableOwnedManager;
    return editor;
}

fn expectEditorValues(scratch: std.mem.Allocator, editor: win.HWND, name: []const u8, body: []const u8) !void {
    if (!std.mem.eql(u8, try ui.readText(scratch, try ui.control(editor, @intFromEnum(ManagementId.name))), name))
        return error.EditorNameMismatch;
    if (!std.mem.eql(u8, try ui.readText(scratch, try ui.control(editor, @intFromEnum(ManagementId.body))), body))
        return error.EditorBodyMismatch;
}

fn answerEditorDiscard(scratch: std.mem.Allocator, editor: win.HWND, pid: u32, answer: c_int) !void {
    try ui.postDialogCommand(editor, pid, win.IDCANCEL);
    const prompt = try ui.waitWindow(windows.wide("#32770"), windows.wide("未保存の変更"), pid);
    errdefer if (ui.windowPid(prompt) == pid) ui.clickDialog(prompt, win.IDYES) catch {};
    if (win.GetWindow(prompt, win.GW_OWNER) != editor or
        !common.includes(try common.modalText(scratch, prompt), "保存せずに閉じますか？"))
        return error.UnexpectedEditorDiscardPrompt;
    try ui.clickDialog(prompt, answer);
    try ui.waitClosed(prompt, pid);
}

fn closeCleanEditor(editor: win.HWND, manager: win.HWND, pid: u32) !void {
    try ui.postDialogCommand(editor, pid, win.IDCANCEL);
    try ui.waitClosed(editor, pid);
    if (!ui.waitUntilEnabled(manager, pid)) return error.ClosingEditorDidNotEnableManagement;
}
