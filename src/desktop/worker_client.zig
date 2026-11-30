//! Dedicated Overlapped-I/O IPC thread client (`AsyncClient`) for non-blocking single-level
//! Desktop message loops. Re-exports `worker_channel.zig` primitives for compatibility.
const std = @import("std");
const resolve_deadline = @import("resolve_deadline");
const frame = @import("worker_frame");
const channel = @import("worker_channel.zig");
const allocator = std.heap.c_allocator;

pub const win = channel.win;
pub const waitForProcess = channel.waitForProcess;
pub const Mode = channel.Mode;
pub const worker_close_wait_ms = channel.worker_close_wait_ms;
pub const worker_kill_wait_ms = channel.worker_kill_wait_ms;
pub const Field = channel.Field;
pub const Reply = channel.Reply;
pub const Launch = channel.Launch;
pub const StartupHandles = channel.StartupHandles;
pub const WorkerChannel = channel.WorkerChannel;
pub const cancelPendingOverlapped = channel.cancelPendingOverlapped;
pub const startConnectOverlapped = channel.startConnectOverlapped;
pub const createOverlappedPipe = channel.createOverlappedPipe;
pub const newPipeNameBuf = channel.newPipeNameBuf;
pub const newPipeName = channel.newPipeName;
pub const pipePathBuf = channel.pipePathBuf;
pub const pipePath = channel.pipePath;
pub const readyNameBuf = channel.readyNameBuf;
pub const readyName = channel.readyName;
pub const spawnWorker = channel.spawnWorker;
pub const formatRequest = channel.formatRequest;
pub const remainingMs = channel.remainingMs;

/// Dedicated Overlapped-I/O IPC thread client for non-blocking single-level Desktop message loops.
/// Eliminates PIPE_NOWAIT polling and GUI-thread nested message pumps.
pub const AsyncClient = struct {
    pub const NotifyFn = *const fn (*anyopaque, u64) void;

    pub const Outcome = union(enum) {
        reply: Reply,
        stopped,
        failed: anyerror,
    };

    pub const Completed = struct {
        request_id: u64,
        mode: ?Mode,
        outcome: Outcome,
        elapsed_ms: u64,
        request_may_have_arrived: bool = false,
        cleanup_failure: ?anyerror = null,

        pub fn deinit(self: *const Completed) void {
            if (self.outcome == .reply) self.outcome.reply.deinit();
        }
    };

    const Command = union(enum) {
        request: struct {
            request_id: u64,
            alloc: std.mem.Allocator,
            mode: Mode,
            hwnd: usize,
            sequence: u64,
            request_len: usize,
            uses_heap_buf: bool,
            deadline: ?u64,
        },
        stop: struct {
            request_id: u64,
        },
    };

    mutex: std.Thread.Mutex = .{},
    thread: ?std.Thread = null,
    wake_event: win.HANDLE = null,
    cancel_event: win.HANDLE = null,
    notify_ctx: ?*anyopaque = null,
    notify_fn: ?NotifyFn = null,
    next_request_id: u64 = 1,
    next_sequence: u64 = 0,
    active: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    shutdown_requested: bool = false,
    worker_running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    registrations_current: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    executable: ?[:0]u16 = null,
    send_inline: [2048]u8 = undefined,
    send_heap: ?*frame.Buffer = null,
    pending: ?Command = null,
    completed: ?Completed = null,

    // Worker channel & process handle owned exclusively by the IPC thread while it is running.
    channel: WorkerChannel = .{},
    process: win.HANDLE = null,
    dying_processes: [4]win.HANDLE = @splat(null),
    dying_count: usize = 0,

    pub fn configureNotifier(self: *AsyncClient, ctx: *anyopaque, callback: NotifyFn) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.notify_ctx = ctx;
        self.notify_fn = callback;
    }

    pub fn isActive(self: *const AsyncClient) bool {
        return self.active.load(.acquire);
    }

    pub fn isStopping(self: *const AsyncClient) bool {
        return self.stopping.load(.acquire);
    }

    pub fn isWorkerRunning(self: *const AsyncClient) bool {
        return self.worker_running.load(.acquire);
    }

    pub fn registrationsReady(self: *const AsyncClient) bool {
        return self.registrations_current.load(.acquire) and self.worker_running.load(.acquire);
    }

    pub fn invalidateRegistrations(self: *AsyncClient) void {
        self.registrations_current.store(false, .release);
    }

    pub fn acceptRegistrationReply(self: *AsyncClient, reply: *const Reply) !void {
        const ok = reply.isState(.configured) and self.worker_running.load(.acquire);
        self.registrations_current.store(ok, .release);
        if (!ok) return error.WorkerRegistrationSyncFailed;
    }

    fn ensureStartedLocked(self: *AsyncClient) !void {
        if (self.thread != null) return;
        self.wake_event = win.CreateEventW(null, 0, 0, null) orelse return error.CreateWorkerSignal;
        errdefer {
            _ = win.CloseHandle(self.wake_event);
            self.wake_event = null;
        }
        self.cancel_event = win.CreateEventW(null, 1, 0, null) orelse return error.CreateWorkerSignal;
        errdefer {
            _ = win.CloseHandle(self.cancel_event);
            self.cancel_event = null;
        }
        self.channel.io_event = win.CreateEventW(null, 1, 0, null) orelse return error.CreateWorkerSignal;
        errdefer {
            _ = win.CloseHandle(self.channel.io_event);
            self.channel.io_event = null;
        }
        self.shutdown_requested = false;
        self.thread = try std.Thread.spawn(.{}, threadMain, .{self});
    }

    pub fn submitTyped(
        self: *AsyncClient,
        alloc: std.mem.Allocator,
        executable: [:0]const u16,
        req: frame.TypedRequest,
    ) !u64 {
        const mode = req.mode();
        const hwnd = req.hwnd();
        const deadline = if (mode == .resolve) resolve_deadline.now() + resolve_deadline.total_ms else null;
        const work_deadline = if (deadline) |value| value - resolve_deadline.reply_reserve_ms else null;

        self.mutex.lock();
        errdefer self.mutex.unlock();
        if (self.active.load(.acquire) or self.stopping.load(.acquire) or self.shutdown_requested) return error.WorkerBusy;

        const next_seq = self.next_sequence +% 1;
        const uses_heap_buf = req.encodedByteLen() > self.send_inline.len;
        const target_buf: []u8 = if (uses_heap_buf) blk: {
            if (self.send_heap == null) self.send_heap = try allocator.create(frame.Buffer);
            break :blk self.send_heap.?;
        } else &self.send_inline;
        const formatted = try req.formatWithDeadline(target_buf, next_seq, work_deadline);
        return self.enqueueFormattedLocked(alloc, executable, mode, hwnd, next_seq, formatted.len, uses_heap_buf, deadline);
    }

    fn enqueueFormattedLocked(
        self: *AsyncClient,
        alloc: std.mem.Allocator,
        executable: [:0]const u16,
        mode: Mode,
        hwnd: usize,
        next_seq: u64,
        request_len: usize,
        uses_heap_buf: bool,
        deadline: ?u64,
    ) !u64 {
        if (self.executable == null or !std.mem.eql(u16, self.executable.?, executable)) {
            const next_exe = try allocator.dupeZ(u16, executable);
            if (self.executable) |old| allocator.free(old);
            self.executable = next_exe;
        }

        try self.ensureStartedLocked();
        if (self.completed) |*old| {
            old.deinit();
            self.completed = null;
        }
        const request_id = self.next_request_id;
        self.next_request_id +%= 1;
        self.next_sequence = next_seq;
        self.active.store(true, .release);
        self.pending = .{ .request = .{
            .request_id = request_id,
            .alloc = alloc,
            .mode = mode,
            .hwnd = hwnd,
            .sequence = next_seq,
            .request_len = request_len,
            .uses_heap_buf = uses_heap_buf,
            .deadline = deadline,
        } };
        const wake = self.wake_event;
        self.mutex.unlock();
        _ = win.SetEvent(wake);
        return request_id;
    }

    pub fn submitStop(self: *AsyncClient) !?u64 {
        self.mutex.lock();
        errdefer self.mutex.unlock();
        if (self.stopping.load(.acquire)) return error.WorkerBusy;
        if (self.thread == null or (!self.worker_running.load(.acquire) and !self.active.load(.acquire))) {
            self.mutex.unlock();
            return null;
        }
        if (self.active.load(.acquire)) return error.WorkerBusy;
        if (self.completed) |*old| {
            old.deinit();
            self.completed = null;
        }
        const request_id = self.next_request_id;
        self.next_request_id +%= 1;
        self.stopping.store(true, .release);
        self.pending = .{ .stop = .{ .request_id = request_id } };
        const wake = self.wake_event;
        self.mutex.unlock();
        _ = win.SetEvent(wake);
        return request_id;
    }

    pub fn takeResult(self: *AsyncClient, request_id: u64) ?Completed {
        self.mutex.lock();
        defer self.mutex.unlock();
        const done = self.completed orelse return null;
        if (done.request_id != request_id) return null;
        self.completed = null;
        return done;
    }

    pub fn deinit(self: *AsyncClient) void {
        self.shutdown();
    }

    pub fn terminateForShutdown(self: *AsyncClient) void {
        self.shutdown();
    }

    fn shutdown(self: *AsyncClient) void {
        var join_thread: ?std.Thread = null;
        {
            self.mutex.lock();
            self.shutdown_requested = true;
            self.pending = null;
            if (self.completed) |*done| {
                done.deinit();
                self.completed = null;
            }
            self.active.store(false, .release);
            self.stopping.store(false, .release);
            self.registrations_current.store(false, .release);
            const cancel = self.cancel_event;
            const wake = self.wake_event;
            join_thread = self.thread;
            self.thread = null;
            self.mutex.unlock();
            if (cancel != null) _ = win.SetEvent(cancel);
            if (wake != null) _ = win.SetEvent(wake);
        }
        if (join_thread) |t| t.join();
        if (self.completed) |*done| {
            done.deinit();
            self.completed = null;
        }
        if (self.executable) |exe| {
            allocator.free(exe);
            self.executable = null;
        }
        if (self.send_heap) |buf| {
            allocator.destroy(buf);
            self.send_heap = null;
        }
        if (self.wake_event) |h| _ = win.CloseHandle(h);
        if (self.cancel_event) |h| _ = win.CloseHandle(h);
        if (self.channel.io_event) |h| _ = win.CloseHandle(h);
        self.wake_event = null;
        self.cancel_event = null;
        self.channel.io_event = null;
        self.worker_running.store(false, .release);
    }

    fn threadMain(self: *AsyncClient) void {
        while (true) {
            var command: ?Command = null;
            var should_exit = false;
            {
                self.mutex.lock();
                if (self.shutdown_requested) {
                    should_exit = true;
                } else if (self.pending) |cmd| {
                    command = cmd;
                    self.pending = null;
                }
                self.mutex.unlock();
            }
            if (should_exit) {
                self.forceTerminateWorkerOnThread();
                return;
            }
            if (command) |cmd| {
                switch (cmd) {
                    .request => |req| {
                        const request_bytes: []const u8 = if (req.uses_heap_buf)
                            self.send_heap.?[0..req.request_len]
                        else
                            self.send_inline[0..req.request_len];
                        self.runRequestOnThread(req.request_id, req.alloc, self.executable.?, req.mode, req.hwnd, req.sequence, request_bytes, req.deadline);
                    },
                    .stop => |stop_cmd| self.runStopOnThread(stop_cmd.request_id),
                }
                continue;
            }
            // Wait for next command, shutdown, unexpected worker exit, or async teardown of dying workers.
            var handles: [7]win.HANDLE = undefined;
            handles[0] = self.wake_event;
            handles[1] = self.cancel_event;
            var count: win.DWORD = 2;
            const proc_slot: ?win.DWORD = if (self.process) |proc| blk: {
                const idx = count;
                handles[idx] = proc;
                count += 1;
                break :blk idx;
            } else null;
            const dying_base = count;
            for (self.dying_processes[0..self.dying_count]) |dying| {
                handles[count] = dying;
                count += 1;
            }
            const wait_res = win.WaitForMultipleObjects(count, &handles, 0, win.INFINITE);
            if (proc_slot) |ps| {
                if (wait_res == win.WAIT_OBJECT_0 + ps) {
                    // Worker exited while idle; reap cleanly and clear registrations.
                    self.closePipeOnThread();
                    if (self.process) |proc| {
                        _ = win.CloseHandle(proc);
                        self.process = null;
                    }
                    self.setWorkerRunning(false);
                }
            }
            if (wait_res >= win.WAIT_OBJECT_0 + dying_base and wait_res < win.WAIT_OBJECT_0 + count) {
                self.reapDyingProcesses(false);
            }
        }
    }

    fn deferDyingProcess(self: *AsyncClient, proc: win.HANDLE) void {
        self.reapDyingProcesses(false);
        if (self.dying_count == self.dying_processes.len) {
            // Reap oldest dying handle with bounded wait before overwriting slot 0.
            _ = win.WaitForSingleObject(self.dying_processes[0], 500);
            _ = win.CloseHandle(self.dying_processes[0]);
            self.dying_count -= 1;
            std.mem.copyForwards(win.HANDLE, self.dying_processes[0..self.dying_count], self.dying_processes[1 .. self.dying_count + 1]);
            self.dying_processes[self.dying_count] = null;
        }
        self.dying_processes[self.dying_count] = proc;
        self.dying_count += 1;
    }

    fn reapDyingProcesses(self: *AsyncClient, wait_all: bool) void {
        var i: usize = 0;
        while (i < self.dying_count) {
            const proc = self.dying_processes[i];
            const wait_ms: win.DWORD = if (wait_all) 500 else 0;
            const res = win.WaitForSingleObject(proc, wait_ms);
            if (wait_all or res != win.WAIT_TIMEOUT) {
                _ = win.CloseHandle(proc);
                self.dying_count -= 1;
                if (i < self.dying_count) {
                    std.mem.copyForwards(win.HANDLE, self.dying_processes[i..self.dying_count], self.dying_processes[i + 1 .. self.dying_count + 1]);
                }
                self.dying_processes[self.dying_count] = null;
                continue;
            }
            i += 1;
        }
    }

    fn setWorkerRunning(self: *AsyncClient, running_now: bool) void {
        self.worker_running.store(running_now, .release);
        if (!running_now) self.registrations_current.store(false, .release);
    }

    fn publishCompletion(self: *AsyncClient, done: Completed, clear_stopping: bool) void {
        var copy = done;
        self.publishCompletionPtr(&copy, clear_stopping);
    }

    fn closePipeOnThread(self: *AsyncClient) void {
        self.channel.closePipe(false);
        self.registrations_current.store(false, .release);
    }

    fn processRunningOnThread(self: *const AsyncClient) bool {
        return WorkerChannel.isRunning(self.process);
    }

    fn waitHandleOrCancel(self: *const AsyncClient, handle: win.HANDLE, timeout_ms: u32) error{SessionEnded}!win.DWORD {
        var handles = [2]win.HANDLE{ handle, self.cancel_event };
        const res = win.WaitForMultipleObjects(2, &handles, 0, timeout_ms);
        if (res == win.WAIT_OBJECT_0 + 1) return error.SessionEnded;
        return res;
    }

    const AsyncStopWaiter = struct {
        client: *const AsyncClient,

        pub fn waitProcess(self: AsyncStopWaiter, proc: win.HANDLE, timeout_ms: u32, _: bool) error{SessionEnded}!WorkerChannel.StopExit {
            return .{ .state = try self.client.waitHandleOrCancel(proc, timeout_ms) };
        }
    };

    fn stopWorkerBudgetedOnThread(self: *AsyncClient, max_wait_ms: ?u32) !void {
        self.registrations_current.store(false, .release);
        _ = self.channel.stopProcess(&self.process, false, max_wait_ms, AsyncStopWaiter{ .client = self }) catch |err| {
            self.setWorkerRunning(self.processRunningOnThread());
            return err;
        };
        self.setWorkerRunning(false);
    }

    fn stopWorkerOnThread(self: *AsyncClient) !void {
        return self.stopWorkerBudgetedOnThread(null);
    }

    fn forceTerminateWorkerOnThread(self: *AsyncClient) void {
        self.registrations_current.store(false, .release);
        self.channel.forceTerminate(&self.process, false);
        self.reapDyingProcesses(true);
        self.setWorkerRunning(false);
    }

    fn ensureWorkerOnThread(
        self: *AsyncClient,
        executable: [:0]const u16,
        timer: *std.time.Timer,
        limit_ns: u64,
        deadline: ?u64,
    ) !void {
        if (self.channel.hasLiveChannel(self.process)) return;
        const stop_rem = remainingMs(timer, limit_ns, deadline);
        if (stop_rem == 0) return error.WorkerTimeout;
        try self.stopWorkerBudgetedOnThread(stop_rem);
        if (remainingMs(timer, limit_ns, deadline) == 0) return error.WorkerTimeout;
        var name_buf: [64]u8 = undefined;
        const name = newPipeNameBuf(&name_buf);
        errdefer self.stopWorkerOnThread() catch {};
        try self.channel.startNamed(&self.process, .{ .executable = executable }, name, null);
        self.setWorkerRunning(true);
    }

    fn waitMulti(self: *const AsyncClient, signal: win.HANDLE, timeout_ms: u32) error{ SessionEnded, WorkerExited, WorkerTimeout, WorkerWaitFailed }!void {
        var handles: [3]win.HANDLE = .{ signal, self.cancel_event, null };
        var count: win.DWORD = 2;
        if (self.process) |proc| {
            handles[2] = proc;
            count = 3;
        }
        const wait_res = win.WaitForMultipleObjects(count, &handles, 0, timeout_ms);
        if (wait_res == win.WAIT_OBJECT_0) return;
        if (wait_res == win.WAIT_OBJECT_0 + 1) return error.SessionEnded;
        if (wait_res == win.WAIT_OBJECT_0 + 2) return error.WorkerExited;
        if (wait_res == win.WAIT_TIMEOUT) return error.WorkerTimeout;
        return error.WorkerWaitFailed;
    }

    pub fn waitReadyEvent(self: *const AsyncClient, ready_event: win.HANDLE, timeout_ms: u32) !void {
        return self.waitMulti(ready_event, timeout_ms);
    }

    pub fn waitOverlapped(self: *const AsyncClient, ov: *win.OVERLAPPED, timeout_ms: u32) !win.DWORD {
        self.waitMulti(self.channel.io_event, timeout_ms) catch |err| {
            // Cancel pending I/O and ALWAYS wait for the kernel to release our stack OVERLAPPED before returning.
            cancelPendingOverlapped(self.channel.pipe, ov);
            return err;
        };
        return self.channel.readOverlappedResult(ov);
    }

    fn publishCompletionPtr(self: *AsyncClient, done: *Completed, clear_stopping: bool) void {
        var ctx: ?*anyopaque = null;
        var callback: ?NotifyFn = null;
        var drop = false;
        const req_id = done.request_id;
        {
            self.mutex.lock();
            if (self.shutdown_requested) {
                drop = true;
            } else {
                if (self.completed) |*old| old.deinit();
                self.completed = done.*;
                self.active.store(false, .release);
                if (clear_stopping) self.stopping.store(false, .release);
                ctx = self.notify_ctx;
                callback = self.notify_fn;
            }
            self.mutex.unlock();
        }
        if (drop) {
            done.deinit();
            return;
        }
        if (callback) |notify| {
            if (ctx) |c| notify(c, req_id);
        }
    }

    fn runRequestOnThread(
        self: *AsyncClient,
        request_id: u64,
        alloc: std.mem.Allocator,
        executable: [:0]const u16,
        mode: Mode,
        hwnd: usize,
        sequence: u64,
        request_bytes: []const u8,
        deadline: ?u64,
    ) void {
        const started = win.GetTickCount64();
        var done: Completed = .{
            .request_id = request_id,
            .mode = mode,
            .outcome = .{ .reply = undefined },
            .elapsed_ms = 0,
        };
        const limit_ns = mode.deadlineMs() * std.time.ns_per_ms;
        var ensured = false;
        const exchange_result: anyerror!void = blk: {
            var timer = std.time.Timer.start() catch |err| break :blk err;
            self.ensureWorkerOnThread(executable, &timer, limit_ns, deadline) catch |err| break :blk err;
            ensured = true;
            break :blk self.exchangeOverlappedInto(
                alloc,
                mode,
                hwnd,
                sequence,
                request_bytes,
                &timer,
                deadline,
                &done.request_may_have_arrived,
                &done.outcome.reply,
            );
        };
        if (exchange_result) |_| {} else |failure| {
            self.registrations_current.store(false, .release);
            done.cleanup_failure = self.channel.recoverFailedRequest(
                &self.process,
                false,
                mode,
                failure,
                ensured,
                AsyncStopWaiter{ .client = self },
            );
            // If TerminateProcess succeeded asynchronously on a timed-out resolve, detach the dying handle
            // for background reaping so `worker_running` clears immediately and the next request doesn't stall.
            if (mode == .resolve and failure == error.WorkerTimeout and done.cleanup_failure == null) {
                if (self.process) |dying| {
                    self.process = null;
                    self.deferDyingProcess(dying);
                }
            }
            self.setWorkerRunning(self.processRunningOnThread());
            done.outcome = .{ .failed = failure };
        }
        done.elapsed_ms = win.GetTickCount64() -| started;
        self.publishCompletionPtr(&done, false);
    }

    fn exchangeOverlappedInto(
        self: *AsyncClient,
        alloc: std.mem.Allocator,
        mode: Mode,
        hwnd: usize,
        sequence: u64,
        request_bytes: []const u8,
        timer: *std.time.Timer,
        deadline: ?u64,
        may_have_arrived: *bool,
        out: *Reply,
    ) !void {
        const limit_ns = mode.deadlineMs() * std.time.ns_per_ms;
        return self.channel.exchangeInto(alloc, self.process, self, sequence, hwnd, request_bytes, timer, limit_ns, deadline, may_have_arrived, out);
    }

    fn runStopOnThread(self: *AsyncClient, request_id: u64) void {
        const started = win.GetTickCount64();
        const outcome: Outcome = if (self.stopWorkerOnThread())
            .stopped
        else |failure|
            .{ .failed = failure };
        self.publishCompletion(.{
            .request_id = request_id,
            .mode = null,
            .outcome = outcome,
            .elapsed_ms = win.GetTickCount64() -| started,
        }, true);
    }
};

test "AsyncClient completes Overlapped request failures via notifier and shuts down cleanly" {
    const t = std.testing;
    const Notifier = struct {
        event: win.HANDLE,
        completed_id: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

        fn notify(ctx: *anyopaque, request_id: u64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.completed_id.store(request_id, .release);
            _ = win.SetEvent(self.event);
        }
    };
    const ev = win.CreateEventW(null, 1, 0, null) orelse return error.CreateTestEvent;
    defer _ = win.CloseHandle(ev);
    var notifier: Notifier = .{ .event = ev };

    var client: AsyncClient = .{};
    defer client.deinit();
    client.configureNotifier(&notifier, Notifier.notify);

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(root);
    const missing = try std.fs.path.join(t.allocator, &.{ root, "missing-async-worker.exe" });
    defer t.allocator.free(missing);
    const missing_w = try std.unicode.utf8ToUtf16LeAllocZ(t.allocator, missing);
    defer t.allocator.free(missing_w);

    const id = try client.submitTyped(t.allocator, missing_w, .{ .browser_context = .{ .hwnd = 42 } });
    try t.expectEqual(win.WAIT_OBJECT_0, win.WaitForSingleObject(ev, 5000));
    try t.expectEqual(id, notifier.completed_id.load(.acquire));

    // Wrong request_id returns null without consuming the result.
    try t.expect(client.takeResult(id + 99) == null);
    const done = client.takeResult(id) orelse return error.ExpectedAsyncResult;
    defer done.deinit();
    try t.expectEqual(id, done.request_id);
    try t.expectEqual(Mode.browser_context, done.mode.?);
    try t.expect(done.outcome == .failed);
    try t.expectEqual(error.StartWorker, done.outcome.failed);
    try t.expect(!client.isActive());
    try t.expect(!client.isWorkerRunning());

    // Stopping when no worker is running returns null immediately.
    try t.expect((try client.submitStop()) == null);
    client.terminateForShutdown();
    try t.expect(!client.isWorkerRunning());
}

test "V33 17B: AsyncClient defers dying handles and reaps them cleanly on signal or shutdown" {
    const t = std.testing;
    var client: AsyncClient = .{};
    defer client.deinit();
    const ev1 = win.CreateEventW(null, 1, 0, null) orelse return error.CreateTestEvent;
    const ev2 = win.CreateEventW(null, 1, 1, null) orelse {
        _ = win.CloseHandle(ev1);
        return error.CreateTestEvent;
    };
    client.deferDyingProcess(ev1);
    client.deferDyingProcess(ev2);
    // ev2 is already signaled; reapDyingProcesses(false) closes ev2 immediately and keeps unsignaled ev1.
    client.reapDyingProcesses(false);
    try t.expectEqual(@as(usize, 1), client.dying_count);
    _ = win.SetEvent(ev1);
    client.reapDyingProcesses(false);
    try t.expectEqual(@as(usize, 0), client.dying_count);
}

test {
    _ = channel;
}
