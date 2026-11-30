const std = @import("std");
const files = @import("tool_support").files;
const process = @import("tool_support").process;
const reports = @import("tool_support").reports;
const ui_contract = @import("ui_contract");
const windows = @import("desktop_win");
const win = windows.api;
const kernel = std.os.windows;
const harness = @import("harness.zig");

const allocator = windows.heap;
const deadline_ms = 15000;
const db_path = "data/settings.db";
const executable = @import("tool_support").manifest.app_name;
const host_class = ui_contract.instance_class;
const palette_class = ui_contract.palette_class;
const invalid_arguments = "起動引数が不正です";

const Trial = reports.StartupTrial;

const Report = struct {
    arena: std.heap.ArenaAllocator = std.heap.ArenaAllocator.init(allocator),
    failure: ?[]const u8 = null,
    exe: ?files.HexDigest = null,
    a_before: ?files.HexDigest = null,
    a_after: ?files.HexDigest = null,
    b_before: ?files.HexDigest = null,
    b_after: ?files.HexDigest = null,
    invalid_db_before: ?files.HexDigest = null,
    invalid_db_after: ?files.HexDigest = null,
    invalid_arguments_leave_no_data: bool = false,
    worker_leaves_no_data: bool = false,
    same_folder_recalled_existing_palette: bool = false,
    rejected_launches_preserved_resident: bool = false,
    alternate_folder_startup_after_exit: bool = false,
    explicit_restart_replaced_resident: bool = false,
    concurrent_launch_kept_one_resident: bool = false,
    trials: [reports.startup_trials.len]Trial = undefined,
    trial_count: usize = 0,
};

fn hexSlice(digest: *const ?files.HexDigest) ?[]const u8 {
    return if (digest.*) |*value| value[0..] else null;
}

pub fn main() !void {
    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);
    if (args.len != 3) {
        std.debug.print("chatpalette-startup-test <ChatPalette.exe> <新規結果フォルダー>\n", .{});
        std.process.exit(2);
    }
    const cwd = std.fs.cwd();
    const input = try cwd.realpathAlloc(allocator, args[1]);
    defer allocator.free(input);
    if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(input), ".exe")) return error.ExpectedExecutable;
    try cwd.makeDir(args[2]);
    const output = try cwd.realpathAlloc(allocator, args[2]);
    defer allocator.free(output);
    var dir = try cwd.openDir(output, .{});
    defer dir.close();

    var report: Report = .{};
    defer report.arena.deinit();
    verify(input, output, dir, &report) catch |failure| {
        report.failure = @errorName(failure);
    };
    for (report.trials[0..report.trial_count]) |trial| {
        if (report.failure == null and trial.cleanup_error != null) report.failure = trial.cleanup_error;
    }
    const summary: reports.StartupReport = .{
        .passed = report.failure == null,
        .failure = report.failure,
        .executable_sha256 = hexSlice(&report.exe),
        .database_a_sha256_before = hexSlice(&report.a_before),
        .database_a_sha256_after = hexSlice(&report.a_after),
        .database_b_sha256_before = hexSlice(&report.b_before),
        .database_b_sha256_after = hexSlice(&report.b_after),
        .invalid_database_sha256_before = hexSlice(&report.invalid_db_before),
        .invalid_database_sha256_after = hexSlice(&report.invalid_db_after),
        .invalid_arguments_leave_no_data = report.invalid_arguments_leave_no_data,
        .worker_leaves_no_data = report.worker_leaves_no_data,
        .same_folder_recalled_existing_palette = report.same_folder_recalled_existing_palette,
        .rejected_launches_preserved_resident = report.rejected_launches_preserved_resident,
        .alternate_folder_startup_after_exit = report.alternate_folder_startup_after_exit,
        .explicit_restart_replaced_resident = report.explicit_restart_replaced_resident,
        .concurrent_launch_kept_one_resident = report.concurrent_launch_kept_one_resident,
        .trials = report.trials[0..report.trial_count],
    };
    try process.saveResult(allocator, output, summary);
    if (report.failure) |name| {
        std.debug.print("起動試験に失敗しました。{s}\n", .{name});
        std.process.exit(1);
    }
    try std.fs.File.stdout().writeAll("起動試験に合格しました。\n");
}

fn verify(input: []const u8, output: []const u8, dir: std.fs.Dir, report: *Report) !void {
    const source = try files.SealedFile.open(allocator, input);
    defer {
        source.close();
        allocator.free(source.path);
    }
    report.exe = files.hex(source.digest);
    var a = try Folder.init(dir, output, "a", source);
    defer a.deinit();
    var b = try Folder.init(dir, output, "b", source);
    defer b.deinit();
    try dir.makeDir("logs");
    var logs = try dir.openDir("logs", .{});
    defer logs.close();

    try finite(logs, report, a, "01-invalid-arguments", &.{ "--quiet", "--smoke" }, 1, invalid_arguments);
    try expectMissing(a.dir, "data");
    report.invalid_arguments_leave_no_data = true;

    try workerMode(logs, report, a);
    try expectMissing(a.dir, "data");
    report.worker_leaves_no_data = true;

    try finite(logs, report, a, "03-smoke-a", &.{"--smoke"}, 0, "");
    try finite(logs, report, b, "04-smoke-b", &.{"--smoke"}, 0, "");
    report.a_before = try a.databaseDigest();
    report.b_before = try b.databaseDigest();

    var quiet_a = try Child.init(logs, report, a, "05-quiet-a", &.{"--quiet"});
    defer quiet_a.deinit();
    const a_host = try quiet_a.waitHost(a);
    try finite(logs, report, a, "06-duplicate-quiet", &.{"--quiet"}, 0, "");
    if (findWindowForPid(palette_class, null, quiet_a.managed.pid)) |palette| {
        if (win.IsWindowVisible(palette) != 0) return error.QuietPaletteWasShown;
    }

    try finite(logs, report, a, "07-recall-palette", &.{}, 0, "");
    try waitVisiblePalette(quiet_a.managed.pid);
    if (try quiet_a.ownedHost(a) != a_host) return error.ResidentHostChanged;
    report.same_folder_recalled_existing_palette = true;

    try finite(logs, report, b, "08-other-quiet-rejected", &.{"--quiet"}, 1, "OtherInstanceAlreadyRunning");
    try rejectVisibleLaunch(logs, report, b);
    try finite(logs, report, a, "10-busy-smoke", &.{"--smoke"}, 1, "InstanceAlreadyRunning");
    try finite(logs, report, b, "11-other-smoke-rejected", &.{"--smoke"}, 1, "OtherInstanceAlreadyRunning");
    try finite(logs, report, a, "12-check-rejection", &.{"--check"}, 1, invalid_arguments);
    if (try quiet_a.ownedHost(a) != a_host or b.host() != null) return error.ResidentHostChanged;
    report.rejected_launches_preserved_resident = true;

    try verifyRestart(&quiet_a, a, a_host);
    report.explicit_restart_replaced_resident = true;

    var quiet_b = try Child.init(logs, report, b, "13-quiet-b-after-exit", &.{"--quiet"});
    defer quiet_b.deinit();
    const b_host = try quiet_b.waitHost(b);
    try finite(logs, report, a, "14-other-quiet-reverse", &.{"--quiet"}, 1, "OtherInstanceAlreadyRunning");
    if (try quiet_b.ownedHost(b) != b_host or a.host() != null) return error.ResidentHostChanged;
    report.alternate_folder_startup_after_exit = true;
    if (win.PostMessageW(b_host, win.WM_CLOSE, 0, 0) == 0) return error.CannotCloseQuietHost;
    try quiet_b.expectExit(0, "");

    report.a_after = try a.databaseDigest();
    report.b_after = try b.databaseDigest();
    if (!std.mem.eql(u8, &report.a_before.?, &report.a_after.?) or
        !std.mem.eql(u8, &report.b_before.?, &report.b_after.?)) return error.ExistingDatabaseChanged;

    try b.dir.rename(db_path, "data/settings.valid.db");
    try files.writeNew(b.dir, db_path, "ChatPalette startup test: intentionally invalid SQLite database\n");
    report.invalid_db_before = files.hex(try files.readDigest(b.dir, db_path));
    try finite(logs, report, b, "15-corrupt-db-smoke", &.{"--smoke"}, 1, "ChatPalette: InvalidDatabase");
    report.invalid_db_after = files.hex(try files.readDigest(b.dir, db_path));
    if (!std.mem.eql(u8, &report.invalid_db_before.?, &report.invalid_db_after.?)) return error.CorruptDatabaseChanged;
    if (!std.mem.eql(u8, &report.b_before.?, &files.hex(try files.readDigest(b.dir, "data/settings.valid.db"))))
        return error.SavedDatabaseChanged;

    try verifyConcurrentLaunch(logs, report, a);
    if (!std.mem.eql(u8, &report.a_after.?, &(try a.databaseDigest()))) return error.ExistingDatabaseChanged;
    report.concurrent_launch_kept_one_resident = true;
}

fn verifyConcurrentLaunch(logs: std.fs.Dir, report: *Report, folder: Folder) !void {
    var first = try Child.init(logs, report, folder, "16-concurrent-quiet-first", &.{"--quiet"});
    defer first.deinit();
    var second = try Child.init(logs, report, folder, "17-concurrent-quiet-second", &.{"--quiet"});
    defer second.deinit();
    while (first.timer.read() < deadline_ms * std.time.ns_per_ms) {
        if (folder.host()) |host| {
            const pid = harness.windowPid(host);
            const owner, const duplicate = if (pid == first.managed.pid) .{ &first, &second } else if (pid == second.managed.pid)
                .{ &second, &first }
            else
                return error.InvalidConcurrentHost;
            try duplicate.expectExit(0, "");
            if (try owner.ownedHost(folder) != host) return error.ResidentHostChanged;
            if (win.PostMessageW(host, win.WM_CLOSE, 0, 0) == 0) return error.CannotCloseQuietHost;
            return owner.expectExit(0, "");
        }
        std.Thread.sleep(20 * std.time.ns_per_ms);
    }
    return error.ConcurrentHostNotFound;
}

fn findWindowForPid(class: [:0]const u16, title: win.LPCWSTR, pid: win.DWORD) win.HWND {
    var after: win.HWND = null;
    while (win.FindWindowExW(null, after, class, title)) |window| {
        if (harness.windowPid(window) == pid) return window;
        after = window;
    }
    return null;
}

fn waitVisiblePalette(pid: win.DWORD) !void {
    var timer = try std.time.Timer.start();
    while (timer.read() < deadline_ms * std.time.ns_per_ms) {
        if (findWindowForPid(palette_class, null, pid)) |palette| {
            if (win.IsWindowVisible(palette) != 0) return;
        }
        std.Thread.sleep(20 * std.time.ns_per_ms);
    }
    return error.PaletteNotRecalled;
}

fn rejectVisibleLaunch(logs: std.fs.Dir, report: *Report, folder: Folder) !void {
    var child = try Child.init(logs, report, folder, "09-other-normal-rejected", &.{});
    defer child.deinit();
    while (child.timer.read() < deadline_ms * std.time.ns_per_ms) {
        if (findWindowForPid(windows.wide("#32770"), windows.wide("ChatPalette"), child.managed.pid)) |dialog| {
            if (win.IsWindowVisible(dialog) != 0) {
                if (win.PostMessageW(dialog, win.WM_CLOSE, 0, 0) == 0) return error.CannotDismissStartupNotice;
                return child.expectExit(1, "OtherInstanceAlreadyRunning");
            }
        }
        std.Thread.sleep(20 * std.time.ns_per_ms);
    }
    return error.StartupNoticeNotFound;
}

fn verifyRestart(child: *Child, folder: Folder, host: win.HWND) !void {
    // The tray's "アプリを再起動" command goes through the real resident window.
    if (win.PostMessageW(host, win.WM_COMMAND, ui_contract.menu_restart, 0) == 0) return error.CannotRequestRestart;
    try child.expectExit(0, "");
    var timer = try std.time.Timer.start();
    while (timer.read() < deadline_ms * std.time.ns_per_ms) {
        if (folder.host()) |replacement| {
            const pid = harness.windowPid(replacement);
            if (pid == 0 or pid == child.managed.pid) return error.InvalidRestartProcess;
            const process_handle = win.OpenProcess(win.PROCESS_QUERY_LIMITED_INFORMATION | win.SYNCHRONIZE, 0, pid) orelse
                return error.CannotOpenRestartedHost;
            defer kernel.CloseHandle(process_handle);
            var belongs: win.BOOL = 0;
            if (win.IsProcessInJob(process_handle, child.managed.job, &belongs) == 0 or belongs == 0) return error.InvalidRestartProcess;
            try waitVisiblePalette(pid);
            if (harness.windowPid(replacement) != pid or win.PostMessageW(replacement, win.WM_CLOSE, 0, 0) == 0)
                return error.CannotCloseRestartedHost;
            try kernel.WaitForSingleObject(process_handle, deadline_ms);
            var code: win.DWORD = 0;
            if (kernel.kernel32.GetExitCodeProcess(process_handle, &code) == 0 or code != 0)
                return error.RestartHostExitFailed;
            return;
        }
        std.Thread.sleep(20 * std.time.ns_per_ms);
    }
    return error.RestartHostNotFound;
}

fn expectMissing(dir: std.fs.Dir, path: []const u8) !void {
    dir.access(path, .{}) catch |failure| {
        if (failure == error.FileNotFound) return;
        return failure;
    };
    return error.UnexpectedStartupData;
}

const Folder = struct {
    dir: std.fs.Dir,
    name: []const u8,
    path: []const u8,
    exe: []const u8,
    title: [:0]u16,

    fn init(dir: std.fs.Dir, output: []const u8, name: []const u8, source: files.SealedFile) !Folder {
        try dir.makeDir(name);
        var isolated = try dir.openDir(name, .{});
        errdefer isolated.close();
        try source.copyVerifiedOr(isolated, executable, error.ExecutableCopyMismatch);
        const path = try std.fs.path.join(allocator, &.{ output, name });
        errdefer allocator.free(path);
        const exe = try std.fs.path.join(allocator, &.{ path, executable });
        errdefer allocator.free(exe);
        var scratch_arena = std.heap.ArenaAllocator.init(allocator);
        defer scratch_arena.deinit();
        const wide_title = try harness.hostTitle(scratch_arena.allocator(), path);
        return .{
            .dir = isolated,
            .name = name,
            .path = path,
            .exe = exe,
            .title = try allocator.dupeZ(u16, wide_title),
        };
    }

    fn deinit(self: *Folder) void {
        self.dir.close();
        allocator.free(self.path);
        allocator.free(self.exe);
        allocator.free(self.title);
    }

    fn host(self: Folder) win.HWND {
        return win.FindWindowW(host_class, self.title);
    }

    fn databaseDigest(self: Folder) !files.HexDigest {
        const file = try self.dir.openFile(db_path, .{});
        defer file.close();
        var header: [16]u8 = undefined;
        if ((try file.readAll(&header)) != header.len or !std.mem.eql(u8, &header, "SQLite format 3\x00"))
            return error.MissingSqliteHeader;
        try file.seekTo(0);
        return files.hex(try files.fileDigest(file));
    }
};

fn finite(logs: std.fs.Dir, report: *Report, folder: Folder, name: []const u8, args: []const []const u8, exit_code: u32, stderr: []const u8) !void {
    var child = try Child.init(logs, report, folder, name, args);
    defer child.deinit();
    try child.expectExit(exit_code, stderr);
}

fn workerMode(logs: std.fs.Dir, report: *Report, folder: Folder) !void {
    var entropy: [16]u8 = undefined;
    std.crypto.random.bytes(&entropy);
    const name = try std.fmt.allocPrint(allocator, "chatpalette-startup-{s}", .{std.fmt.bytesToHex(entropy, .lower)});
    defer allocator.free(name);
    const pipe_w = try wideName("\\\\.\\pipe\\{s}", name);
    defer allocator.free(pipe_w);
    const new_pipe = win.CreateNamedPipeW(
        pipe_w,
        win.PIPE_ACCESS_DUPLEX | win.FILE_FLAG_FIRST_PIPE_INSTANCE | win.FILE_FLAG_OVERLAPPED,
        win.PIPE_TYPE_BYTE | win.PIPE_READMODE_BYTE | win.PIPE_WAIT | win.PIPE_REJECT_REMOTE_CLIENTS,
        1,
        65536,
        65536,
        0,
        null,
    );
    if (new_pipe == null or new_pipe == kernel.INVALID_HANDLE_VALUE) return error.CreateStartupPipe;
    var pipe: win.HANDLE = new_pipe;
    defer if (pipe != null) {
        _ = win.CloseHandle(pipe);
    };
    const connect_event = win.CreateEventW(null, 1, 0, null) orelse return error.CreateStartupEvent;
    defer _ = win.CloseHandle(connect_event);
    var connect_ov = std.mem.zeroes(win.OVERLAPPED);
    connect_ov.hEvent = connect_event;
    if (win.ConnectNamedPipe(pipe, &connect_ov) == 0) {
        const connect_err = win.GetLastError();
        if (connect_err != win.ERROR_IO_PENDING and connect_err != win.ERROR_PIPE_CONNECTED)
            return error.ListenStartupPipe;
    }
    defer {
        _ = win.CancelIoEx(pipe, &connect_ov);
        var ignored_bytes: win.DWORD = 0;
        _ = win.GetOverlappedResult(pipe, &connect_ov, &ignored_bytes, 1);
    }
    const event_w = try wideName("{s}-ready", name);
    defer allocator.free(event_w);
    win.SetLastError(0);
    const ready = win.CreateEventW(null, 0, 0, event_w) orelse return error.CreateStartupEvent;
    defer _ = win.CloseHandle(ready);
    if (win.GetLastError() == win.ERROR_ALREADY_EXISTS) return error.StartupEventExists;

    var child = try Child.init(logs, report, folder, "02-worker-mode", &.{ "-PipeName", name });
    defer child.deinit();
    const handles = [_]win.HANDLE{ ready, child.managed.handle };
    switch (win.WaitForMultipleObjects(handles.len, &handles, 0, deadline_ms)) {
        win.WAIT_OBJECT_0 => {},
        win.WAIT_OBJECT_0 + 1 => return error.WorkerExitedBeforeReady,
        win.WAIT_TIMEOUT => {
            child.trial.timed_out = true;
            return error.WorkerReadinessTimedOut;
        },
        else => return error.WaitForStartupWorker,
    }
    child.trial.ready_ms = child.timer.read() / std.time.ns_per_ms;
    try expectMissing(folder.dir, "data");
    if (win.CloseHandle(pipe) == 0) return error.CloseStartupPipe;
    pipe = null;
    try child.expectExit(1, "ChatPalette: EndOfStream");
}

fn wideName(comptime format: []const u8, name: []const u8) ![:0]u16 {
    const bytes = try std.fmt.allocPrint(allocator, format, .{name});
    defer allocator.free(bytes);
    return std.unicode.utf8ToUtf16LeAllocZ(allocator, bytes);
}

const Child = struct {
    managed: process.ManagedChild,
    output: std.fs.Dir,
    timer: std.time.Timer,
    trial: *Trial,

    fn init(parent: std.fs.Dir, report: *Report, folder: Folder, name: []const u8, args: []const []const u8) !Child {
        const arena = report.arena.allocator();
        const recorded_args = try arena.alloc([]const u8, args.len);
        for (recorded_args, args) |*recorded, argument| recorded.* = try arena.dupe(u8, argument);
        const trial = &report.trials[report.trial_count];
        report.trial_count += 1;
        trial.* = .{ .name = name, .folder = folder.name, .args = recorded_args };

        const argv = try allocator.alloc([]const u8, args.len + 1);
        defer allocator.free(argv);
        argv[0] = folder.exe;
        @memcpy(argv[1..], args);
        try parent.makeDir(name);
        var output = try parent.openDir(name, .{});
        errdefer output.close();

        const timer = try std.time.Timer.start();
        const managed = try process.ManagedChild.start(allocator, argv, folder.path, .{ .output = output });
        trial.pid = managed.pid;
        return .{
            .managed = managed,
            .output = output,
            .timer = timer,
            .trial = trial,
        };
    }

    fn deinit(self: *Child) void {
        self.managed.finishJob() catch |failure| {
            self.trial.cleanup_error = @errorName(failure);
        };
        if (self.trial.exit_code == null) {
            self.collect(5000) catch |failure| {
                if (self.trial.cleanup_error == null) self.trial.cleanup_error = @errorName(failure);
            };
        }
        self.managed.close();
        self.output.close();
    }

    fn collect(self: *Child, timeout_ms: u32) !void {
        kernel.WaitForSingleObject(self.managed.handle, timeout_ms) catch |failure| {
            if (failure == error.WaitTimeOut) self.trial.timed_out = true;
            return failure;
        };
        var exit_code: u32 = undefined;
        if (kernel.kernel32.GetExitCodeProcess(self.managed.handle, &exit_code) == 0) return error.ReadStartupExitCode;
        self.trial.exit_code = exit_code;
        self.trial.elapsed_ms = self.timer.read() / std.time.ns_per_ms;
        self.trial.stdout_bytes = (try self.output.statFile("stdout.txt")).size;
        self.trial.stderr_bytes = (try self.output.statFile("stderr.txt")).size;
    }

    fn expectExit(self: *Child, exit_code: u32, stderr: []const u8) !void {
        try self.collect(deadline_ms);
        if (self.trial.exit_code.? != exit_code) return error.UnexpectedStartupExitCode;
        if (self.trial.stdout_bytes.? != 0) return error.UnexpectedStartupStdout;
        if (stderr.len == 0) {
            if (self.trial.stderr_bytes.? != 0) return error.UnexpectedStartupStderr;
        } else {
            const message = try self.output.readFileAlloc(allocator, "stderr.txt", 64 * 1024);
            defer allocator.free(message);
            if (std.mem.indexOf(u8, message, stderr) == null) return error.MissingStartupStderr;
        }
    }

    fn ownedHost(self: Child, folder: Folder) !win.HWND {
        const host = folder.host() orelse return error.QuietHostNotFound;
        var pid: win.DWORD = 0;
        if (win.GetWindowThreadProcessId(host, &pid) == 0 or pid != self.managed.pid)
            return error.HostNotOwnedByStartupProcess;
        kernel.WaitForSingleObject(self.managed.handle, 0) catch |failure| {
            if (failure == error.WaitTimeOut) return host;
            return failure;
        };
        return error.QuietProcessExitedEarly;
    }

    fn waitHost(self: *Child, folder: Folder) !win.HWND {
        while (self.timer.read() < deadline_ms * std.time.ns_per_ms) {
            kernel.WaitForSingleObject(self.managed.handle, 0) catch |failure| {
                if (failure != error.WaitTimeOut) return failure;
                if (folder.host() != null) {
                    const host = try self.ownedHost(folder);
                    self.trial.ready_ms = self.timer.read() / std.time.ns_per_ms;
                    return host;
                }
                std.Thread.sleep(20 * std.time.ns_per_ms);
                continue;
            };
            return error.QuietProcessExitedEarly;
        }
        self.trial.timed_out = true;
        return error.QuietReadinessTimedOut;
    }
};
