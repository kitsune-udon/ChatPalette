//! Unified Win32 Job-Object child process launcher, stdio capture, and atomic JSON result writer.
const std = @import("std");
const files = @import("files.zig");
const abi = @import("win_abi_core");
const tools_abi = abi.tools;
const win = std.os.windows;

const CreateJobObjectW = abi.CreateJobObjectW;
const SetInformationJobObject = abi.SetInformationJobObject;
const QueryInformationJobObject = abi.QueryInformationJobObject;
const AssignProcessToJobObject = abi.AssignProcessToJobObject;
const TerminateJobObject = abi.TerminateJobObject;
const ResumeThread = abi.ResumeThread;

const ExtendedLimits = abi.JOBOBJECT_EXTENDED_LIMIT_INFORMATION;
const Accounting = abi.JOBOBJECT_BASIC_ACCOUNTING_INFORMATION;

pub const Result = struct {
    exit_code: u32,
    timed_out: bool,
    stderr_bytes: u64,
    elapsed_ms: u64,

    pub fn passed(self: Result) bool {
        return self.exit_code == 0 and !self.timed_out and self.stderr_bytes == 0;
    }
};

pub const Observation = struct {
    result: ?Result = null,
    failure: ?anyerror = null,
    cleanup_failure: ?anyerror = null,
};

fn commandLine(allocator: std.mem.Allocator, argv: []const []const u8) ![:0]u16 {
    var buf = std.Io.Writer.Allocating.init(allocator);
    defer buf.deinit();
    for (argv, 0..) |word, index| {
        if (index != 0) try buf.writer.writeByte(' ');
        try buf.writer.writeByte('"');
        var backslashes: usize = 0;
        for (word) |ch| {
            if (ch == 0) return error.InvalidProcessArgument;
            if (ch == '\\') {
                backslashes += 1;
                continue;
            }
            if (ch == '"') backslashes = backslashes * 2 + 1;
            try buf.writer.splatByteAll('\\', backslashes);
            backslashes = 0;
            try buf.writer.writeByte(ch);
        }
        try buf.writer.splatByteAll('\\', backslashes * 2);
        try buf.writer.writeByte('"');
    }
    return std.unicode.utf8ToUtf16LeAllocZ(allocator, buf.written());
}

fn jobCount(job: win.HANDLE) !u32 {
    var account: Accounting = undefined;
    if (QueryInformationJobObject(job, abi.JobObjectBasicAccountingInformation, &account, @sizeOf(Accounting), null) == 0) {
        return error.CouldNotQueryTestJob;
    }
    return account.ActiveProcesses;
}

fn stopJob(job: win.HANDLE) !void {
    if (try jobCount(job) == 0) return;
    if (TerminateJobObject(job, 124) == 0) return error.CouldNotTerminateTestJob;
    var timer = try std.time.Timer.start();
    while (try jobCount(job) != 0) {
        if (timer.read() >= 5000 * std.time.ns_per_ms) return error.TestJobDidNotExit;
        std.Thread.sleep(20 * std.time.ns_per_ms);
    }
}

fn newKillOnCloseJob() !win.HANDLE {
    const job = CreateJobObjectW(null, null) orelse return error.CouldNotCreateTestJob;
    errdefer win.CloseHandle(job);
    var limits: ExtendedLimits = .{};
    limits.BasicLimitInformation.LimitFlags = abi.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (SetInformationJobObject(job, abi.JobObjectExtendedLimitInformation, &limits, @sizeOf(ExtendedLimits)) == 0)
        return error.CouldNotSetTestJobLimits;
    return job;
}

fn cleanupUnassigned(handle: win.HANDLE) !void {
    try win.TerminateProcess(handle, 125);
    try win.WaitForSingleObject(handle, 5000);
}

fn openNullDevice(access: abi.DWORD, open_err: anyerror) !win.HANDLE {
    var attributes = abi.SECURITY_ATTRIBUTES{
        .nLength = @sizeOf(abi.SECURITY_ATTRIBUTES),
        .lpSecurityDescriptor = null,
        .bInheritHandle = abi.TRUE,
    };
    const handle = abi.CreateFileW(
        std.unicode.utf8ToUtf16LeStringLiteral("NUL"),
        access,
        abi.FILE_SHARE_READ | abi.FILE_SHARE_WRITE,
        &attributes,
        abi.OPEN_EXISTING,
        0,
        null,
    );
    if (handle == abi.INVALID_HANDLE_VALUE or handle == null) return open_err;
    return @ptrCast(handle.?);
}

fn nullInput() !win.HANDLE {
    return openNullDevice(abi.GENERIC_READ, error.CouldNotOpenNullInput);
}

fn nullOutput() !win.HANDLE {
    return openNullDevice(abi.GENERIC_WRITE, error.CouldNotOpenNullOutput);
}

/// Creates an inheritable temporary file in `%TEMP%` (falling back to `%TMP%`) with
/// `FILE_FLAG_DELETE_ON_CLOSE` so the OS removes it automatically once the last handle closes.
fn createDeleteOnCloseTemp(allocator: std.mem.Allocator, prefix: []const u8) !win.HANDLE {
    const temp_dir = std.process.getEnvVarOwned(allocator, "TEMP") catch
        try std.process.getEnvVarOwned(allocator, "TMP");
    defer allocator.free(temp_dir);
    var nonce: [8]u8 = undefined;
    var attributes = abi.SECURITY_ATTRIBUTES{
        .nLength = @sizeOf(abi.SECURITY_ATTRIBUTES),
        .lpSecurityDescriptor = null,
        .bInheritHandle = abi.TRUE,
    };
    const flags: abi.DWORD = abi.FILE_ATTRIBUTE_TEMPORARY | abi.FILE_FLAG_DELETE_ON_CLOSE;
    for (0..16) |_| {
        std.crypto.random.bytes(&nonce);
        const name = try std.fmt.allocPrint(allocator, "{s}-{x}.tmp", .{ prefix, &nonce });
        defer allocator.free(name);
        const full = try std.fs.path.join(allocator, &.{ temp_dir, name });
        defer allocator.free(full);
        const full_w = try files.toExtendedWinPathW(allocator, full);
        defer allocator.free(full_w);
        const handle = abi.CreateFileW(
            full_w.ptr,
            abi.GENERIC_READ | abi.GENERIC_WRITE,
            abi.FILE_SHARE_READ | abi.FILE_SHARE_WRITE | abi.FILE_SHARE_DELETE,
            &attributes,
            abi.CREATE_NEW,
            flags,
            null,
        );
        if (handle != abi.INVALID_HANDLE_VALUE and handle != null) return @ptrCast(handle.?);
        if (abi.GetLastError() != abi.ERROR_FILE_EXISTS) return error.CouldNotCreateTempCapture;
    }
    return error.CouldNotCreateTempCapture;
}

fn readHandleFromStart(allocator: std.mem.Allocator, handle: win.HANDLE, max_bytes: usize, truncate: bool) ![]u8 {
    const file: std.fs.File = .{ .handle = handle };
    try file.seekTo(0);
    const end_pos = try file.getEndPos();
    if (!truncate and end_pos > max_bytes) return error.StreamTooLong;
    const to_read: usize = @intCast(@min(end_pos, @as(u64, max_bytes)));
    const buf = try allocator.alloc(u8, to_read);
    errdefer allocator.free(buf);
    var filled: usize = 0;
    while (filled < to_read) {
        const n = try file.read(buf[filled..]);
        if (n == 0) break;
        filled += n;
    }
    return if (filled == to_read) buf else allocator.realloc(buf, filled);
}

fn spawnSuspended(
    allocator: std.mem.Allocator,
    exe: []const u8,
    argv: []const []const u8,
    cwd: []const u8,
    visible: bool,
    inherit_handles: abi.BOOL,
    startup: *abi.STARTUPINFOW,
) !abi.PROCESS_INFORMATION {
    const exe_w = try files.toExtendedWinPathW(allocator, exe);
    defer allocator.free(exe_w);
    const cwd_w = try files.toExtendedWinPathW(allocator, cwd);
    defer allocator.free(cwd_w);
    const cmd_w = try commandLine(allocator, argv);
    defer allocator.free(cmd_w);
    var info: abi.PROCESS_INFORMATION = std.mem.zeroes(abi.PROCESS_INFORMATION);
    var creation_flags: u32 = abi.CREATE_SUSPENDED;
    if (!visible) creation_flags |= abi.CREATE_NO_WINDOW;

    if (inherit_handles != 0 and (startup.dwFlags & win.STARTF_USESTDHANDLES) != 0) {
        // Confine handle inheritance strictly to the child's stdio handles via
        // `PROC_THREAD_ATTRIBUTE_HANDLE_LIST` so concurrent parallel spawns never inherit sibling handles.
        var handle_list: [3]abi.HANDLE = undefined;
        var list_len: usize = 0;
        for ([_]abi.HANDLE{ startup.hStdInput, startup.hStdOutput, startup.hStdError }) |maybe_h| {
            const h = maybe_h orelse continue;
            if (h == win.INVALID_HANDLE_VALUE) continue;
            var duplicate = false;
            for (handle_list[0..list_len]) |existing| {
                if (existing == h) {
                    duplicate = true;
                    break;
                }
            }
            if (!duplicate) {
                handle_list[list_len] = h;
                list_len += 1;
            }
        }
        if (list_len != 0) {
            var attr_size: usize = 0;
            _ = tools_abi.InitializeProcThreadAttributeList(null, 1, 0, &attr_size);
            if (attr_size == 0) return error.CouldNotInitProcThreadAttributes;
            const attr_buf = try allocator.alignedAlloc(u8, .of(usize), attr_size);
            defer allocator.free(attr_buf);
            if (tools_abi.InitializeProcThreadAttributeList(attr_buf.ptr, 1, 0, &attr_size) == 0)
                return error.CouldNotInitProcThreadAttributes;
            defer tools_abi.DeleteProcThreadAttributeList(attr_buf.ptr);
            if (tools_abi.UpdateProcThreadAttribute(
                attr_buf.ptr,
                0,
                tools_abi.PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
                @ptrCast(&handle_list),
                list_len * @sizeOf(abi.HANDLE),
                null,
                null,
            ) == 0) return error.CouldNotUpdateProcThreadAttributes;

            var startup_ex: tools_abi.STARTUPINFOEXW = .{
                .StartupInfo = startup.*,
                .lpAttributeList = attr_buf.ptr,
            };
            startup_ex.StartupInfo.cb = @sizeOf(tools_abi.STARTUPINFOEXW);
            if (abi.CreateProcessW(
                exe_w.ptr,
                cmd_w.ptr,
                null,
                null,
                1,
                creation_flags | tools_abi.EXTENDED_STARTUPINFO_PRESENT,
                null,
                cwd_w.ptr,
                &startup_ex.StartupInfo,
                &info,
            ) == 0) return mapCreateProcessError(exe);
            return info;
        }
    }
    if (abi.CreateProcessW(
        exe_w.ptr,
        cmd_w.ptr,
        null,
        null,
        inherit_handles,
        creation_flags,
        null,
        cwd_w.ptr,
        startup,
        &info,
    ) == 0) return mapCreateProcessError(exe);
    return info;
}

fn mapCreateProcessError(exe: []const u8) anyerror {
    const last_err = win.GetLastError();
    return switch (last_err) {
        .FILE_NOT_FOUND, .PATH_NOT_FOUND => error.FileNotFound,
        .ACCESS_DENIED => error.AccessDenied,
        .INVALID_NAME => error.InvalidExe,
        else => {
            std.debug.print("CreateProcessW 失敗 (Win32 error {d}): {s}\n", .{ @intFromEnum(last_err), exe });
            return error.Unexpected;
        },
    };
}

const CapturedStdio = struct {
    stdout: ?std.fs.File = null,
    stderr: ?std.fs.File = null,
    stdin: ?win.HANDLE = null,

    fn open(dir: std.fs.Dir, startup: *abi.STARTUPINFOW) !CapturedStdio {
        var self: CapturedStdio = .{};
        errdefer self.close();
        self.stdout = try dir.createFile("stdout.txt", .{ .exclusive = true, .read = true });
        try win.SetHandleInformation(self.stdout.?.handle, win.HANDLE_FLAG_INHERIT, win.HANDLE_FLAG_INHERIT);
        self.stderr = try dir.createFile("stderr.txt", .{ .exclusive = true, .read = true });
        try win.SetHandleInformation(self.stderr.?.handle, win.HANDLE_FLAG_INHERIT, win.HANDLE_FLAG_INHERIT);
        self.stdin = try nullInput();
        startup.dwFlags = win.STARTF_USESTDHANDLES;
        startup.hStdInput = self.stdin.?;
        startup.hStdOutput = self.stdout.?.handle;
        startup.hStdError = self.stderr.?.handle;
        return self;
    }

    fn close(self: CapturedStdio) void {
        if (self.stdout) |f| f.close();
        if (self.stderr) |f| f.close();
        if (self.stdin) |h| win.CloseHandle(h);
    }
};

/// Unified suspended-spawn + Kill-On-Close Job-Object child process handle.
pub const Child = struct {
    handle: win.HANDLE,
    pid: u32,
    job: ?win.HANDLE,

    pub const Stdio = enum {
        inherit,
        null_dev,
    };

    pub const Options = struct {
        cwd: ?[]const u8 = null,
        visible: bool = false,
        stdio: Stdio = .inherit,
        assign_err: anyerror = error.CouldNotAssignTestJob,
        resume_err: anyerror = error.CouldNotResumeTest,
    };

    const SpawnOptions = struct {
        exe: []const u8,
        argv: []const []const u8,
        cwd: []const u8,
        visible: bool = false,
        use_job: bool = true,
        inherit_handles: abi.BOOL = 0,
        startup: *abi.STARTUPINFOW,
        assign_err: anyerror = error.CouldNotAssignTestJob,
        resume_err: anyerror = error.CouldNotResumeTest,
    };

    const WaitOutcome = struct {
        exit_code: u32,
        timed_out: bool,
    };

    fn spawnInternal(allocator: std.mem.Allocator, opts: SpawnOptions) !Child {
        const job: ?win.HANDLE = if (opts.use_job) try newKillOnCloseJob() else null;
        errdefer if (job) |j| win.CloseHandle(j);

        const info = try spawnSuspended(allocator, opts.exe, opts.argv, opts.cwd, opts.visible, opts.inherit_handles, opts.startup);
        const h_thread = info.hThread orelse {
            if (info.hProcess) |hp| {
                cleanupUnassigned(hp) catch |err| std.debug.print("警告: 未割当子プロセスの終了に失敗 ({s})\n", .{@errorName(err)});
                win.CloseHandle(hp);
            }
            return opts.resume_err;
        };
        defer win.CloseHandle(h_thread);
        const h_process = info.hProcess orelse return opts.assign_err;
        var assigned = false;
        errdefer {
            if (assigned) {
                stopJob(job.?) catch |err| std.debug.print("警告: 起動失敗後の Job 停止に失敗 ({s})\n", .{@errorName(err)});
            } else {
                cleanupUnassigned(h_process) catch |err| std.debug.print("警告: 起動失敗後の子プロセス終了に失敗 ({s})\n", .{@errorName(err)});
            }
            win.CloseHandle(h_process);
        }
        if (job) |j| {
            if (AssignProcessToJobObject(j, h_process) == 0) return opts.assign_err;
            assigned = true;
        }
        if (ResumeThread(h_thread) == std.math.maxInt(u32)) return opts.resume_err;
        return .{ .handle = h_process, .pid = info.dwProcessId, .job = job };
    }

    pub fn start(allocator: std.mem.Allocator, argv: []const []const u8, options: Options) !Child {
        if (argv.len == 0) return error.InvalidProcessArgument;
        var startup = std.mem.zeroes(abi.STARTUPINFOW);
        startup.cb = @sizeOf(abi.STARTUPINFOW);
        var null_in: ?win.HANDLE = null;
        defer if (null_in) |h| win.CloseHandle(h);
        var null_out: ?win.HANDLE = null;
        defer if (null_out) |h| win.CloseHandle(h);

        const inherit: abi.BOOL = switch (options.stdio) {
            .inherit => 0,
            .null_dev => blk: {
                null_in = try nullInput();
                null_out = try nullOutput();
                startup.dwFlags = win.STARTF_USESTDHANDLES;
                startup.hStdInput = null_in.?;
                startup.hStdOutput = null_out.?;
                startup.hStdError = null_out.?;
                break :blk 1;
            },
        };

        const owned_cwd: ?[]u8 = if (options.cwd == null) try std.process.getCwdAlloc(allocator) else null;
        defer if (owned_cwd) |c| allocator.free(c);
        return spawnInternal(allocator, .{
            .exe = argv[0],
            .argv = argv,
            .cwd = options.cwd orelse owned_cwd.?,
            .visible = options.visible,
            .use_job = true,
            .inherit_handles = inherit,
            .startup = &startup,
            .assign_err = options.assign_err,
            .resume_err = options.resume_err,
        });
    }

    fn finishCleanup(self: Child, exited: bool) !void {
        if (self.job) |j| {
            try stopJob(j);
        } else if (!exited) {
            try cleanupUnassigned(self.handle);
        }
    }

    fn waitAndStop(self: Child, timeout_ms: u32, cleanup_failure: ?*?anyerror) !WaitOutcome {
        var exited = false;
        var stop_attempted = false;
        defer if (!stop_attempted) {
            self.finishCleanup(exited) catch |failure| {
                if (cleanup_failure) |slot| slot.* = failure;
            };
        };
        const timed_out = wait_single: {
            win.WaitForSingleObject(self.handle, timeout_ms) catch |err| {
                if (err == error.WaitTimeOut) break :wait_single true;
                return err;
            };
            break :wait_single false;
        };
        exited = !timed_out;
        var exit_code: u32 = 124;
        if (exited and abi.GetExitCodeProcess(@ptrCast(self.handle), &exit_code) == 0)
            return error.CouldNotReadTestExitCode;
        stop_attempted = true;
        self.finishCleanup(exited) catch |failure| {
            if (cleanup_failure) |slot| {
                slot.* = failure;
            } else {
                return failure;
            }
        };
        return .{ .exit_code = exit_code, .timed_out = timed_out };
    }

    pub fn stop(self: Child) !void {
        try self.finishCleanup(false);
    }

    pub fn close(self: Child) void {
        if (self.job) |j| win.CloseHandle(j);
        win.CloseHandle(self.handle);
    }

    pub fn fromHandleForTest(handle: win.HANDLE, pid: u32) Child {
        if (!@import("builtin").is_test) @compileError("Child.fromHandleForTest is test-only");
        return .{ .handle = handle, .pid = pid, .job = null };
    }
};

pub const Mode = enum {
    canonical,
    /// App Execution Aliases are Windows reparse points resolved by CreateProcessW.
    app_execution_alias,
    /// The Sandbox broker can be started by the CLI and must outlive that command.
    sandbox_start,
};

fn resolveExecutable(allocator: std.mem.Allocator, argv: []const []const u8, timeout_ms: u32, mode: Mode) !struct { path: []const u8, owned: bool } {
    if (argv.len == 0 or timeout_ms == 0 or timeout_ms == win.INFINITE) return error.InvalidProcessArgument;
    const exe: []const u8 = switch (mode) {
        .canonical => try std.fs.cwd().realpathAlloc(allocator, argv[0]),
        .app_execution_alias, .sandbox_start => if (std.fs.path.isAbsolute(argv[0])) argv[0] else return error.ExpectedAbsoluteAppExecutionAlias,
    };
    errdefer if (mode == .canonical) allocator.free(exe);
    if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(exe), ".exe")) return error.ExpectedExecutable;
    return .{ .path = exe, .owned = mode == .canonical };
}

/// Run a test in a new Job Object (except `.sandbox_start`). The child thread starts only after
/// assignment so its descendants cannot escape the deadline and cleanup between spawn and assignment.
pub fn run(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    cwd: []const u8,
    output: std.fs.Dir,
    timeout_ms: u32,
    mode: Mode,
) !Result {
    const observation = observe(allocator, argv, cwd, output, timeout_ms, mode);
    if (observation.failure) |failure| {
        if (observation.cleanup_failure) |cleanup| {
            std.debug.print("子プロセスの後始末 {s}\n", .{@errorName(cleanup)});
        }
        return failure;
    }
    if (observation.cleanup_failure) |failure| return failure;
    return observation.result.?;
}

pub fn observe(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    cwd: []const u8,
    output: std.fs.Dir,
    timeout_ms: u32,
    mode: Mode,
) Observation {
    var observation: Observation = .{};
    observation.result = execute(allocator, argv, cwd, output, timeout_ms, mode, &observation.cleanup_failure) catch |failure| {
        observation.failure = failure;
        return observation;
    };
    return observation;
}

/// Runs an App Execution Alias (e.g. `wsb.exe list --raw`) inside a Job Object and captures
/// stdout (and up to 4 KiB of stderr for non-zero exit diagnostics) via `FILE_FLAG_DELETE_ON_CLOSE`
/// temporary handles — zero extra threads, zero pipe deadlock, zero disk residue.
pub fn captureStdout(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    cwd: []const u8,
    timeout_ms: u32,
    max_stdout_bytes: usize,
) ![]u8 {
    const resolved = try resolveExecutable(allocator, argv, timeout_ms, .app_execution_alias);
    defer if (resolved.owned) allocator.free(resolved.path);

    const stdout_h = try createDeleteOnCloseTemp(allocator, "cp-out");
    defer win.CloseHandle(stdout_h);
    const stderr_h = try createDeleteOnCloseTemp(allocator, "cp-err");
    defer win.CloseHandle(stderr_h);
    const null_in = try nullInput();
    defer win.CloseHandle(null_in);

    var startup = std.mem.zeroes(abi.STARTUPINFOW);
    startup.cb = @sizeOf(abi.STARTUPINFOW);
    startup.dwFlags = win.STARTF_USESTDHANDLES;
    startup.hStdInput = null_in;
    startup.hStdOutput = stdout_h;
    startup.hStdError = stderr_h;

    const child = try Child.spawnInternal(allocator, .{
        .exe = resolved.path,
        .argv = argv,
        .cwd = cwd,
        .visible = false,
        .use_job = true,
        .inherit_handles = 1,
        .startup = &startup,
    });
    defer child.close();

    const outcome = try child.waitAndStop(timeout_ms, null);
    if (outcome.timed_out) return error.ProcessTimedOut;
    if (outcome.exit_code != 0) {
        if (readHandleFromStart(allocator, stderr_h, 4096, true)) |err_bytes| {
            defer allocator.free(err_bytes);
            const trimmed = std.mem.trim(u8, err_bytes, " \r\n\t");
            if (trimmed.len != 0) {
                std.debug.print("コマンド失敗 (exit={d}): {s}\n", .{ outcome.exit_code, trimmed });
            }
        } else |_| {}
        return error.ProcessExitedNonZero;
    }
    return readHandleFromStart(allocator, stdout_h, max_stdout_bytes, false);
}

fn execute(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    cwd: []const u8,
    output: std.fs.Dir,
    timeout_ms: u32,
    mode: Mode,
    cleanup_failure: *?anyerror,
) !Result {
    const resolved = try resolveExecutable(allocator, argv, timeout_ms, mode);
    defer if (resolved.owned) allocator.free(resolved.path);

    var startup = std.mem.zeroes(abi.STARTUPINFOW);
    startup.cb = @sizeOf(abi.STARTUPINFOW);
    const stdio = try CapturedStdio.open(output, &startup);
    defer stdio.close();

    var timer = try std.time.Timer.start();
    const child = try Child.spawnInternal(allocator, .{
        .exe = resolved.path,
        .argv = argv,
        .cwd = cwd,
        .visible = false,
        .use_job = mode != .sandbox_start,
        .inherit_handles = 1,
        .startup = &startup,
    });
    defer child.close();

    const outcome = try child.waitAndStop(timeout_ms, cleanup_failure);
    return .{
        .exit_code = outcome.exit_code,
        .timed_out = outcome.timed_out,
        .stderr_bytes = try stdio.stderr.?.getEndPos(),
        .elapsed_ms = timer.read() / std.time.ns_per_ms,
    };
}

pub fn saveResult(allocator: std.mem.Allocator, output: []const u8, result: anytype) !void {
    const pending = try std.fs.path.join(allocator, &.{ output, "result.pending.json" });
    defer allocator.free(pending);
    const final = try std.fs.path.join(allocator, &.{ output, "result.json" });
    defer allocator.free(final);
    const bytes = try std.json.Stringify.valueAlloc(allocator, result, .{ .whitespace = .indent_2 });
    defer allocator.free(bytes);
    const cwd = std.fs.cwd();
    const file = try cwd.createFile(pending, .{ .exclusive = true });
    errdefer cwd.deleteFile(pending) catch |err| {
        std.debug.print("Could not remove the incomplete test result at {s}: {s}\n", .{ pending, @errorName(err) });
    };
    {
        defer file.close();
        try file.writeAll(bytes);
        try file.sync();
    }
    try files.publish(allocator, pending, final);
}

test "result publication preserves both a competing final result and another writer's pending file" {
    const alloc = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const path = try temp.dir.realpathAlloc(alloc, ".");
    defer alloc.free(path);

    try files.writeNew(temp.dir, "result.pending.json", "another writer");
    if (saveResult(alloc, path, .{ .passed = false })) |_| {
        return error.ReplacedPendingResult;
    } else |_| {}
    try std.testing.expectEqual(files.digest("another writer"), try files.readDigest(temp.dir, "result.pending.json"));
    try std.testing.expectError(error.FileNotFound, temp.dir.access("result.json", .{}));

    try temp.dir.deleteFile("result.pending.json");
    try files.writeNew(temp.dir, "result.json", "published winner");
    try std.testing.expectError(error.OutputExists, saveResult(alloc, path, .{ .passed = false }));
    try std.testing.expectEqual(files.digest("published winner"), try files.readDigest(temp.dir, "result.json"));
    try std.testing.expectError(error.FileNotFound, temp.dir.access("result.pending.json", .{}));
}

test "CapturedStdio.open closes stdout cleanly without double-closing when stderr creation fails" {
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try files.writeNew(temp.dir, "stderr.txt", "existing");
    var startup = std.mem.zeroes(abi.STARTUPINFOW);
    startup.cb = @sizeOf(abi.STARTUPINFOW);
    try std.testing.expectError(error.PathAlreadyExists, CapturedStdio.open(temp.dir, &startup));
}

test "captureStdout captures stdout via delete-on-close temp handle with zero threads" {
    const alloc = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const cwd = try temp.dir.realpathAlloc(alloc, ".");
    defer alloc.free(cwd);
    const out = try captureStdout(
        alloc,
        &.{ "C:\\Windows\\System32\\where.exe", "cmd.exe" },
        cwd,
        5000,
        4096,
    );
    defer alloc.free(out);
    try std.testing.expect(std.ascii.indexOfIgnoreCase(out, "cmd.exe") != null);
}
