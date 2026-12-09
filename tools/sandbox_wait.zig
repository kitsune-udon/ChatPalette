//! Windows Sandbox guest observation, log tailing, and wait loop.
//! Preserves valid `result.json` even if log tailing fails, retries transient 9P JSON reads,
//! latches launcher exit once via `LauncherState`, and checks `result.json` before reporting any exit error.
const std = @import("std");
const abi = @import("win_abi_core");
const files = @import("files.zig");
const win = std.os.windows;

pub const LivenessState = enum { alive, gone, unknown };
pub const LivenessProbe = *const fn (ctx: *const anyopaque) LivenessState;

const launcher_exit_grace_ns: u64 = 5 * std.time.ns_per_s;
const liveness_poll_interval_ns: u64 = 1 * std.time.ns_per_s;
const max_unknown_liveness_streak: u32 = 15;

const LauncherState = union(enum) {
    running,
    exited_grace: u64,
};

pub const Tail = struct {
    inode: ?std.fs.File.INode = null,
    scanned: u64 = 0,
    emitted: u64 = 0,

    pub fn update(
        self: *Tail,
        root: std.fs.Dir,
        file_name: []const u8,
        writer: *std.Io.Writer,
        complete: bool,
    ) !void {
        const policy: files.RetryPolicy = if (complete) .{ .max_attempts = 80, .delay_ms = 25 } else .immediate;
        return self.updateWithPolicy(root, file_name, writer, complete, policy);
    }

    pub fn updateWithPolicy(
        self: *Tail,
        root: std.fs.Dir,
        file_name: []const u8,
        writer: *std.Io.Writer,
        complete: bool,
        policy: files.RetryPolicy,
    ) !void {
        const log = open_log: {
            const max_attempts: usize = @max(@as(usize, 1), if (complete) policy.max_attempts else 1);
            var attempt: usize = 0;
            while (true) : (attempt += 1) {
                break :open_log root.openFile(file_name, .{}) catch |err| switch (err) {
                    error.FileNotFound => {
                        if (self.inode != null) return error.SandboxLogReplaced;
                        return;
                    },
                    error.SharingViolation, error.AccessDenied => {
                        // On Windows, opening a directory via openFile returns AccessDenied/IsDir;
                        // detect non-file paths immediately instead of sleeping through retry attempts.
                        if (err == error.AccessDenied) {
                            if (root.statFile(file_name)) |st| {
                                if (st.kind != .file) return error.IsDir;
                            } else |stat_err| {
                                if (stat_err == error.IsDir) return error.IsDir;
                            }
                        }
                        if (!complete) return;
                        if (attempt + 1 < max_attempts) {
                            if (policy.delay_ms != 0) std.Thread.sleep(@as(u64, policy.delay_ms) * std.time.ns_per_ms);
                            continue;
                        }
                        return err;
                    },
                    else => return err,
                };
            }
        };
        defer log.close();
        const snapshot = try log.stat();
        if (snapshot.kind != .file) return error.SandboxLogIsNotAFile;
        if (self.inode) |existing| {
            if (existing != snapshot.inode) return error.SandboxLogReplaced;
        } else {
            self.inode = snapshot.inode;
        }
        if (snapshot.size < self.scanned) return error.SandboxLogTruncated;

        var buffer: [8192]u8 = undefined;
        // Emit complete lines in one pass when no prior partial fragment is buffered on disk.
        var end = self.emitted;
        while (self.scanned < snapshot.size) {
            const length: usize = @intCast(@min(buffer.len, snapshot.size - self.scanned));
            const n = try log.pread(buffer[0..length], self.scanned);
            if (n == 0) return error.SandboxLogTruncated;
            const chunk = buffer[0..n];
            const chunk_start = self.scanned;
            self.scanned += n;
            if (complete and self.emitted == chunk_start) {
                try writer.writeAll(chunk);
                self.emitted = self.scanned;
                end = self.scanned;
                continue;
            }
            if (std.mem.lastIndexOfScalar(u8, chunk, '\n')) |newline| {
                const line_end = chunk_start + newline + 1;
                if (self.emitted == chunk_start) {
                    try writer.writeAll(chunk[0 .. newline + 1]);
                    self.emitted = line_end;
                }
                end = line_end;
            }
        }
        if (complete) end = self.scanned;
        while (self.emitted < end) {
            const length: usize = @intCast(@min(buffer.len, end - self.emitted));
            const n = try log.pread(buffer[0..length], self.emitted);
            if (n == 0) return error.SandboxLogTruncated;
            try writer.writeAll(buffer[0..n]);
            self.emitted += n;
        }
        try writer.flush();
    }
};

const GuestLogs = struct {
    results: std.fs.Dir,
    stdout_buf: [4096]u8 = undefined,
    stderr_buf: [4096]u8 = undefined,
    stdout: std.fs.File.Writer = undefined,
    stderr: std.fs.File.Writer = undefined,
    stdout_tail: Tail = .{},
    stderr_tail: Tail = .{},

    fn initInPlace(self: *GuestLogs, results: std.fs.Dir) void {
        self.results = results;
        self.stdout = std.fs.File.stdout().writerStreaming(&self.stdout_buf);
        self.stderr = std.fs.File.stderr().writerStreaming(&self.stderr_buf);
    }

    fn flush(self: *GuestLogs, final_flush: bool) void {
        // Log-tail failures on 9P must NEVER discard a valid `result.json`.
        self.stdout_tail.update(self.results, "stdout.txt", &self.stdout.interface, final_flush) catch |err| {
            std.debug.print("警告: Sandbox stdout ログ追従エラー ({s})\n", .{@errorName(err)});
        };
        self.stderr_tail.update(self.results, "stderr.txt", &self.stderr.interface, final_flush) catch |err| {
            std.debug.print("警告: Sandbox stderr ログ追従エラー ({s})\n", .{@errorName(err)});
        };
    }

    fn checkLateResult(
        self: *GuestLogs,
        comptime Report: type,
        scratch_alloc: std.mem.Allocator,
        result_alloc: std.mem.Allocator,
        last_parse_error: *?anyerror,
    ) !?Report {
        switch (tryReadResult(Report, scratch_alloc, result_alloc, self.results, last_parse_error, null)) {
            .ready => |report| {
                self.flush(true);
                return report;
            },
            .fatal => |err| return err,
            .pending => return null,
        }
    }
};

pub fn waitForGuest(
    comptime Report: type,
    scratch_alloc: std.mem.Allocator,
    result_alloc: std.mem.Allocator,
    evidence: []const u8,
    launcher: ?win.HANDLE,
    deadline_ms: u32,
    liveness_ctx: ?*const anyopaque,
    liveness_probe: ?LivenessProbe,
) !Report {
    if (deadline_ms == 0 or deadline_ms == win.INFINITE) return error.InvalidSandboxWait;
    var results = try std.fs.cwd().openDir(evidence, .{ .no_follow = true });
    defer results.close();
    var logs: GuestLogs = .{ .results = results };
    logs.initInPlace(results);
    var timer = try std.time.Timer.start();
    const deadline = @as(u64, deadline_ms) * std.time.ns_per_ms;

    var launcher_state: LauncherState = .running;
    var last_liveness_check: u64 = 0;
    var unknown_streak: u32 = 0;
    var retry_state: ReadRetryState = .{};
    var last_parse_error: ?anyerror = null;

    while (true) {
        const read_status = tryReadResult(Report, scratch_alloc, result_alloc, results, &last_parse_error, &retry_state);
        logs.flush(read_status != .pending);
        switch (read_status) {
            .ready => |report| return report,
            .fatal => |err| {
                std.debug.print("Windows Sandbox の result.json スキーマ解釈に失敗しました ({s})。結果フォルダー {s}\n", .{ @errorName(err), evidence });
                return err;
            },
            .pending => {},
        }

        const elapsed = timer.read();
        if (launcher) |handle| {
            switch (launcher_state) {
                .running => {
                    switch (abi.WaitForSingleObject(@ptrCast(handle), 0)) {
                        abi.WAIT_TIMEOUT => {},
                        abi.WAIT_OBJECT_0 => {
                            var launcher_exit: u32 = undefined;
                            if (abi.GetExitCodeProcess(@ptrCast(handle), &launcher_exit) == 0) {
                                return error.SandboxLauncherStatusUnavailable;
                            }
                            if (launcher_exit == 0) {
                                launcher_state = .{ .exited_grace = elapsed };
                            } else {
                                // Latch non-zero connector exit ONCE: if the VM itself is still alive (or unknown),
                                // transition to `.exited_grace` and avoid 100ms probe spam or dropping late `result.json`.
                                const state: LivenessState = if (liveness_probe) |probe|
                                    if (liveness_ctx) |ctx| probe(ctx) else .gone
                                else
                                    .gone;
                                const post_probe_elapsed = timer.read();
                                switch (state) {
                                    .alive, .unknown => {
                                        std.debug.print("警告: Windows Sandbox 接続クライアント終了 (0x{x})、VM 生存のため継続待機します\n", .{launcher_exit});
                                        launcher_state = .{ .exited_grace = post_probe_elapsed };
                                        last_liveness_check = post_probe_elapsed;
                                        if (state == .unknown) unknown_streak = 1;
                                    },
                                    .gone => {
                                        if (try logs.checkLateResult(Report, scratch_alloc, result_alloc, &last_parse_error)) |late| return late;
                                        std.debug.print("Windows Sandbox 起動結果 0x{x}\n", .{launcher_exit});
                                        return error.SandboxLaunchFailed;
                                    },
                                }
                            }
                        },
                        else => return error.SandboxLauncherStatusUnavailable,
                    }
                },
                .exited_grace => |exited_at| {
                    if (elapsed -| exited_at >= launcher_exit_grace_ns and
                        elapsed -| last_liveness_check >= liveness_poll_interval_ns)
                    {
                        if (liveness_probe) |probe| {
                            const state: LivenessState = if (liveness_ctx) |ctx| probe(ctx) else .gone;
                            last_liveness_check = timer.read();
                            switch (state) {
                                .alive => unknown_streak = 0,
                                .gone => {
                                    // Always check `result.json` one last time before declaring guest dead.
                                    if (try logs.checkLateResult(Report, scratch_alloc, result_alloc, &last_parse_error)) |late| return late;
                                    std.debug.print("Windows Sandbox セッションが結果を出力せずに終了しました。結果フォルダー {s}\n", .{evidence});
                                    return error.SandboxGuestExitedWithoutReport;
                                },
                                .unknown => {
                                    unknown_streak += 1;
                                    if (unknown_streak == 1) {
                                        std.debug.print("警告: Windows Sandbox セッション生存確認が一時的に不明になりました。継続監視します\n", .{});
                                    } else if (unknown_streak >= max_unknown_liveness_streak) {
                                        if (try logs.checkLateResult(Report, scratch_alloc, result_alloc, &last_parse_error)) |late| return late;
                                        std.debug.print("Windows Sandbox セッション生存確認が連続して失敗しました。結果フォルダー {s}\n", .{evidence});
                                        return error.SandboxGuestExitedWithoutReport;
                                    }
                                },
                            }
                        } else {
                            last_liveness_check = elapsed;
                        }
                    }
                },
            }
        }
        const now = timer.read();
        if (now >= deadline) {
            if (last_parse_error) |err| {
                std.debug.print("Windows Sandbox の result.json 解釈が期限内に完了しませんでした ({s})。結果フォルダー {s}\n", .{ @errorName(err), evidence });
                return err;
            }
            std.debug.print("Windows Sandbox の完了を確認できませんでした。結果フォルダー {s}\n", .{evidence});
            return error.SandboxGuestDidNotReport;
        }
        std.Thread.sleep(@min(100 * std.time.ns_per_ms, deadline - now));
    }
}

fn ReadResult(comptime Report: type) type {
    return union(enum) {
        pending,
        ready: Report,
        fatal: anyerror,
    };
}

/// Attempts one non-blocking read+parse of `result.json`:
/// 1. Validates complete JSON syntax on a scratch arena so transient 9P truncation returns `.pending`.
/// 2. Validates the full `Report` schema on the scratch arena BEFORE allocating anything in `result_alloc`;
///    a deterministic schema mismatch on syntactically complete JSON fails fast (`.fatal`) instead of
///    leaking `result_alloc` every 100 ms until the guest deadline expires.
/// 3. Only on success, dupes `raw` into `result_alloc` and materializes `Report`.
const max_access_denied_retries: u32 = 50;
const max_syntax_error_retries: u32 = 30;
const max_read_error_retries: u32 = 50;

const ReadRetryState = struct {
    access_denied_streak: u32 = 0,
    read_error_streak: u32 = 0,
    syntax_error_streak: u32 = 0,
    last_syntax_len: usize = 0,

    fn recordSyntaxError(self: *ReadRetryState, raw_len: usize) bool {
        if (raw_len == self.last_syntax_len) {
            self.syntax_error_streak += 1;
            return self.syntax_error_streak >= max_syntax_error_retries;
        }
        self.last_syntax_len = raw_len;
        self.syntax_error_streak = 1;
        return false;
    }
};

fn tryReadResult(
    comptime Report: type,
    scratch_alloc: std.mem.Allocator,
    result_alloc: std.mem.Allocator,
    results: std.fs.Dir,
    last_parse_error: *?anyerror,
    retry_state: ?*ReadRetryState,
) ReadResult(Report) {
    var scratch = std.heap.ArenaAllocator.init(scratch_alloc);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const raw = results.readFileAlloc(tmp, "result.json", 256 * 1024) catch |err| switch (err) {
        error.FileNotFound, error.SharingViolation => {
            if (retry_state) |st| {
                st.access_denied_streak = 0;
                st.read_error_streak = 0;
            }
            return .pending;
        },
        error.AccessDenied => {
            last_parse_error.* = err;
            if (results.statFile("result.json")) |st| {
                if (st.kind != .file) return .{ .fatal = error.IsDir };
            } else |_| {}
            if (retry_state) |st| {
                st.access_denied_streak += 1;
                if (st.access_denied_streak >= max_access_denied_retries) return .{ .fatal = err };
            }
            return .pending;
        },
        error.FileTooBig, error.IsDir, error.NotDir, error.BadPathName => {
            last_parse_error.* = err;
            return .{ .fatal = err };
        },
        else => {
            last_parse_error.* = err;
            if (retry_state) |st| {
                st.read_error_streak += 1;
                if (st.read_error_streak >= max_read_error_retries) return .{ .fatal = err };
            }
            return .pending;
        },
    };
    if (retry_state) |st| {
        st.access_denied_streak = 0;
        st.read_error_streak = 0;
    }
    _ = std.json.parseFromSliceLeaky(Report, tmp, raw, .{}) catch |err| {
        last_parse_error.* = err;
        switch (err) {
            error.UnexpectedEndOfInput, error.SyntaxError => {
                if (retry_state) |st| {
                    if (st.recordSyntaxError(raw.len)) return .{ .fatal = err };
                }
                return .pending;
            },
            error.UnexpectedToken => {
                const complete = std.json.validate(tmp, raw) catch false;
                if (complete) return .{ .fatal = err };
                if (retry_state) |st| {
                    if (st.recordSyntaxError(raw.len)) return .{ .fatal = err };
                }
                return .pending;
            },
            else => return .{ .fatal = err },
        }
    };
    if (retry_state) |st| {
        st.syntax_error_streak = 0;
        st.last_syntax_len = 0;
    }
    const owned_raw = result_alloc.dupe(u8, raw) catch |err| {
        last_parse_error.* = err;
        return .{ .fatal = err };
    };
    const parsed = std.json.parseFromSliceLeaky(Report, result_alloc, owned_raw, .{}) catch |err| {
        last_parse_error.* = err;
        return .{ .fatal = err };
    };
    last_parse_error.* = null;
    return .{ .ready = parsed };
}

test "Sandbox logs forward complete Unicode lines once and drain their final fragment" {
    const alloc = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var tail: Tail = .{};
    var capture = std.Io.Writer.Allocating.init(alloc);
    defer capture.deinit();
    try tail.update(temporary.dir, "stdout.txt", &capture.writer, false);
    const log = try temporary.dir.createFile("stdout.txt", .{});
    defer log.close();
    const first = "first 日本語 🧪\r\n";
    const split = first.len - 4;
    try log.writeAll(first[0..split]);
    try tail.update(temporary.dir, "stdout.txt", &capture.writer, false);
    try std.testing.expectEqualStrings("", capture.written());
    try log.writeAll(first[split..]);
    try tail.update(temporary.dir, "stdout.txt", &capture.writer, false);
    try tail.update(temporary.dir, "stdout.txt", &capture.writer, false);
    try std.testing.expectEqualStrings(first, capture.written());
    try log.writeAll("\r\nsecond\ntail 日本語 🧪");
    try tail.update(temporary.dir, "stdout.txt", &capture.writer, false);
    try std.testing.expectEqualStrings(first ++ "\r\nsecond\n", capture.written());
    try tail.update(temporary.dir, "stdout.txt", &capture.writer, true);
    try tail.update(temporary.dir, "stdout.txt", &capture.writer, true);
    try std.testing.expectEqualStrings(first ++ "\r\nsecond\ntail 日本語 🧪", capture.written());
    try log.setEndPos(0);
    try std.testing.expectError(error.SandboxLogTruncated, tail.update(temporary.dir, "stdout.txt", &capture.writer, false));
}

test "Sandbox log tail ignores transient SharingViolation while polling and drains once released" {
    const alloc = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root_path = try temporary.dir.realpathAlloc(alloc, ".");
    defer alloc.free(root_path);
    const full_path = try std.fs.path.join(alloc, &.{ root_path, "locked.txt" });
    defer alloc.free(full_path);
    const full_path_w = try std.unicode.utf8ToUtf16LeAllocZ(alloc, full_path);
    defer alloc.free(full_path_w);

    const exclusive_raw = abi.CreateFileW(
        full_path_w.ptr,
        abi.GENERIC_WRITE | abi.GENERIC_READ,
        0,
        null,
        abi.CREATE_ALWAYS,
        abi.FILE_ATTRIBUTE_NORMAL,
        null,
    );
    try std.testing.expect(exclusive_raw != abi.INVALID_HANDLE_VALUE and exclusive_raw != null);
    const exclusive: win.HANDLE = @ptrCast(exclusive_raw.?);
    var closed = false;
    defer if (!closed) win.CloseHandle(exclusive);

    const locked_file: std.fs.File = .{ .handle = exclusive };
    try locked_file.writeAll("hello after lock\n");

    var tail: Tail = .{};
    var capture = std.Io.Writer.Allocating.init(alloc);
    defer capture.deinit();
    // Polling (complete=false) must treat transient SharingViolation as a clean no-op.
    try tail.update(temporary.dir, "locked.txt", &capture.writer, false);
    try std.testing.expectEqualStrings("", capture.written());

    win.CloseHandle(exclusive);
    closed = true;
    try tail.update(temporary.dir, "locked.txt", &capture.writer, true);
    try std.testing.expectEqualStrings("hello after lock\n", capture.written());
}

test "waitForGuest preserves valid result.json even when stdout log tail fails" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    // Create `stdout.txt` as a directory so `Tail.update` encounters an open error (`IsDir` / `AccessDenied`).
    try tmp.dir.makeDir("stdout.txt");
    const file = try tmp.dir.createFile("result.json", .{ .exclusive = true });
    try file.writeAll("{\"passed\":true,\"code\":42}");
    file.close();

    const dir_path = try tmp.dir.realpathAlloc(alloc, ".");
    const Sample = struct { passed: bool, code: u32 };
    const report = try waitForGuest(Sample, t.allocator, alloc, dir_path, null, 2000, null, null);
    try t.expect(report.passed);
    try t.expectEqual(@as(u32, 42), report.code);
}

test "waitForGuest retries transient truncated result.json until flushed" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        const partial = try tmp.dir.createFile("result.json", .{ .exclusive = true });
        try partial.writeAll("{\"passed\":true,");
        partial.close();
    }
    const dir_path = try tmp.dir.realpathAlloc(alloc, ".");
    const Writer = struct {
        dir_path: []const u8,
        fn finish(ctx: @This()) void {
            std.Thread.sleep(120 * std.time.ns_per_ms);
            var dir = std.fs.cwd().openDir(ctx.dir_path, .{}) catch return;
            defer dir.close();
            const f = dir.createFile("result.json", .{ .truncate = true }) catch return;
            defer f.close();
            f.writeAll("{\"passed\":true,\"code\":99}") catch {};
        }
    };
    const writer = try std.Thread.spawn(.{}, Writer.finish, .{Writer{ .dir_path = dir_path }});
    defer writer.join();

    const Sample = struct { passed: bool, code: u32 };
    const report = try waitForGuest(Sample, t.allocator, alloc, dir_path, null, 3000, null, null);
    try t.expect(report.passed);
    try t.expectEqual(@as(u32, 99), report.code);
}

test "V43 27D: waitForGuest latches non-zero launcher exit once and preserves late result.json without 100ms probe spam" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realpathAlloc(alloc, ".");

    // Spawn `where.exe` on a guaranteed-missing name so it exits immediately with non-zero code (1).
    var child = std.process.Child.init(&.{ "C:\\Windows\\System32\\where.exe", "__chatpalette_nonexistent_probe_binary__" }, alloc);
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Ignore;
    child.stderr_behavior = .Ignore;
    try child.spawn();
    defer _ = child.wait() catch {};
    // Wait until the child exits so GetExitCodeProcess returns non-zero immediately.
    try win.WaitForSingleObject(child.id, 5000);

    const ProbeState = struct {
        probes: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        writer_thread: ?std.Thread = null,
        dir_path: []const u8,
        fn check(raw: *const anyopaque) LivenessState {
            const self: *@This() = @constCast(@ptrCast(@alignCast(raw)));
            const count = self.probes.fetchAdd(1, .acq_rel) + 1;
            if (count == 1) {
                const Writer = struct {
                    dir_path: []const u8,
                    fn run(p: []const u8) void {
                        std.Thread.sleep(80 * std.time.ns_per_ms);
                        var d = std.fs.cwd().openDir(p, .{}) catch return;
                        defer d.close();
                        const f = d.createFile("result.json", .{ .exclusive = true }) catch return;
                        defer f.close();
                        f.writeAll("{\"passed\":true,\"code\":77}") catch {};
                    }
                };
                self.writer_thread = std.Thread.spawn(.{}, Writer.run, .{self.dir_path}) catch null;
                return .alive;
            }
            return .gone;
        }
    };
    var probe_state: ProbeState = .{ .dir_path = dir_path };
    defer if (probe_state.writer_thread) |th| th.join();
    const Sample = struct { passed: bool, code: u32 };
    const report = try waitForGuest(Sample, t.allocator, alloc, dir_path, child.id, 4000, &probe_state, ProbeState.check);
    try t.expect(report.passed);
    try t.expectEqual(@as(u32, 77), report.code);
    // Because launcher exit is latched ONCE, probe must have been called exactly ONCE (not hammered every 100ms!).
    try t.expectEqual(@as(u32, 1), probe_state.probes.load(.acquire));
}

test "V50 M4: waitForGuest fails fast on deterministic schema mismatch without leaking result_alloc" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(dir_path);

    const f = try tmp.dir.createFile("result.json", .{ .exclusive = true });
    try f.writeAll("{\"passed\":true}");
    f.close();

    var timer = try std.time.Timer.start();
    const Sample = struct { passed: bool, code: u32 };
    // Passing `std.testing.failing_allocator` as `result_alloc` proves zero bytes are allocated
    // into `result_alloc` before scratch schema validation succeeds!
    try t.expectError(error.MissingField, waitForGuest(Sample, t.allocator, std.testing.failing_allocator, dir_path, null, 5000, null, null));
    try t.expect(timer.read() < 1000 * std.time.ns_per_ms);
}

test "tryReadResult bounds permanent truncated UnexpectedToken JSON via syntax_error_streak" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const f = try tmp.dir.createFile("result.json", .{ .exclusive = true });
    try f.writeAll("{\"passed\": tru");
    f.close();

    const Sample = struct { passed: bool };
    var retry: ReadRetryState = .{};
    var last_err: ?anyerror = null;
    for (0..max_syntax_error_retries - 1) |_| {
        try t.expectEqual(ReadResult(Sample).pending, tryReadResult(Sample, t.allocator, t.allocator, tmp.dir, &last_err, &retry));
    }
    const final = tryReadResult(Sample, t.allocator, t.allocator, tmp.dir, &last_err, &retry);
    try t.expect(final == .fatal);
}
