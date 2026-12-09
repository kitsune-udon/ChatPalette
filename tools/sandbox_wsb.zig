//! Windows Sandbox WSB XML configuration, host CLI session lifecycle, and strict 45 s wall-clock cleanup.
const std = @import("std");
const abi = @import("win_abi_core");
const tools_abi = abi.tools;
const files = @import("files.zig");
const process = @import("process.zig");
const sandbox_wait = @import("sandbox_wait.zig");
const guest = @import("sandbox_guest.zig");

const win = std.os.windows;

const LivenessState = sandbox_wait.LivenessState;

const cleanup_budget_ns: u64 = 15 * std.time.ns_per_s;
const cleanup_hard_cap_ns: u64 = 45 * std.time.ns_per_s;
const liveness_probe_timeout_ms: u32 = 3_000;

pub const MappedFolder = struct {
    host_path: []const u8,
    guest_path: []const u8,
    read_only: bool,
};

pub const Mode = enum {
    package,
    browser,

    fn guestCommand(self: Mode) []const u8 {
        return switch (self) {
            .package => "sandbox-package-guest",
            .browser => "sandbox-browser-guest",
        };
    }
};

// ============================================================================
// WSB XML Configuration
// ============================================================================

fn appendXml(out: *std.Io.Writer, value: []const u8) !void {
    for (value) |ch| {
        switch (ch) {
            '&' => try out.writeAll("&amp;"),
            '<' => try out.writeAll("&lt;"),
            '>' => try out.writeAll("&gt;"),
            '"' => try out.writeAll("&quot;"),
            '\'' => try out.writeAll("&apos;"),
            else => try out.writeByte(ch),
        }
    }
}

fn writeMappedFolder(out: *std.Io.Writer, folder: MappedFolder) !void {
    try out.writeAll("    <MappedFolder><HostFolder>");
    try appendXml(out, folder.host_path);
    try out.writeAll("</HostFolder><SandboxFolder>");
    try appendXml(out, folder.guest_path);
    try out.print("</SandboxFolder><ReadOnly>{s}</ReadOnly></MappedFolder>\n", .{
        if (folder.read_only) "true" else "false",
    });
}

fn buildConfig(alloc: std.mem.Allocator, folders: []const MappedFolder, mode: Mode) ![]u8 {
    var builder = std.Io.Writer.Allocating.init(alloc);
    errdefer builder.deinit();
    const out = &builder.writer;
    try out.writeAll(
        \\<Configuration>
        \\  <Networking>Disable</Networking>
        \\  <ClipboardRedirection>Disable</ClipboardRedirection>
        \\  <AudioInput>Disable</AudioInput>
        \\  <VideoInput>Disable</VideoInput>
        \\  <PrinterRedirection>Disable</PrinterRedirection>
        \\  <MappedFolders>
        \\
    );
    for (folders) |folder| {
        try writeMappedFolder(out, folder);
    }
    try out.print("  </MappedFolders>\n  <LogonCommand><Command>{s}\\{s} {s} {s} {s}</Command></LogonCommand>\n</Configuration>\n", .{
        guest.input_guest, guest.tool_name, mode.guestCommand(), guest.input_guest, guest.output_guest,
    });
    return builder.toOwnedSlice();
}

fn writeConfig(alloc: std.mem.Allocator, config_path: []const u8, folders: []const MappedFolder, mode: Mode) !void {
    const xml = try buildConfig(alloc, folders, mode);
    defer alloc.free(xml);
    try files.writeNew(std.fs.cwd(), config_path, xml);
}

// ============================================================================
// Host Session Lifecycle, Layout, Preflight, and Strict 45 s Wall-Clock Cleanup
// ============================================================================

pub const Layout = struct {
    root: []const u8,
    input: []const u8,
    evidence: []const u8,
    configuration: []const u8,

    pub fn create(alloc: std.mem.Allocator, output: []const u8) !Layout {
        try std.fs.cwd().makeDir(output);
        errdefer std.fs.cwd().deleteTree(output) catch {};
        const absolute = try std.fs.cwd().realpathAlloc(alloc, output);
        const input_path = try std.fs.path.join(alloc, &.{ absolute, "input" });
        const evidence = try std.fs.path.join(alloc, &.{ absolute, "results" });
        try std.fs.cwd().makeDir(input_path);
        try std.fs.cwd().makeDir(evidence);
        return .{
            .root = absolute,
            .input = input_path,
            .evidence = evidence,
            .configuration = try std.fs.path.join(alloc, &.{ absolute, "tests.wsb" }),
        };
    }

    pub fn configure(self: Layout, alloc: std.mem.Allocator, mode: Mode) !void {
        try self.configureWithExtraFolders(alloc, &.{}, mode);
    }

    pub fn configureWithExtraFolders(self: Layout, alloc: std.mem.Allocator, extra_folders: []const MappedFolder, mode: Mode) !void {
        var folders: std.ArrayList(MappedFolder) = .empty;
        defer folders.deinit(alloc);
        try folders.ensureTotalCapacity(alloc, 2 + extra_folders.len);
        folders.appendAssumeCapacity(.{ .host_path = self.input, .guest_path = guest.input_guest, .read_only = true });
        folders.appendAssumeCapacity(.{ .host_path = self.evidence, .guest_path = guest.output_guest, .read_only = false });
        folders.appendSliceAssumeCapacity(extra_folders);
        try writeConfig(alloc, self.configuration, folders.items, mode);
    }
};

fn acquireHostMutex() !win.HANDLE {
    const name = std.unicode.utf8ToUtf16LeStringLiteral("Local\\ChatPaletteSandboxRunner");
    const handle = abi.CreateMutexW(null, abi.TRUE, name) orelse return error.SandboxMutexUnavailable;
    if (win.GetLastError() == .ALREADY_EXISTS) {
        win.CloseHandle(@ptrCast(handle));
        return error.SandboxRunnerAlreadyActive;
    }
    return @ptrCast(handle);
}

const SandboxProcess = enum { launcher, client, vm };

fn sandboxProcess(executable: []const u16) ?SandboxProcess {
    // The server also runs when the session list is empty.
    inline for (.{
        .{ "WindowsSandbox.exe", SandboxProcess.launcher },
        .{ "WindowsSandboxRemoteSession.exe", SandboxProcess.client },
        .{ "WindowsSandboxClient.exe", SandboxProcess.client },
        .{ "vmmemWindowsSandbox", SandboxProcess.vm },
        .{ "vmmemWindowsSandbox.exe", SandboxProcess.vm },
    }) |entry| {
        if (win.eqlIgnoreCaseWTF16(executable, std.unicode.utf8ToUtf16LeStringLiteral(entry[0]))) return entry[1];
    }
    return null;
}

fn runningSandboxPid() !?u32 {
    const snapshot = tools_abi.CreateToolhelp32Snapshot(tools_abi.TH32CS_SNAPPROCESS, 0);
    if (snapshot == null or snapshot == abi.INVALID_HANDLE_VALUE) return error.CouldNotEnumerateSandboxSessions;
    defer _ = abi.CloseHandle(snapshot);
    var entry = std.mem.zeroes(tools_abi.PROCESSENTRY32W);
    entry.dwSize = @sizeOf(tools_abi.PROCESSENTRY32W);
    var available = tools_abi.Process32FirstW(snapshot, &entry);
    while (available != 0) : (available = tools_abi.Process32NextW(snapshot, &entry)) {
        const length = std.mem.indexOfScalar(u16, &entry.szExeFile, 0) orelse entry.szExeFile.len;
        if (sandboxProcess(entry.szExeFile[0..length]) != null) return entry.th32ProcessID;
    }
    if (abi.GetLastError() != tools_abi.ERROR_NO_MORE_FILES) return error.CouldNotEnumerateSandboxSessions;
    return null;
}

fn canStartSandbox() !void {
    if (try runningSandboxPid()) |pid| {
        std.debug.print("Windows Sandbox セッション使用中 PID {d}。セッションの終了後に再試行してください。\n", .{pid});
        return error.SandboxSessionAlreadyActive;
    }
}

const SessionEntry = struct { Id: []const u8 };

fn readSessionList(alloc: std.mem.Allocator, json: []const u8) ![]const SessionEntry {
    const listing = std.json.parseFromSliceLeaky(struct { WindowsSandboxEnvironments: []const SessionEntry }, alloc, json, .{
        .ignore_unknown_fields = true,
    }) catch |err| {
        std.debug.print("Windows Sandbox のセッション一覧を解釈できません。{s}\n", .{@errorName(err)});
        return error.InvalidSandboxSessionList;
    };
    return listing.WindowsSandboxEnvironments;
}

fn requireEmptySessionList(sessions: []const SessionEntry) !void {
    if (sessions.len != 0) {
        std.debug.print("Windows Sandbox セッション使用中です。`wsb list` で確認し、試験の前に使用中のセッションを終了してください。\n", .{});
        return error.SandboxSessionAlreadyActive;
    }
}

fn newSessionId(alloc: std.mem.Allocator) ![]const u8 {
    var bytes: [16]u8 = undefined;
    std.crypto.random.bytes(&bytes);
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const text = std.fmt.bytesToHex(bytes, .lower);
    return std.fmt.allocPrint(alloc, "{s}-{s}-{s}-{s}-{s}", .{ text[0..8], text[8..12], text[12..16], text[16..20], text[20..] });
}

fn confirmStartedSession(alloc: std.mem.Allocator, requested: []const u8, json: []const u8) !void {
    const reported = std.json.parseFromSliceLeaky(SessionEntry, alloc, json, .{ .ignore_unknown_fields = true }) catch
        return error.InvalidSandboxSessionStartReply;
    if (!std.ascii.eqlIgnoreCase(reported.Id, requested)) return error.SandboxSessionOwnershipUnverified;
}

fn sessionPresent(sessions: []const SessionEntry, id: []const u8) bool {
    for (sessions) |session| if (std.ascii.eqlIgnoreCase(session.Id, id)) return true;
    return false;
}

const Cleanup = struct {
    status: enum { stopped, already_closed, failed },
    session_id: ?[]const u8 = null,
    failure: ?[]const u8 = null,
};

fn remainingCleanupBudgetMs(budget: *std.time.Timer, cap_ms: u32) ?u32 {
    const elapsed = budget.read();
    if (elapsed >= cleanup_hard_cap_ns) return null;
    const left_ms = (cleanup_hard_cap_ns - elapsed) / std.time.ns_per_ms;
    const bounded: u32 = @intCast(@min(left_ms, @as(u64, cap_ms)));
    return if (bounded == 0) null else bounded;
}

const SandboxCli = struct {
    alias: []const u8,
    layout: Layout,

    fn executable(alloc: std.mem.Allocator) !?[]const u8 {
        const local = std.process.getEnvVarOwned(alloc, "LOCALAPPDATA") catch |err| switch (err) {
            error.EnvironmentVariableNotFound => return null,
            else => return err,
        };
        const alias = try std.fs.path.join(alloc, &.{ local, "Microsoft", "WindowsApps", "wsb.exe" });
        _ = win.GetFileAttributes(alias) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        return alias;
    }

    fn evidence(self: SandboxCli, alloc: std.mem.Allocator, step: []const u8) !std.fs.Dir {
        const path = try std.fs.path.join(alloc, &.{ self.layout.root, step });
        try std.fs.cwd().makeDir(path);
        return std.fs.cwd().openDir(path, .{ .no_follow = true });
    }

    fn list(self: SandboxCli, alloc: std.mem.Allocator, step: []const u8) ![]const SessionEntry {
        return self.listWithTimeout(alloc, step, 10_000);
    }

    fn listWithTimeout(self: SandboxCli, alloc: std.mem.Allocator, step: []const u8, timeout_ms: u32) ![]const SessionEntry {
        var logs = try self.evidence(alloc, step);
        defer logs.close();
        const result = try process.run(alloc, &.{ self.alias, "list", "--raw" }, self.layout.root, logs, timeout_ms, .app_execution_alias);
        if (!result.passed()) return error.SandboxSessionListFailed;
        return readSessionList(alloc, try logs.readFileAlloc(alloc, "stdout.txt", 64 * 1024));
    }

    fn start(self: SandboxCli, alloc: std.mem.Allocator, id: []const u8) !void {
        const xml = try std.fs.cwd().readFileAlloc(alloc, self.layout.configuration, 64 * 1024);
        var logs = try self.evidence(alloc, "session-start");
        defer logs.close();
        const request = try std.json.Stringify.valueAlloc(alloc, SessionEntry{ .Id = id }, .{});
        try files.writeNew(logs, "request.json", request);
        const result = try process.run(alloc, &.{ self.alias, "start", "--id", id, "--config", xml, "--raw" }, self.layout.root, logs, 60_000, .sandbox_start);
        if (!result.passed()) return error.SandboxSessionStartFailed;
        const json = try logs.readFileAlloc(alloc, "stdout.txt", 64 * 1024);
        try confirmStartedSession(alloc, id, json);
    }

    fn writeListEvidence(self: SandboxCli, alloc: std.mem.Allocator, step: []const u8, stdout_bytes: []const u8) !void {
        var logs = try self.evidence(alloc, step);
        defer logs.close();
        try files.writeNew(logs, "stdout.txt", stdout_bytes);
        try files.writeNew(logs, "stderr.txt", "");
    }

    /// Probes whether this specific session `id` is still active via bounded `wsb list --raw`,
    /// optionally returning the captured raw stdout in `captured_stdout` so callers can reuse it
    /// as evidence without spawning a redundant `wsb list`.
    fn probeSessionLivenessWithStdout(
        self: SandboxCli,
        base_alloc: std.mem.Allocator,
        id: []const u8,
        timeout_ms: u32,
        out_alloc: ?std.mem.Allocator,
        captured_stdout: ?*?[]const u8,
    ) LivenessState {
        var scratch = std.heap.ArenaAllocator.init(base_alloc);
        defer scratch.deinit();
        const alloc = scratch.allocator();
        const stdout = process.captureStdout(
            alloc,
            &.{ self.alias, "list", "--raw" },
            self.layout.root,
            timeout_ms,
            64 * 1024,
        ) catch {
            const pid = runningSandboxPid() catch return .unknown;
            return if (pid == null) .gone else .unknown;
        };
        const sessions = readSessionList(alloc, stdout) catch return .unknown;
        if (!sessionPresent(sessions, id)) {
            if (out_alloc) |oa| {
                if (captured_stdout) |dst| {
                    dst.* = oa.dupe(u8, stdout) catch null;
                }
            }
            return .gone;
        }
        return .alive;
    }

    fn probeSessionLiveness(self: SandboxCli, base_alloc: std.mem.Allocator, id: []const u8, timeout_ms: u32) LivenessState {
        return self.probeSessionLivenessWithStdout(base_alloc, id, timeout_ms, null, null);
    }

    /// Unified bounded cleanup enforcing a strict 45 s wall-clock hard cap across EVERY
    /// `wsb list`, `wsb stop`, connector stop, disappearance poll, and `waitForSandboxExit`.
    /// Even if `connector.stop()` fails, disappearance polling and `waitForSandboxExit` still execute.
    fn cleanup(self: SandboxCli, base_alloc: std.mem.Allocator, alloc: std.mem.Allocator, id: []const u8, connector: ?process.Child) !Cleanup {
        var connector_stopped = false;
        defer if (!connector_stopped) {
            if (connector) |child| child.stop() catch {};
        };
        var budget = try std.time.Timer.start();

        const pre_list_ms = remainingCleanupBudgetMs(&budget, 10_000) orelse return error.SandboxSessionCleanupTimedOut;
        const sessions = self.listWithTimeout(alloc, "session-before-cleanup", pre_list_ms) catch |list_err| {
            // Even when `wsb list` fails transiently, attempt best-effort `wsb stop --id <id>`
            // within the remaining hard-cap budget so a live Sandbox VM is never orphaned.
            if (remainingCleanupBudgetMs(&budget, 20_000)) |stop_ms| {
                if (self.evidence(alloc, "session-stop-fallback")) |logs_val| {
                    var logs = logs_val;
                    defer logs.close();
                    _ = process.run(alloc, &.{ self.alias, "stop", "--id", id, "--raw" }, self.layout.root, logs, stop_ms, .app_execution_alias) catch {};
                } else |_| {}
            }
            if (connector) |child| {
                connector_stopped = true;
                child.stop() catch {};
            }
            waitForSandboxExit(&budget) catch {};
            return list_err;
        };
        const active = sessionPresent(sessions, id);
        var stop_err: ?anyerror = null;
        if (active) {
            const stop_names = [_][]const u8{ "session-stop", "session-stop-2", "session-stop-3" };
            for (stop_names, 0..) |step_name, attempt| {
                const stop_ms = remainingCleanupBudgetMs(&budget, 20_000) orelse {
                    stop_err = error.SandboxSessionStopFailed;
                    break;
                };
                var logs = self.evidence(alloc, step_name) catch |err| {
                    stop_err = err;
                    break;
                };
                defer logs.close();
                const result = process.run(alloc, &.{ self.alias, "stop", "--id", id, "--raw" }, self.layout.root, logs, stop_ms, .app_execution_alias) catch |err| {
                    stop_err = err;
                    break;
                };
                if (result.passed()) break;
                if (attempt + 1 == stop_names.len) {
                    stop_err = error.SandboxSessionStopFailed;
                    break;
                }
                if (remainingCleanupBudgetMs(&budget, 500)) |delay_ms| {
                    std.Thread.sleep(@as(u64, delay_ms) * std.time.ns_per_ms);
                } else {
                    stop_err = error.SandboxSessionStopFailed;
                    break;
                }
            }
        }
        var connector_err: ?anyerror = null;
        if (connector) |child| {
            connector_stopped = true;
            child.stop() catch |err| {
                connector_err = err;
            };
        }
        if (stop_err) |err| {
            waitForSandboxExit(&budget) catch {};
            return err;
        }
        var gone_stdout: ?[]const u8 = null;
        const disappear_deadline = @min(cleanup_hard_cap_ns, @max(cleanup_budget_ns, budget.read() + 10 * std.time.ns_per_s));
        while (budget.read() < disappear_deadline) {
            const probe_ms = remainingCleanupBudgetMs(&budget, liveness_probe_timeout_ms) orelse break;
            if (self.probeSessionLivenessWithStdout(base_alloc, id, probe_ms, alloc, &gone_stdout) == .gone) break;
            const sleep_ms = remainingCleanupBudgetMs(&budget, 250) orelse break;
            std.Thread.sleep(@as(u64, sleep_ms) * std.time.ns_per_ms);
        }
        const remaining = if (gone_stdout) |captured| blk: {
            try self.writeListEvidence(alloc, "session-after-cleanup", captured);
            break :blk try readSessionList(alloc, captured);
        } else blk: {
            const post_list_ms = remainingCleanupBudgetMs(&budget, 5_000) orelse return connector_err orelse error.SandboxSessionStillPresent;
            break :blk try self.listWithTimeout(alloc, "session-after-cleanup", post_list_ms);
        };
        if (sessionPresent(remaining, id)) return connector_err orelse error.SandboxSessionStillPresent;
        if (remaining.len == 0) try waitForSandboxExit(&budget);
        if (connector_err) |err| return err;
        return .{ .status = if (active) .stopped else .already_closed, .session_id = id };
    }
};

fn waitForSandboxExit(budget: *std.time.Timer) !void {
    const deadline = @min(cleanup_hard_cap_ns, @max(cleanup_budget_ns, budget.read() + 5 * std.time.ns_per_s));
    while (try runningSandboxPid() != null) {
        if (budget.read() >= deadline) return error.SandboxSessionStillPresent;
        const sleep_ms = remainingCleanupBudgetMs(budget, 100) orelse return error.SandboxSessionStillPresent;
        std.Thread.sleep(@as(u64, sleep_ms) * std.time.ns_per_ms);
    }
}

fn finishSession(
    base_alloc: std.mem.Allocator,
    alloc: std.mem.Allocator,
    root: []const u8,
    cli: SandboxCli,
    session_id: []const u8,
    connector: ?process.Child,
    guest_passed: bool,
    host_failure: ?anyerror,
) !void {
    var cleanup_failure: ?anyerror = null;
    const cleanup: Cleanup = cli.cleanup(base_alloc, alloc, session_id, connector) catch |err| failed: {
        cleanup_failure = err;
        std.debug.print("Windows Sandbox の自動終了を確認できません。{s}。結果フォルダー {s}\n", .{ @errorName(err), root });
        break :failed .{ .status = .failed, .session_id = session_id, .failure = @errorName(err) };
    };
    writeCleanupReceipt(alloc, root, cleanup, guest_passed, host_failure) catch |err| {
        std.debug.print("Windows Sandbox の終了記録を書き込めません。{s}。結果フォルダー {s}\n", .{ @errorName(err), root });
        if (host_failure == null and guest_passed) return cleanup_failure orelse err;
    };
    if (cleanup_failure) |err| {
        if (!guest_passed or host_failure != null) {
            std.debug.print("警告: 実行失敗に加えて Windows Sandbox セッションの自動終了にも失敗しました ({s})。`wsb list` で孤立セッションを確認してください。\n", .{@errorName(err)});
        }
        if (host_failure == null) return err;
    }
}

fn writeCleanupReceipt(alloc: std.mem.Allocator, root: []const u8, cleanup: Cleanup, guest_passed: bool, host_failure: ?anyerror) !void {
    const path = try std.fs.path.join(alloc, &.{ root, "session-cleanup.json" });
    const receipt = try std.json.Stringify.valueAlloc(alloc, .{
        .status = cleanup.status,
        .session_id = cleanup.session_id,
        .failure = cleanup.failure,
        .guest_passed = guest_passed,
        .host_failure = if (host_failure) |err| @errorName(err) else null,
    }, .{ .whitespace = .indent_2 });
    try files.writeNew(std.fs.cwd(), path, receipt);
}

pub const Host = struct {
    prepare_only: bool = true,
    mutex: ?win.HANDLE = null,
    cli_alias: ?[]const u8 = null,
    preflight_stdout: ?[]const u8 = null,

    pub fn open(alloc: std.mem.Allocator, prepare_only: bool) !Host {
        if (prepare_only) return .{};
        const windows = try std.process.getEnvVarOwned(alloc, "SystemRoot");
        const launcher = try std.fs.path.join(alloc, &.{ windows, "System32", "WindowsSandbox.exe" });
        const mutex = try acquireHostMutex();
        var self: Host = .{ .prepare_only = false, .mutex = mutex };
        errdefer self.close();
        std.fs.cwd().access(launcher, .{}) catch return error.WindowsSandboxUnavailable;
        self.cli_alias = (try SandboxCli.executable(alloc)) orelse return error.SandboxSessionControllerRequired;
        // Preflight before callers create output directories or stage files so session conflicts
        // fail immediately without leaving stray output directories behind.
        try canStartSandbox();
        const cwd_path = try std.process.getCwdAlloc(alloc);
        const preflight_stdout = process.captureStdout(
            alloc,
            &.{ self.cli_alias.?, "list", "--raw" },
            cwd_path,
            10_000,
            64 * 1024,
        ) catch return error.SandboxSessionListFailed;
        try requireEmptySessionList(try readSessionList(alloc, preflight_stdout));
        self.preflight_stdout = preflight_stdout;
        return self;
    }

    pub fn close(self: Host) void {
        if (self.mutex) |host_lock| {
            _ = abi.ReleaseMutex(host_lock);
            win.CloseHandle(host_lock);
        }
    }

    pub fn run(
        self: Host,
        comptime Report: type,
        base_alloc: std.mem.Allocator,
        alloc: std.mem.Allocator,
        layout: Layout,
        guest_timeout_ms: u32,
    ) !?Report {
        if (self.prepare_only) return null;
        const cli: SandboxCli = .{
            .alias = self.cli_alias orelse return error.SandboxSessionControllerRequired,
            .layout = layout,
        };
        if (self.preflight_stdout) |captured| {
            try cli.writeListEvidence(alloc, "session-preflight", captured);
        } else {
            try requireEmptySessionList(try cli.list(alloc, "session-preflight"));
        }
        try canStartSandbox();
        const session_id = try newSessionId(alloc);
        const argv: []const []const u8 = &.{ cli.alias, "connect", "--id", session_id, "--raw" };
        var connector: ?process.Child = null;
        defer if (connector) |child| child.close();
        const observation: anyerror!Report = watch_guest: {
            cli.start(alloc, session_id) catch |err| break :watch_guest err;
            break :watch_guest connectAndObserve(Report, base_alloc, alloc, layout, cli, argv, session_id, &connector, guest_timeout_ms);
        };
        var host_failure: ?anyerror = null;
        const report: ?Report = observation catch |err| no_report: {
            host_failure = err;
            break :no_report null;
        };
        const guest_passed = if (report) |value| value.passed else false;
        try finishSession(base_alloc, alloc, layout.root, cli, session_id, connector, guest_passed, host_failure);
        if (host_failure) |err| return err;
        return report;
    }
};

fn connectAndObserve(
    comptime Report: type,
    base_alloc: std.mem.Allocator,
    alloc: std.mem.Allocator,
    layout: Layout,
    cli: SandboxCli,
    argv: []const []const u8,
    session_id: []const u8,
    connector: *?process.Child,
    guest_timeout_ms: u32,
) !Report {
    connector.* = try process.Child.start(alloc, argv, .{
        .stdio = .null_dev,
        .assign_err = error.CouldNotAssignSandboxConnector,
        .resume_err = error.CouldNotResumeSandboxConnector,
    });
    const handle = connector.*.?.handle;
    const launcher_info = try std.json.Stringify.valueAlloc(alloc, .{
        .pid = abi.GetProcessId(@ptrCast(handle)),
        .config = layout.configuration,
        .session_id = session_id,
    }, .{ .whitespace = .indent_2 });
    const launcher_info_path = try std.fs.path.join(alloc, &.{ layout.root, "launcher.json" });
    try files.writeNew(std.fs.cwd(), launcher_info_path, launcher_info);

    const ProbeCtx = struct {
        base_alloc: std.mem.Allocator,
        cli: SandboxCli,
        session_id: []const u8,
        fn check(raw: *const anyopaque) sandbox_wait.LivenessState {
            const self: *const @This() = @ptrCast(@alignCast(raw));
            return self.cli.probeSessionLiveness(self.base_alloc, self.session_id, liveness_probe_timeout_ms);
        }
    };
    const probe_ctx: ProbeCtx = .{ .base_alloc = base_alloc, .cli = cli, .session_id = session_id };
    return sandbox_wait.waitForGuest(
        Report,
        base_alloc,
        alloc,
        layout.evidence,
        handle,
        180_000 + guest_timeout_ms,
        &probe_ctx,
        ProbeCtx.check,
    );
}

test "WSB config escapes special XML characters and invokes Zig guest without PowerShell" {
    const t = std.testing;
    const xml = try buildConfig(t.allocator, &.{
        .{ .host_path = "C:\\in&1\"a", .guest_path = guest.input_guest, .read_only = true },
        .{ .host_path = "C:\\out<2>'b", .guest_path = guest.output_guest, .read_only = false },
        .{ .host_path = "C:\\Program Files\\BraveSoftware\\Brave-Browser\\Application", .guest_path = guest.browser_guest, .read_only = true },
    }, .browser);
    defer t.allocator.free(xml);
    try t.expect(std.mem.indexOf(u8, xml, "C:\\in&amp;1&quot;a") != null);
    try t.expect(std.mem.indexOf(u8, xml, "C:\\out&lt;2&gt;&apos;b") != null);
    try t.expect(std.mem.indexOf(u8, xml, "<Networking>Disable</Networking>") != null);
    try t.expect(std.mem.indexOf(u8, xml, "<SandboxFolder>C:\\ChatPaletteBrowser</SandboxFolder><ReadOnly>true</ReadOnly>") != null);
    try t.expect(std.mem.indexOf(u8, xml, "ChatPaletteTools.exe sandbox-browser-guest C:\\ChatPaletteInput C:\\ChatPaletteEvidence") != null);
    try t.expect(std.ascii.indexOfIgnoreCase(xml, "powershell") == null);
    try t.expect(std.ascii.indexOfIgnoreCase(xml, "pwsh") == null);

    const package_xml = try buildConfig(t.allocator, &.{
        .{ .host_path = "C:\\in", .guest_path = guest.input_guest, .read_only = true },
        .{ .host_path = "C:\\out", .guest_path = guest.output_guest, .read_only = false },
    }, .package);
    defer t.allocator.free(package_xml);
    try t.expect(std.mem.indexOf(u8, package_xml, "ChatPaletteTools.exe sandbox-package-guest C:\\ChatPaletteInput C:\\ChatPaletteEvidence</Command>") != null);
    try t.expect(std.ascii.indexOfIgnoreCase(package_xml, "powershell") == null);
}

test "Sandbox preflight detects an existing VM after the client closes" {
    try std.testing.expectEqual(SandboxProcess.vm, sandboxProcess(std.unicode.utf8ToUtf16LeStringLiteral("vmmemWindowsSandbox")));
    try std.testing.expectEqual(SandboxProcess.client, sandboxProcess(std.unicode.utf8ToUtf16LeStringLiteral("windowssandboxremotesession.exe")));
    try std.testing.expect(sandboxProcess(std.unicode.utf8ToUtf16LeStringLiteral("WindowsSandboxServer.exe")) == null);
    try std.testing.expect(sandboxProcess(std.unicode.utf8ToUtf16LeStringLiteral("vmmemWSL")) == null);
}

test "Sandbox preflight checks the CLI list even when the session has no client" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try requireEmptySessionList(try readSessionList(alloc, "{\"WindowsSandboxEnvironments\":[]}"));
    try std.testing.expectError(error.SandboxSessionAlreadyActive, requireEmptySessionList(try readSessionList(alloc, "{\"WindowsSandboxEnvironments\":[{\"Id\":\"b6f4e20a-5b3c-40ea-9b33-5fa68f169706\"}]}")));
    try std.testing.expectError(error.InvalidSandboxSessionList, readSessionList(alloc, "{}"));
}

test "Sandbox start requires the ID that was assigned before launch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const id = try newSessionId(alloc);
    try std.testing.expectEqual(@as(usize, 36), id.len);
    try std.testing.expectEqual(@as(u8, '4'), id[14]);
    const reply = try std.json.Stringify.valueAlloc(alloc, SessionEntry{ .Id = id }, .{});
    try confirmStartedSession(alloc, id, reply);
    try std.testing.expectError(error.InvalidSandboxSessionStartReply, confirmStartedSession(alloc, id, "{}"));
    try std.testing.expectError(error.SandboxSessionOwnershipUnverified, confirmStartedSession(alloc, id, "{\"Id\":\"b6f4e20a-5b3c-40ea-9b33-5fa68f169706\"}"));
}

test "Sandbox cleanup finds only the assigned ID among the listed sessions" {
    const owned = "b6f4e20a-5b3c-40ea-9b33-5fa68f169706";
    const other: SessionEntry = .{ .Id = "7312362a-bb59-4581-9b7b-9a48e2520cf7" };
    try std.testing.expect(!sessionPresent(&.{other}, owned));
    try std.testing.expect(sessionPresent(&.{ other, .{ .Id = "B6f4e20a-5b3c-40ea-9b33-5fa68f169706" } }, owned));
}
