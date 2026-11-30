//! File picker automation, JSON2 export/import/backup verification, and preservation checks.
const std = @import("std");
const windows = @import("desktop_win");
const win = windows.api;
const ui = @import("../harness.zig");
const support = @import("tool_support");
const files = support.files;
const common = @import("common.zig");
const ProductMenu = common.ProductMenu;

pub const Transfer = union(enum) {
    export_file: []const u8,
    export_existing: []const u8,
    cancel_picker,
    import_invalid: []const u8,
    import_no: []const u8,
    import_locked: []const u8,
    import_yes: []const u8,
};

pub fn transfer(scratch: std.mem.Allocator, host: win.HWND, pid: u32, step: Transfer) !void {
    const command: ProductMenu = switch (step) {
        .export_file, .export_existing => .export_data,
        else => .import_data,
    };
    try ui.postMenuCommand(host, pid, command);
    try driveTransfer(scratch, host, pid, step);
    try ui.synchronizeHost(host, pid);
}

fn driveTransfer(scratch: std.mem.Allocator, host: win.HWND, pid: u32, step: Transfer) !void {
    const picker = try waitForPicker(pid);
    errdefer _ = win.PostMessageW(picker.window, win.WM_CLOSE, 0, 0);
    if (step == .cancel_picker) {
        try ui.clickDialog(picker.window, win.IDCANCEL);
        return ui.waitClosed(picker.window, pid);
    }
    const path = switch (step) {
        .export_file, .export_existing, .import_invalid, .import_no, .import_locked, .import_yes => |value| value,
        .cancel_picker => unreachable,
    };
    try typePickerFilename(scratch, picker, path, pid);
    try ui.clickDialog(picker.window, win.IDOK);
    try ui.waitClosed(picker.window, pid);
    switch (step) {
        .export_file => {},
        .export_existing => try acceptError(scratch, pid, "PathAlreadyExists"),
        .import_invalid => try acceptError(scratch, pid, "InvalidJson"),
        .import_yes, .import_locked, .import_no => {
            const title = windows.wide("ユーザーデータのインポート");
            const confirm = try ui.waitWindow(windows.wide("#32770"), title, pid);
            errdefer _ = win.PostMessageW(confirm, win.WM_CLOSE, 0, 0);
            const prompt = try common.modalText(scratch, confirm);
            if (!common.includes(prompt, std.fs.path.basename(path)) or !common.includes(prompt, "全データを置き換えます") or
                !common.includes(prompt, "弾幕 ") or !common.includes(prompt, "配信者 ") or !common.includes(prompt, "登録 "))
                return error.ImportConfirmationOmittedData;
            if (step == .import_no) {
                if (ui.windowPid(host) != pid) return error.ForeignProductProcess;
                for ([_]ProductMenu{ .import_data, .export_data }) |command|
                    _ = try ui.message(host, win.WM_COMMAND, @intFromEnum(command), 0);
                if (ui.windowPid(confirm) != pid or win.IsWindowVisible(confirm) == 0 or win.IsWindowEnabled(confirm) == 0)
                    return error.NestedTransferChangedConfirmation;
            }
            try ui.clickDialog(confirm, if (step == .import_no) win.IDNO else win.IDYES);
            try ui.waitClosed(confirm, pid);
            if (step == .import_locked) return acceptError(scratch, pid, "DatabaseLocked");
            if (step == .import_yes) {
                const completed = try ui.waitWindow(windows.wide("#32770"), title, pid);
                errdefer _ = win.PostMessageW(completed, win.WM_CLOSE, 0, 0);
                const response = try common.modalText(scratch, completed);
                if (!common.includes(response, "取込前のバックアップ") or !common.includes(response, common.backup_prefix) or
                    !(common.includes(response, "ユーザーデータを取り込みました") or common.includes(response, "ユーザーデータを保存しました")))
                    return error.ImportCompletionOmittedBackup;
                try common.closeOk(completed, pid);
            }
        },
        .cancel_picker => unreachable,
    }
}

const Picker = struct { window: win.HWND, filename: win.HWND };

fn waitForPicker(pid: u32) !Picker {
    const started = win.GetTickCount64();
    var owned_dialog: win.HWND = null;
    while (win.GetTickCount64() - started < common.step_timeout_ms) {
        var previous: win.HWND = null;
        while (win.FindWindowExW(null, previous, windows.wide("#32770"), null)) |dialog| {
            previous = dialog;
            if (ui.windowPid(dialog) != pid or win.IsWindowVisible(dialog) == 0 or win.GetDlgItem(dialog, win.IDOK) == null)
                continue;
            owned_dialog = dialog;
            if (findFileEntry(dialog, 0)) |entry| return .{ .window = dialog, .filename = entry };
        }
        std.Thread.sleep(20 * std.time.ns_per_ms);
    }
    if (owned_dialog != null and ui.windowPid(owned_dialog) == pid) _ = win.PostMessageW(owned_dialog, win.WM_CLOSE, 0, 0);
    return error.ProductFilePickerNotFound;
}

fn findFileEntry(parent: win.HWND, depth: usize) ?win.HWND {
    if (depth >= 8) return null;
    var previous: win.HWND = null;
    while (win.FindWindowExW(parent, previous, null, null)) |child| {
        previous = child;
        if (win.IsWindowVisible(child) == 0) continue;
        // The shell's Explorer view uses a native Edit with ID 1001. The
        // breadcrumb toolbar can have the same ID, so require the Edit class.
        const id = win.GetDlgCtrlID(child);
        if (id == 1001 and isEdit(child)) return child;
        // Older OPENFILENAME templates use edt1 or the cmb13 container.
        if (id == 0x480 or id == 0x47c) {
            if (isEdit(child)) return child;
            if (firstEdit(child, 0)) |entry| return entry;
        }
        if (findFileEntry(child, depth + 1)) |entry| return entry;
    }
    return null;
}

fn firstEdit(parent: win.HWND, depth: usize) ?win.HWND {
    if (depth >= 5) return null;
    var previous: win.HWND = null;
    while (win.FindWindowExW(parent, previous, null, null)) |child| {
        previous = child;
        if (win.IsWindowVisible(child) == 0) continue;
        if (isEdit(child)) return child;
        if (firstEdit(child, depth + 1)) |edit| return edit;
    }
    return null;
}

fn isEdit(window: win.HWND) bool {
    var class: [16]u16 = undefined;
    const length = win.GetClassNameW(window, &class, class.len);
    return length > 0 and std.mem.eql(u16, class[0..@intCast(length)], windows.wide("Edit"));
}

const keyStroke = ui.keyboardInput;

fn pickerFilenamePoint(edit: win.HWND) ?win.POINT {
    var rect: win.RECT = undefined;
    if (win.IsWindowVisible(edit) == 0 or win.GetWindowRect(edit, &rect) == 0 or
        rect.right <= rect.left or rect.bottom <= rect.top) return null;
    const point: win.POINT = .{
        .x = @divTrunc(rect.left + rect.right, 2),
        .y = @divTrunc(rect.top + rect.bottom, 2),
    };
    return if (win.WindowFromPhysicalPoint(point) == edit) point else null;
}

pub fn nextWideChunkEnd(wide: []const u16, pos: usize, max_units: usize) usize {
    var end = @min(pos + max_units, wide.len);
    if (end > pos + 1 and end < wide.len and std.unicode.utf16IsHighSurrogate(wide[end - 1])) {
        end -= 1;
    }
    return end;
}

// Explorer can display a WM_SETTEXT value without using it as the selected filename.
fn typePickerFilename(scratch: std.mem.Allocator, picker: Picker, path: []const u8, pid: u32) !void {
    const previous_dpi = win.SetThreadDpiAwarenessContext(win.GetWindowDpiAwarenessContext(picker.window)) orelse
        return error.CannotMatchProductDpiCoordinates;
    defer _ = win.SetThreadDpiAwarenessContext(previous_dpi);
    const edit = picker.filename;
    if (ui.windowPid(picker.window) != pid or ui.windowPid(edit) != pid or
        win.GetAncestor(edit, win.GA_ROOT) != picker.window)
        return error.ForeignProductProcess;
    // Explorer initializes the Common File Dialog asynchronously (especially on first launch in Windows Sandbox).
    const fg_deadline = win.GetTickCount64() + 4000;
    while (true) {
        if (ui.windowPid(picker.window) != pid) return error.ForeignProductProcess;
        if (win.IsWindowEnabled(picker.window) != 0) {
            if (ui.activateOwnedWindow(picker.window, pid, 500)) |_| {
                break;
            } else |failure| switch (failure) {
                error.WindowNotReady, error.WindowNotForeground => {},
                else => return failure,
            }
        }
        if (win.GetTickCount64() >= fg_deadline) return error.FilePickerNotForeground;
        win.Sleep(40);
    }
    // The dialog can be foreground before Explorer finishes laying out the edit.
    const placement_deadline = win.GetTickCount64() + common.step_timeout_ms;
    const point: win.POINT = while (true) {
        if (win.GetForegroundWindow() != picker.window) return error.FilePickerNotForeground;
        if (ui.windowPid(edit) != pid or win.GetAncestor(edit, win.GA_ROOT) != picker.window)
            return error.ForeignProductProcess;
        if (pickerFilenamePoint(edit)) |ready| break ready;
        if (win.GetTickCount64() >= placement_deadline) return error.FilePickerEditNotVisible;
        win.Sleep(20);
    };
    if (win.GetAsyncKeyState(win.VK_LBUTTON) < 0 or win.SetPhysicalCursorPos(point.x, point.y) == 0)
        return error.FilePickerCursorUnavailable;
    if (win.GetForegroundWindow() != picker.window) return error.FilePickerNotForeground;
    if (win.WindowFromPhysicalPoint(point) != edit) return error.FilePickerEditNotVisible;
    var mouse = [2]win.INPUT{
        ui.mouseInput(win.MOUSEEVENTF_LEFTDOWN),
        ui.mouseInput(win.MOUSEEVENTF_LEFTUP),
    };
    const clicked = win.SendInput(mouse.len, &mouse, @sizeOf(win.INPUT));
    if (clicked == 1) _ = win.SendInput(1, &mouse[1], @sizeOf(win.INPUT));
    if (clicked != mouse.len) return error.FilePickerEditNotFocused;
    var info = std.mem.zeroes(win.GUITHREADINFO);
    info.cbSize = @sizeOf(win.GUITHREADINFO);
    const thread = win.GetWindowThreadProcessId(picker.window, null);
    const deadline = win.GetTickCount64() + 2000;
    while (win.GetTickCount64() < deadline) {
        if (win.GetGUIThreadInfo(thread, &info) != 0 and info.hwndFocus == edit) break;
        win.Sleep(15);
    }
    if (info.hwndFocus != edit or win.GetForegroundWindow() != picker.window) return error.FilePickerEditNotFocused;

    const wide = try std.unicode.utf8ToUtf16LeAlloc(scratch, path);
    const select_all = [4]win.INPUT{
        keyStroke(win.VK_CONTROL, 0, 0),
        keyStroke('A', 0, 0),
        keyStroke('A', 0, win.KEYEVENTF_KEYUP),
        keyStroke(win.VK_CONTROL, 0, win.KEYEVENTF_KEYUP),
    };
    var select_buf = select_all;
    const sel_sent = win.SendInput(select_buf.len, &select_buf, @sizeOf(win.INPUT));
    if (sel_sent != select_buf.len) {
        if (sel_sent == 2) {
            _ = win.SendInput(2, select_buf[2..4].ptr, @sizeOf(win.INPUT));
        } else if (sel_sent == 1 or sel_sent == 3) {
            _ = win.SendInput(1, select_buf[3..4].ptr, @sizeOf(win.INPUT));
        }
        return error.FilePickerKeyDelivery;
    }
    // Deliver Unicode keystrokes in <=32-event (16-unit) chunks without splitting UTF-16 surrogate pairs.
    const chunk_units: usize = 16;
    var chunk_buf: [chunk_units * 2]win.INPUT = undefined;
    var pos: usize = 0;
    while (pos < wide.len) {
        const end = nextWideChunkEnd(wide, pos, chunk_units);
        const slice = wide[pos..end];
        for (slice, 0..) |unit, i| {
            chunk_buf[i * 2] = keyStroke(0, unit, win.KEYEVENTF_UNICODE);
            chunk_buf[i * 2 + 1] = keyStroke(0, unit, win.KEYEVENTF_UNICODE | win.KEYEVENTF_KEYUP);
        }
        const count: win.UINT = @intCast(slice.len * 2);
        if (win.SendInput(count, &chunk_buf, @sizeOf(win.INPUT)) != count) return error.FilePickerKeyDelivery;
        pos = end;
        if (pos < wide.len) win.Sleep(5);
    }
    const until = win.GetTickCount64() + 3000;
    while (win.GetTickCount64() < until) {
        if (win.GetForegroundWindow() != picker.window) return error.FilePickerNotForeground;
        if (try ui.message(edit, win.WM_GETTEXTLENGTH, 0, 0) == @as(win.LRESULT, @intCast(wide.len))) {
            var poll = std.heap.ArenaAllocator.init(common.allocator);
            defer poll.deinit();
            const current = ui.readText(poll.allocator(), edit) catch |err| switch (err) {
                error.DanglingSurrogateHalf, error.ExpectedSecondSurrogateHalf, error.UnexpectedSecondSurrogateHalf => {
                    win.Sleep(15);
                    continue;
                },
                else => return err,
            };
            if (std.mem.eql(u8, current, path)) return;
        }
        win.Sleep(15);
    }
    return error.FilenameFieldDidNotRetainPath;
}

fn acceptError(scratch: std.mem.Allocator, pid: u32, expected: []const u8) !void {
    const dialog = try ui.waitWindow(windows.wide("#32770"), windows.wide("操作に失敗しました"), pid);
    errdefer _ = win.PostMessageW(dialog, win.WM_CLOSE, 0, 0);
    if (!common.includes(try common.modalText(scratch, dialog), expected)) return error.UnexpectedTransferError;
    try common.closeOk(dialog, pid);
}

pub fn expectPreserved(scratch: std.mem.Allocator, installed: std.fs.Dir, data_dir: std.fs.Dir, existing_backups: []const []const u8, digest: files.Digest, search: win.HWND, scope: win.HWND) !void {
    try common.expectDigest(installed, common.db_path, digest);
    if (onlyBackup(scratch, data_dir, existing_backups)) |_| return error.RejectedTransferCreatedBackup else |failure| {
        if (failure != error.MissingAutomaticBackup) return failure;
    }
    if (!std.mem.eql(u8, try ui.readText(scratch, search), common.search_marker) or
        (try ui.message(scope, win.CB_GETCURSEL, 0, 0)) != 1)
        return error.RejectedTransferChangedVisibleValues;
}

fn isBackup(name: []const u8) bool {
    return std.mem.startsWith(u8, name, common.backup_prefix) and std.mem.endsWith(u8, name, ".json");
}

pub fn onlyBackup(scratch: std.mem.Allocator, dir: std.fs.Dir, existing_backups: []const []const u8) ![]const u8 {
    var it = dir.iterate();
    var found: ?[]const u8 = null;
    entries: while (try it.next()) |entry| {
        if (entry.kind != .file or !isBackup(entry.name)) continue;
        for (existing_backups) |name| {
            if (std.mem.eql(u8, entry.name, name)) continue :entries;
        }
        if (found != null) return error.MultipleAutomaticBackups;
        found = try scratch.dupe(u8, entry.name);
    }
    return found orelse error.MissingAutomaticBackup;
}

pub fn assertJsonEnvelope(scratch: std.mem.Allocator, root: std.fs.Dir, path: []const u8, saved_text: []const u8) !void {
    const bytes = try root.readFileAlloc(scratch, path, 4 * 1024 * 1024);
    const schema = try std.json.parseFromSliceLeaky(struct {
        format: []const u8,
        version: u8,
        sharedItems: []struct { text: []const u8 },
    }, scratch, bytes, .{ .ignore_unknown_fields = true });
    if (!std.mem.eql(u8, schema.format, "ChatPalette") or schema.version != 2 or schema.sharedItems.len != 2 or
        !std.mem.eql(u8, schema.sharedItems[0].text, common.baseline().shared_items[0].text) or
        !std.mem.eql(u8, schema.sharedItems[1].text, saved_text)) return error.ExportedJsonIncompatible;
}
