const std = @import("std");
const files = @import("files.zig");
const win32 = @import("win32.zig");
const win = std.os.windows;

const CreateJobObjectW = win32.CreateJobObjectW;
const SetInformationJobObject = win32.SetInformationJobObject;
const QueryInformationJobObject = win32.QueryInformationJobObject;
const AssignProcessToJobObject = win32.AssignProcessToJobObject;
const TerminateJobObject = win32.TerminateJobObject;
const ResumeThread = win32.ResumeThread;

const ExtendedLimits = win32.JOBOBJECT_EXTENDED_LIMIT_INFORMATION;
const Accounting = win32.JOBOBJECT_BASIC_ACCOUNTING_INFORMATION;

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
    if (QueryInformationJobObject(job, win32.JobObjectBasicAccountingInformation, &account, @sizeOf(Accounting), null) == 0) {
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
    limits.BasicLimitInformation.LimitFlags = win32.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (SetInformationJobObject(job, win32.JobObjectExtendedLimitInformation, &limits, @sizeOf(ExtendedLimits)) == 0)
        return error.CouldNotSetTestJobLimits;
    return job;
}

pub const SandboxConnector = struct {
    handle: win.HANDLE,
    job: win.HANDLE,

    pub fn start(alloc: std.mem.Allocator, argv: []const []const u8) !SandboxConnector {
        const job = try newKillOnCloseJob();
        errdefer win.CloseHandle(job);
        var child = std.process.Child.init(argv, alloc);
        child.stdin_behavior = .Ignore;
        child.stdout_behavior = .Ignore;
        child.stderr_behavior = .Ignore;
        child.start_suspended = true;
        try child.spawn();
        defer win.CloseHandle(child.thread_handle);
        errdefer {
            cleanupUnassigned(child.id) catch |err| std.debug.print("Sandbox接続プロセスの後始末 {s}\n", .{@errorName(err)});
            win.CloseHandle(child.id);
        }
        if (AssignProcessToJobObject(job, child.id) == 0) return error.CouldNotAssignSandboxConnector;
        if (ResumeThread(child.thread_handle) == std.math.maxInt(u32)) return error.CouldNotResumeSandboxConnector;
        return .{ .handle = child.id, .job = job };
    }

    pub fn stop(self: SandboxConnector) !void {
        try stopJob(self.job);
    }

    pub fn close(self: SandboxConnector) void {
        win.CloseHandle(self.job);
        win.CloseHandle(self.handle);
    }
};

/// Runs a child process with inherited standard I/O inside a `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`
/// Job Object so interrupting or terminating the parent never leaves orphaned sibling tools or descendants.
pub fn runInherited(allocator: std.mem.Allocator, argv: []const []const u8) !u32 {
    if (argv.len == 0) return error.InvalidProcessArgument;
    const job = try newKillOnCloseJob();
    defer win.CloseHandle(job);
    var child = std.process.Child.init(argv, allocator);
    child.stdin_behavior = .Inherit;
    child.stdout_behavior = .Inherit;
    child.stderr_behavior = .Inherit;
    child.start_suspended = true;
    try child.spawn();
    defer win.CloseHandle(child.thread_handle);
    defer win.CloseHandle(child.id);
    var assigned = false;
    var stop_attempted = false;
    defer if (!stop_attempted) {
        const cleanup = if (assigned) stopJob(job) else cleanupUnassigned(child.id);
        cleanup catch {};
    };
    if (AssignProcessToJobObject(job, child.id) == 0) return error.CouldNotAssignTestJob;
    assigned = true;
    if (ResumeThread(child.thread_handle) == std.math.maxInt(u32)) return error.CouldNotResumeTest;
    try win.WaitForSingleObject(child.id, win.INFINITE);
    var exit_code: u32 = 1;
    if (win.kernel32.GetExitCodeProcess(child.id, &exit_code) == 0)
        return error.CouldNotReadTestExitCode;
    stop_attempted = true;
    try stopJob(job);
    return exit_code;
}

const CapturedStdio = struct {
    stdout: ?std.fs.File = null,
    stderr: ?std.fs.File = null,
    stdin: ?win.HANDLE = null,

    fn open(dir: std.fs.Dir, startup: *win.STARTUPINFOW) !CapturedStdio {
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

pub const EnvOverride = struct {
    key: []const u8,
    value: []const u8,
};

fn buildWindowsEnvBlock(allocator: std.mem.Allocator, overrides: []const EnvOverride) ![]u16 {
    var env_map = try std.process.getEnvMap(allocator);
    defer env_map.deinit();
    for (overrides) |entry| {
        try env_map.put(entry.key, entry.value);
    }
    return std.process.createWindowsEnvBlock(allocator, &env_map);
}

fn spawnSuspended(
    allocator: std.mem.Allocator,
    exe: []const u8,
    argv: []const []const u8,
    cwd: []const u8,
    visible: bool,
    inherit_handles: win.BOOL,
    env_overrides: []const EnvOverride,
    startup: *win.STARTUPINFOW,
) !win.PROCESS_INFORMATION {
    const exe_w = try std.unicode.utf8ToUtf16LeAllocZ(allocator, exe);
    defer allocator.free(exe_w);
    const cwd_w = try std.unicode.utf8ToUtf16LeAllocZ(allocator, cwd);
    defer allocator.free(cwd_w);
    const cmd_w = try commandLine(allocator, argv);
    defer allocator.free(cmd_w);
    const env_block: ?[]u16 = if (env_overrides.len != 0) try buildWindowsEnvBlock(allocator, env_overrides) else null;
    defer if (env_block) |block| allocator.free(block);
    var info: win.PROCESS_INFORMATION = undefined;
    try win.CreateProcessW(exe_w.ptr, cmd_w.ptr, null, null, inherit_handles, .{
        .create_suspended = true,
        .create_no_window = !visible,
        .create_unicode_environment = env_block != null,
    }, if (env_block) |block| block.ptr else null, cwd_w.ptr, startup, &info);
    return info;
}

pub const ManagedChild = struct {
    handle: win.HANDLE,
    pid: u32,
    job: win.HANDLE,

    pub const Options = struct {
        visible: bool = false,
        output: ?std.fs.Dir = null,
    };

    pub fn start(allocator: std.mem.Allocator, argv: []const []const u8, cwd: []const u8, options: Options) !ManagedChild {
        if (argv.len == 0) return error.InvalidProcessArgument;
        var startup = std.mem.zeroes(win.STARTUPINFOW);
        startup.cb = @sizeOf(win.STARTUPINFOW);
        var stdio: CapturedStdio = .{};
        defer stdio.close();
        const inherit: win.BOOL = if (options.output) |dir| blk: {
            stdio = try CapturedStdio.open(dir, &startup);
            break :blk win.TRUE;
        } else win.FALSE;

        const job = try newKillOnCloseJob();
        errdefer win.CloseHandle(job);
        const info = try spawnSuspended(allocator, argv[0], argv, cwd, options.visible, inherit, &.{}, &startup);
        defer win.CloseHandle(info.hThread);
        errdefer {
            cleanupUnassigned(info.hProcess) catch {};
            win.CloseHandle(info.hProcess);
        }
        if (AssignProcessToJobObject(job, info.hProcess) == 0) return error.CouldNotAssignTestJob;
        if (ResumeThread(info.hThread) == std.math.maxInt(u32)) return error.CouldNotResumeTest;
        return .{ .handle = info.hProcess, .pid = info.dwProcessId, .job = job };
    }

    pub fn finishJob(self: ManagedChild) !void {
        try stopJob(self.job);
    }

    pub fn close(self: ManagedChild) void {
        win.CloseHandle(self.job);
        win.CloseHandle(self.handle);
    }
};

fn nullInput() !win.HANDLE {
    var attributes = win.SECURITY_ATTRIBUTES{
        .nLength = @sizeOf(win.SECURITY_ATTRIBUTES),
        .lpSecurityDescriptor = null,
        .bInheritHandle = win.TRUE,
    };
    const handle = win.kernel32.CreateFileW(
        std.unicode.utf8ToUtf16LeStringLiteral("NUL"),
        win.GENERIC_READ,
        win.FILE_SHARE_READ | win.FILE_SHARE_WRITE,
        &attributes,
        win.OPEN_EXISTING,
        0,
        null,
    );
    if (handle == win.INVALID_HANDLE_VALUE) return error.CouldNotOpenNullInput;
    return handle;
}

/// Run a test in a new Job Object. The child thread starts only after assignment so its
/// descendants cannot escape the deadline and cleanup between spawn and assignment.
pub fn run(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    cwd: []const u8,
    output: std.fs.Dir,
    timeout_ms: u32,
) !Result {
    return requireResult(observe(allocator, argv, cwd, output, timeout_ms));
}

/// App Execution Aliases are Windows reparse points and are resolved by CreateProcessW.
pub fn runAppExecutionAlias(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    cwd: []const u8,
    output: std.fs.Dir,
    timeout_ms: u32,
) !Result {
    return requireResult(observeWithMode(allocator, argv, cwd, output, timeout_ms, .app_execution_alias, &.{}));
}

/// The Sandbox broker can be started by the CLI and must outlive that command.
pub fn runSandboxStart(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    cwd: []const u8,
    output: std.fs.Dir,
    timeout_ms: u32,
) !Result {
    return requireResult(observeWithMode(allocator, argv, cwd, output, timeout_ms, .sandbox_start, &.{}));
}

fn requireResult(observation: Observation) !Result {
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
) Observation {
    return observeWithMode(allocator, argv, cwd, output, timeout_ms, .canonical, &.{});
}

pub fn observeWithEnv(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    cwd: []const u8,
    output: std.fs.Dir,
    timeout_ms: u32,
    env_overrides: []const EnvOverride,
) Observation {
    return observeWithMode(allocator, argv, cwd, output, timeout_ms, .canonical, env_overrides);
}

const ImagePath = enum { canonical, app_execution_alias, sandbox_start };

fn observeWithMode(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    cwd: []const u8,
    output: std.fs.Dir,
    timeout_ms: u32,
    image_path: ImagePath,
    env_overrides: []const EnvOverride,
) Observation {
    var observation: Observation = .{};
    observation.result = execute(allocator, argv, cwd, output, timeout_ms, image_path, env_overrides, &observation.cleanup_failure) catch |failure| {
        observation.failure = failure;
        return observation;
    };
    return observation;
}

fn cleanupUnassigned(handle: win.HANDLE) !void {
    try win.TerminateProcess(handle, 125);
    try win.WaitForSingleObject(handle, 5000);
}

fn execute(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    cwd: []const u8,
    output: std.fs.Dir,
    timeout_ms: u32,
    image_path: ImagePath,
    env_overrides: []const EnvOverride,
    cleanup_failure: *?anyerror,
) !Result {
    if (argv.len == 0 or timeout_ms == 0 or timeout_ms == win.INFINITE) return error.InvalidProcessArgument;
    const exe = switch (image_path) {
        .canonical => try std.fs.cwd().realpathAlloc(allocator, argv[0]),
        .app_execution_alias, .sandbox_start => if (std.fs.path.isAbsolute(argv[0])) argv[0] else return error.ExpectedAbsoluteAppExecutionAlias,
    };
    defer if (image_path == .canonical) allocator.free(exe);
    if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(exe), ".exe")) return error.ExpectedExecutable;

    var startup = std.mem.zeroes(win.STARTUPINFOW);
    startup.cb = @sizeOf(win.STARTUPINFOW);
    const stdio = try CapturedStdio.open(output, &startup);
    defer stdio.close();

    const job: ?win.HANDLE = if (image_path == .sandbox_start) null else try newKillOnCloseJob();
    defer if (job) |handle| win.CloseHandle(handle);

    var timer = try std.time.Timer.start();
    const info = try spawnSuspended(allocator, exe, argv, cwd, false, win.TRUE, env_overrides, &startup);
    defer win.CloseHandle(info.hThread);
    defer win.CloseHandle(info.hProcess);
    var assigned = false;
    var exited = false;
    var stop_attempted = false;
    defer if (!stop_attempted) {
        const cleanup = if (assigned) stopJob(job.?) else if (!exited) cleanupUnassigned(info.hProcess) else {};
        cleanup catch |failure| {
            cleanup_failure.* = failure;
        };
    };

    if (job) |handle| {
        if (AssignProcessToJobObject(handle, info.hProcess) == 0) return error.CouldNotAssignTestJob;
        assigned = true;
    }
    if (ResumeThread(info.hThread) == std.math.maxInt(u32)) return error.CouldNotResumeTest;
    const timed_out = wait: {
        win.WaitForSingleObject(info.hProcess, timeout_ms) catch |err| {
            if (err == error.WaitTimeOut) break :wait true;
            return err;
        };
        break :wait false;
    };
    exited = !timed_out;
    var exit_code: u32 = 124;
    if (!timed_out and win.kernel32.GetExitCodeProcess(info.hProcess, &exit_code) == 0)
        return error.CouldNotReadTestExitCode;
    stop_attempted = true;
    const cleanup = if (job) |handle| stopJob(handle) else if (timed_out) cleanupUnassigned(info.hProcess) else {};
    cleanup catch |failure| {
        cleanup_failure.* = failure;
    };
    return .{
        .exit_code = exit_code,
        .timed_out = timed_out,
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

test "ManagedChild.start closes stdout cleanly without double-closing when stderr creation fails" {
    const alloc = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const cwd = try temp.dir.realpathAlloc(alloc, ".");
    defer alloc.free(cwd);
    try files.writeNew(temp.dir, "stderr.txt", "existing");
    try std.testing.expectError(
        error.PathAlreadyExists,
        ManagedChild.start(alloc, &.{"synthetic-missing.exe"}, cwd, .{ .output = temp.dir }),
    );
}
