//! Shared product UI driver, shortcut dialog helpers, and directory snapshot
//! utilities used across standalone integration tests.
const std = @import("std");
const ui_contract = @import("ui_contract");
const windows = @import("desktop_win");
const storage = @import("storage");
const win = windows.api;
const support = @import("tool_support");
const files = support.files;
const process = support.process;

const allocator = windows.heap;
const app_timeout_ms = 90000;
pub const step_timeout_ms = 8000;
pub const wait_ms: u32 = step_timeout_ms;
pub const shortcut_title = ui_contract.wide("ショートカットを管理");
pub const shortcut_key_status_id = ui_contract.key_status_id;
pub const ShortcutKeys = [storage.action_count][]const u8;

pub const ProductMenu = enum(u16) {
    shortcuts = ui_contract.menu_keys,
    import_data = ui_contract.menu_import,
    export_data = ui_contract.menu_export,
};

pub const TestFolder = struct {
    dir: std.fs.Dir,
    path: []const u8,
    exe: []const u8,
    db: []const u8,

    pub fn create(scratch: std.mem.Allocator, parent: std.fs.Dir, parent_path: []const u8, name: []const u8) !TestFolder {
        const absolute = try std.fs.path.join(scratch, &.{ parent_path, name });
        const exe = try std.fs.path.join(scratch, &.{ absolute, support.manifest.app_name });
        const db = try std.fs.path.join(scratch, &.{ absolute, "data/settings.db" });
        return .{ .dir = try files.createSubdir(parent, name), .path = absolute, .exe = exe, .db = db };
    }
};

pub const AppTrial = struct {
    child: process.ManagedChild,
    output: std.fs.Dir,
    timer: std.time.Timer,
    closed: bool = false,

    pub fn start(exe: []const u8, cwd: []const u8, output: std.fs.Dir) !AppTrial {
        const canonical = try std.fs.cwd().realpathAlloc(allocator, exe);
        defer allocator.free(canonical);
        const timer = try std.time.Timer.start();
        const child = try process.ManagedChild.start(allocator, &.{ canonical, "--quiet" }, cwd, .{ .output = output });
        return .{ .child = child, .output = output, .timer = timer };
    }

    pub fn abort(self: *AppTrial) void {
        if (self.closed) return;
        self.child.finishJob() catch {};
    }

    pub fn finish(self: *AppTrial) !process.Result {
        if (self.closed) return error.DesktopNotLaunched;
        defer {
            self.child.close();
            self.closed = true;
        }
        const timed_out = wait: {
            std.os.windows.WaitForSingleObject(self.child.handle, app_timeout_ms) catch |err| {
                if (err == error.WaitTimeOut) break :wait true;
                self.child.finishJob() catch {};
                return err;
            };
            break :wait false;
        };
        var exit_code: u32 = 124;
        if (!timed_out and std.os.windows.kernel32.GetExitCodeProcess(self.child.handle, &exit_code) == 0) {
            self.child.finishJob() catch {};
            return error.CouldNotReadTestExitCode;
        }
        try self.child.finishJob();
        const stderr_file = try self.output.openFile("stderr.txt", .{});
        defer stderr_file.close();
        return .{
            .exit_code = exit_code,
            .timed_out = timed_out,
            .stderr_bytes = try stderr_file.getEndPos(),
            .elapsed_ms = self.timer.read() / std.time.ns_per_ms,
        };
    }
};

pub const OwnedProduct = struct {
    host: win.HWND,
    pid: u32,
    handle: win.HANDLE,

    pub fn wait(scratch: std.mem.Allocator, installation_path: []const u8, exe: []const u8) !OwnedProduct {
        const host = try waitWindow(ui_contract.instance_class, try hostTitle(scratch, installation_path), null);
        const pid = windowPid(host);
        if (pid == 0) return error.HostPidMissing;
        const handle = win.OpenProcess(win.PROCESS_QUERY_LIMITED_INFORMATION | win.SYNCHRONIZE | win.PROCESS_TERMINATE, 0, pid) orelse return error.CannotVerifyProductProcess;
        errdefer _ = win.CloseHandle(handle);
        if (!std.ascii.eqlIgnoreCase(exe, try processImage(scratch, handle))) return error.ForeignProductProcess;
        const app: OwnedProduct = .{ .host = host, .pid = pid, .handle = handle };
        try app.checkWindow(host);
        return app;
    }

    pub fn checkWindow(self: OwnedProduct, window: win.HWND) !void {
        if (windowPid(window) != self.pid or win.WaitForSingleObject(self.handle, 0) != win.WAIT_TIMEOUT)
            return error.ForeignProductProcess;
    }

    pub fn requestClose(self: OwnedProduct) !void {
        try self.checkWindow(self.host);
        if (win.PostMessageW(self.host, win.WM_CLOSE, 0, 0) == 0) return error.HostQuitFailed;
    }

    pub fn quit(self: OwnedProduct) !void {
        try self.requestClose();
        if (win.WaitForSingleObject(self.handle, step_timeout_ms) != win.WAIT_OBJECT_0) return error.ProductDidNotQuit;
    }

    pub fn abort(self: OwnedProduct) void {
        self.requestClose() catch {};
        if (win.WaitForSingleObject(self.handle, 1500) != win.WAIT_OBJECT_0) {
            _ = win.TerminateProcess(self.handle, 125);
            _ = win.WaitForSingleObject(self.handle, 3000);
        }
    }
};

pub fn keyboardInput(code: u16, scan: u16, flags: win.DWORD) win.INPUT {
    var event = std.mem.zeroes(win.INPUT);
    event.type = win.INPUT_KEYBOARD;
    event.u.ki.wVk = code;
    event.u.ki.wScan = scan;
    event.u.ki.dwFlags = flags;
    return event;
}

pub fn mouseInput(flags: win.DWORD) win.INPUT {
    var event = std.mem.zeroes(win.INPUT);
    event.type = win.INPUT_MOUSE;
    event.u.mi.dwFlags = flags;
    return event;
}

extern "user32" fn AttachThreadInput(idAttach: win.DWORD, idAttachTo: win.DWORD, fAttach: win.BOOL) callconv(.winapi) win.BOOL;

pub fn activateOwnedWindow(window: win.HWND, pid: u32, timeout_ms: u64) !void {
    if (window == null or pid == 0 or windowPid(window) != pid) return error.ForeignProductProcess;
    if (win.IsWindowVisible(window) == 0) return error.WindowNotReady;
    if (win.GetForegroundWindow() == window) return;
    _ = win.SetForegroundWindow(window);
    if (win.GetForegroundWindow() == window) return;

    {
        var pending: win.MSG = undefined;
        _ = win.PeekMessageW(&pending, null, 0, 0, win.PM_NOREMOVE);
        const caller = win.GetCurrentThreadId();
        const foreground = win.GetWindowThreadProcessId(win.GetForegroundWindow(), null);
        const attached = foreground != 0 and foreground != caller and AttachThreadInput(caller, foreground, 1) != 0;
        defer if (attached) {
            _ = AttachThreadInput(caller, foreground, 0);
        };
        if (windowPid(window) != pid) return error.ForeignProductProcess;
        _ = win.BringWindowToTop(window);
        _ = win.SetForegroundWindow(window);
    }
    if (timeout_ms == 0) {
        if (win.GetForegroundWindow() != window) return error.WindowNotForeground;
        return;
    }
    const started = win.GetTickCount64();
    while (win.GetForegroundWindow() != window) {
        if (windowPid(window) != pid) return error.ForeignProductProcess;
        if (win.GetTickCount64() - started >= timeout_ms) return error.WindowNotForeground;
        std.Thread.sleep(10 * std.time.ns_per_ms);
    }
}

pub fn selectManagementScope(manager: win.HWND, index: usize) !void {
    const scope_id = @intFromEnum(ui_contract.ManagementId.scope);
    const scope = try control(manager, scope_id);
    if (try message(scope, win.CB_SETCURSEL, index, 0) != @as(win.LRESULT, @intCast(index)))
        return error.CannotSelectExpectedScope;
    _ = try message(manager, win.WM_COMMAND, @as(win.WPARAM, scope_id) | (@as(win.WPARAM, win.CBN_SELCHANGE) << 16), @bitCast(windows.number(scope)));
}

pub fn openManagementEditor(app: OwnedProduct, manager: win.HWND, expected_count: ?usize, add: bool) !win.HWND {
    const ManagementId = ui_contract.ManagementId;
    if (!add) {
        const list = try control(manager, @intFromEnum(ManagementId.list));
        if (expected_count) |count| {
            if (try message(list, windows.LVM_GETITEMCOUNT, 0, 0) != @as(win.LRESULT, @intCast(count)))
                return error.SavedItemCountMismatch;
        }
        _ = try message(list, win.WM_KEYDOWN, win.VK_HOME, 0);
        _ = try message(list, win.WM_KEYUP, win.VK_HOME, 0);
        if (try message(list, windows.LVM_GETNEXTITEM, std.math.maxInt(win.WPARAM), windows.LVNI_SELECTED) != 0)
            return error.CannotSelectSavedItem;
    }
    try click(manager, @intFromEnum(if (add) ManagementId.add else ManagementId.edit));
    return waitWindow(ui_contract.management_editor_class, null, app.pid);
}

pub fn saveManagementItem(app: OwnedProduct, editor: win.HWND, name: []const u8, body: []const u8) !void {
    const ManagementId = ui_contract.ManagementId;
    try setText(try control(editor, @intFromEnum(ManagementId.name)), name);
    try setText(try control(editor, @intFromEnum(ManagementId.body)), body);
    try click(editor, win.IDOK);
    try waitClosed(editor, app.pid);
}

pub fn addManagementProfile(app: OwnedProduct, manager: win.HWND, name: []const u8) !void {
    const ManagementId = ui_contract.ManagementId;
    try click(manager, @intFromEnum(ManagementId.add_profile));
    const profile = try waitWindow(ui_contract.management_editor_class, null, app.pid);
    try setText(try control(profile, @intFromEnum(ManagementId.name)), name);
    try click(profile, win.IDOK);
    try waitClosed(profile, app.pid);
}

pub fn waitUntilEnabled(window: win.HWND, pid: u32) bool {
    const started = win.GetTickCount64();
    while (windowPid(window) == pid and win.GetTickCount64() - started < 800) {
        if (win.IsWindowEnabled(window) != 0) return true;
        std.Thread.sleep(20 * std.time.ns_per_ms);
    }
    return false;
}

pub fn postDialogCommand(dialog: win.HWND, pid: u32, id: u16) !void {
    if (windowPid(dialog) != pid) return error.ForeignProductProcess;
    const button = try control(dialog, id);
    // A dirty draft opens a nested modal loop, so send the button command asynchronously.
    if (win.PostMessageW(dialog, win.WM_COMMAND, id, @bitCast(windows.number(button))) == 0)
        return error.CannotPostProductDialogCommand;
}

pub fn postMenuCommand(host: win.HWND, pid: u32, command: ProductMenu) !void {
    if (pid == 0 or windowPid(host) != pid) return error.ForeignProductProcess;
    // The popup menu normally submits the same WM_COMMAND to the host, with
    // the command ID in LOWORD(wParam) and both HIWORD(wParam) and lParam zero.
    if (win.PostMessageW(host, win.WM_COMMAND, @intFromEnum(command), 0) == 0)
        return error.CannotPostProductMenuCommand;
}

pub fn synchronizeHost(host: win.HWND, pid: u32) !void {
    if (pid == 0 or windowPid(host) != pid) return error.ForeignProductProcess;
    _ = try message(host, win.WM_NULL, 0, 0);
}

pub fn clickDialog(dialog: win.HWND, id: c_int) !void {
    const button = try control(dialog, id);
    if (win.PostMessageW(button, win.BM_CLICK, 0, 0) == 0) return error.CannotClickProductDialog;
}

pub fn openShortcutEditor(app: OwnedProduct, parent: win.HWND) !win.HWND {
    try app.checkWindow(parent);
    if (win.IsWindowEnabled(parent) == 0 or win.IsWindowVisible(parent) == 0) return error.ShortcutEditorParentNotReady;
    try postMenuCommand(app.host, app.pid, .shortcuts);
    const editor = try waitWindow(ui_contract.shortcut_dialog_class, shortcut_title, app.pid);
    errdefer cleanupShortcutEditor(app, editor);
    try expectShortcutEditorActive(app, parent, editor);
    return editor;
}

pub fn expectShortcutEditorActive(app: OwnedProduct, parent: win.HWND, editor: win.HWND) !void {
    try app.checkWindow(editor);
    if (win.GetWindow(editor, win.GW_OWNER) != parent or win.IsWindowVisible(editor) == 0 or win.IsWindowEnabled(parent) != 0)
        return error.ShortcutEditorLostParentModality;
    if (!waitUntilEnabled(editor, app.pid)) return error.ShortcutEditorStillDisabled;
}

pub fn expectShortcutEditorClosed(app: OwnedProduct, parent: win.HWND, editor: win.HWND) !void {
    try waitClosed(editor, app.pid);
    try synchronizeHost(app.host, app.pid);
    if (!waitUntilEnabled(parent, app.pid)) return error.ShortcutEditorDidNotReleaseParent;
}

pub fn cleanupShortcutEditor(app: OwnedProduct, editor: win.HWND) void {
    app.checkWindow(editor) catch return;
    const started = win.GetTickCount64();
    var posted_cancel = false;
    while (win.GetTickCount64() - started < 1200 and windowPid(editor) == app.pid and win.IsWindowVisible(editor) != 0) {
        var previous: win.HWND = null;
        var owned_prompt: win.HWND = null;
        while (win.FindWindowExW(null, previous, windows.wide("#32770"), null)) |prompt| {
            previous = prompt;
            if (windowPid(prompt) != app.pid or win.GetWindow(prompt, win.GW_OWNER) != editor or win.IsWindowVisible(prompt) == 0) continue;
            owned_prompt = prompt;
            break;
        }
        if (owned_prompt) |prompt| {
            if (win.GetDlgItem(prompt, win.IDYES) != null) {
                clickDialog(prompt, win.IDYES) catch {};
            } else {
                _ = win.PostMessageW(prompt, win.WM_CLOSE, 0, 0);
            }
        } else if (!posted_cancel) {
            postDialogCommand(editor, app.pid, win.IDCANCEL) catch return;
            posted_cancel = true;
        }
        std.Thread.sleep(30 * std.time.ns_per_ms);
    }
}

pub fn shortcutField(editor: win.HWND, action: storage.Action) !win.HWND {
    const index: c_int = @intFromEnum(action);
    return control(editor, ui_contract.shortcut_edit_base_id + index);
}

pub fn shortcutStateField(editor: win.HWND, action: storage.Action) !win.HWND {
    const index: c_int = @intFromEnum(action);
    return control(editor, ui_contract.shortcut_state_base_id + index);
}

pub fn expectShortcutFields(scratch: std.mem.Allocator, editor: win.HWND, keys: ShortcutKeys) !void {
    for (std.enums.values(storage.Action), keys) |action, key| {
        const field = try shortcutField(editor, action);
        if (key.len == 0) {
            if (try message(field, win.WM_GETTEXTLENGTH, 0, 0) != 0) return error.ShortcutFieldNotEmpty;
        } else if (!std.mem.eql(u8, try readText(scratch, field), key)) {
            return error.ShortcutFieldMismatch;
        }
    }
}

pub fn waitShortcutStatus(editor: win.HWND, id: c_int, expected: []const u8) !void {
    const status = try control(editor, id);
    const start = win.GetTickCount64();
    while (win.GetTickCount64() - start < step_timeout_ms) {
        if (try message(status, win.WM_GETTEXTLENGTH, 0, 0) > 0) {
            var poll = std.heap.ArenaAllocator.init(allocator);
            defer poll.deinit();
            if (std.mem.indexOf(u8, try readText(poll.allocator(), status), expected) != null) return;
        }
        std.Thread.sleep(20 * std.time.ns_per_ms);
    }
    return error.UnexpectedShortcutStatus;
}

pub fn processImage(scratch: std.mem.Allocator, handle: win.HANDLE) ![]const u8 {
    const raw = handle orelse return error.ProductImagePathUnavailable;
    const image = files.queryProcessImageW(allocator, @ptrCast(raw)) catch return error.ProductImagePathUnavailable;
    defer allocator.free(image);
    return std.fs.cwd().realpathAlloc(scratch, try std.unicode.utf16LeToUtf8Alloc(scratch, image));
}

pub fn hostTitle(scratch: std.mem.Allocator, directory: []const u8) ![:0]u16 {
    const lower = try std.ascii.allocLowerString(scratch, directory);
    const title = try std.fmt.allocPrint(scratch, "ChatPalette.{s}", .{files.hex(files.digest(lower))});
    return std.unicode.utf8ToUtf16LeAllocZ(scratch, title);
}

pub fn management(host: win.HWND, pid: u32) !win.HWND {
    if (windowPid(host) != pid) return error.ProductWindowOwnerChanged;
    _ = try message(host, ui_contract.wm_palette_manage, 0, 0);
    return waitWindow(ui_contract.management_class, null, pid);
}

pub fn windowPid(window: win.HWND) u32 {
    var pid: win.DWORD = 0;
    _ = win.GetWindowThreadProcessId(window, &pid);
    return pid;
}

pub fn waitWindow(class: [:0]const u16, name: ?[:0]const u16, pid: ?u32) !win.HWND {
    const started = win.GetTickCount64();
    const hidden_host = std.mem.eql(u16, class, ui_contract.instance_class);
    while (win.GetTickCount64() - started < wait_ms) {
        var previous: win.HWND = null;
        while (win.FindWindowExW(null, previous, class, if (name) |text| text.ptr else null)) |window| {
            if ((pid == null or windowPid(window) == pid.?) and (hidden_host or win.IsWindowVisible(window) != 0)) return window;
            previous = window;
        }
        std.Thread.sleep(20 * std.time.ns_per_ms);
    }
    return error.ProductWindowNotFound;
}

pub fn waitClosed(window: win.HWND, pid: u32) !void {
    const started = win.GetTickCount64();
    while (win.GetTickCount64() - started < wait_ms) {
        if (windowPid(window) != pid or win.IsWindowVisible(window) == 0) return;
        std.Thread.sleep(20 * std.time.ns_per_ms);
    }
    return error.ProductDialogDidNotClose;
}

pub fn control(parent: win.HWND, id: c_int) !win.HWND {
    const window = win.GetDlgItem(parent, id) orelse return error.ProductControlNotFound;
    if (windowPid(window) != windowPid(parent)) return error.ForeignProductControl;
    return window;
}

pub fn click(parent: win.HWND, id: u16) !void {
    const window = try control(parent, id);
    _ = try message(parent, win.WM_COMMAND, id, @bitCast(windows.number(window)));
}

pub fn setText(window: win.HWND, value: []const u8) !void {
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(allocator, value);
    defer allocator.free(wide);
    if ((try message(window, win.WM_SETTEXT, 0, @bitCast(@intFromPtr(wide.ptr)))) == 0) return error.ProductEditRejectedText;
}

pub fn readText(scratch: std.mem.Allocator, edit: win.HWND) ![]const u8 {
    const length = try message(edit, win.WM_GETTEXTLENGTH, 0, 0);
    if (length <= 0 or length > 65536) return error.ProductDiagnosticTextUnavailable;
    const buffer = try scratch.alloc(u16, @as(usize, @intCast(length)) + 1);
    const read = try message(edit, win.WM_GETTEXT, buffer.len, @bitCast(@intFromPtr(buffer.ptr)));
    if (read <= 0 or read > length) return error.ProductDiagnosticTextUnavailable;
    return std.unicode.utf16LeToUtf8Alloc(scratch, buffer[0..@intCast(read)]);
}

pub fn message(window: win.HWND, id: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) !win.LRESULT {
    var result: win.DWORD_PTR = 0;
    if (win.SendMessageTimeoutW(window, id, wparam, lparam, win.SMTO_ABORTIFHUNG | win.SMTO_BLOCK, 3000, &result) == 0)
        return error.ProductUiMessageFailed;
    return @bitCast(result);
}

pub fn readDatabase(path: []const u8) !storage.Snapshot {
    var db = try storage.Store.open(allocator, path);
    defer db.close();
    return db.load(allocator);
}

pub const DirEntry = struct {
    path: []const u8,
    digest: files.Digest,
    size: u64 = 0,
};

pub fn snapshotDirectory(scratch: std.mem.Allocator, origin: std.fs.Dir, copy: ?std.fs.Dir) ![]DirEntry {
    var walk = try origin.walk(scratch);
    defer walk.deinit();
    var entries: std.ArrayList(DirEntry) = .empty;
    while (try walk.next()) |entry| {
        switch (entry.kind) {
            .directory => if (copy) |dest| try dest.makeDir(entry.path),
            .file => {
                const file = try origin.openFile(entry.path, .{});
                defer file.close();
                const dest_file = if (copy) |dest| try dest.createFile(entry.path, .{ .truncate = true }) else null;
                defer if (dest_file) |out| out.close();
                var state = std.crypto.hash.sha2.Sha256.init(.{});
                var buffer: [16 * 1024]u8 = undefined;
                var total_size: u64 = 0;
                while (true) {
                    const n = try file.read(&buffer);
                    if (n == 0) break;
                    const chunk = buffer[0..n];
                    state.update(chunk);
                    if (dest_file) |out| try out.writeAll(chunk);
                    total_size += n;
                }
                if (dest_file) |out| try out.sync();
                try entries.append(scratch, .{
                    .path = try scratch.dupe(u8, entry.path),
                    .digest = state.finalResult(),
                    .size = total_size,
                });
            },
            else => return error.UnexpectedBackupEntry,
        }
    }
    std.mem.sort(DirEntry, entries.items, {}, struct {
        fn less(_: void, first: DirEntry, second: DirEntry) bool {
            return std.mem.lessThan(u8, first.path, second.path);
        }
    }.less);
    return entries.items;
}

pub fn equalSnapshots(first: []const DirEntry, second: []const DirEntry) bool {
    if (first.len != second.len) return false;
    for (first, second) |a, b|
        if (!std.mem.eql(u8, a.path, b.path) or a.size != b.size or !std.mem.eql(u8, &a.digest, &b.digest)) return false;
    return true;
}
