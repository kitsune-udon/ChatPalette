//! Test-only synchronous worker IPC client (`Client`), `Pump`, and `LifecycleProbe`.
//! Production Desktop uses only `worker_client.AsyncClient` and `worker_channel.WorkerChannel`.
const std = @import("std");
const resolve_deadline = @import("resolve_deadline");
const frame = @import("worker_frame");
const core = @import("worker_client");
const win = core.win;
const allocator = std.heap.c_allocator;
const invalid_handle = win.INVALID_HANDLE_VALUE;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;

pub const Mode = core.Mode;
pub const Field = core.Field;
pub const Reply = core.Reply;
pub const Launch = core.Launch;
pub const AsyncClient = core.AsyncClient;
pub const worker_close_wait_ms = core.worker_close_wait_ms;
pub const worker_kill_wait_ms = core.worker_kill_wait_ms;

const WorkerChannel = core.WorkerChannel;
const StartupHandles = core.StartupHandles;
const StopWait = fn (*Client, u32) win.DWORD;

fn waitForOwnedProcess(client: *Client, milliseconds: u32) win.DWORD {
    return core.waitForProcess(client.process, milliseconds);
}

pub const PumpOutcome = enum {
    continued,
    session_ended,
    quit_posted,
};

pub const PumpError = error{
    WorkerWaitFailed,
};

/// The caller keeps request ownership while the message pump processes stop and window events.
pub const Pump = *const fn (signal: win.HANDLE, milliseconds: u32) PumpError!PumpOutcome;

pub fn signalPump(signal: win.HANDLE, milliseconds: u32) PumpError!PumpOutcome {
    if (signal == null) return error.WorkerWaitFailed;
    return switch (win.WaitForSingleObject(signal, milliseconds)) {
        win.WAIT_OBJECT_0, win.WAIT_TIMEOUT => .continued,
        else => error.WorkerWaitFailed,
    };
}

pub const Client = struct {
    channel: WorkerChannel = .{},
    process: win.HANDLE = null,
    sequence: u64 = 0,
    active: bool = false,
    stopping: bool = false,
    request_may_have_arrived: bool = false,
    registrations_current: bool = false,
    cleanup_failure: ?anyerror = null,

    fn running(self: Client) bool {
        return WorkerChannel.isRunning(self.process);
    }

    pub fn registrationsReady(self: Client) bool {
        return self.registrations_current and self.running();
    }

    pub fn invalidateRegistrations(self: *Client) void {
        self.registrations_current = false;
    }

    pub fn acceptRegistrationReply(self: *Client, reply: Reply) !void {
        self.registrations_current = reply.isState(.configured) and self.running();
        if (!self.registrations_current) return error.WorkerRegistrationSyncFailed;
    }

    pub fn stop(self: *Client) !void {
        return self.stopWithWait(waitForOwnedProcess, null);
    }

    pub fn stopWithPump(self: *Client, pump: Pump) !void {
        return self.stopWithWait(waitForOwnedProcess, pump);
    }

    const StopExit = WorkerChannel.StopExit;

    fn SyncStopWaiter(comptime observe: StopWait) type {
        return struct {
            client: *Client,
            pump: ?Pump,

            pub fn waitProcess(self: @This(), _: win.HANDLE, timeout_ms: u32, force_no_pump: bool) error{SessionEnded}!StopExit {
                return self.client.waitProcessExit(observe, if (force_no_pump) null else self.pump, timeout_ms);
            }
        };
    }

    fn waitProcessExit(self: *Client, comptime observe: StopWait, pump: ?Pump, timeout_ms: u32) error{SessionEnded}!StopExit {
        const p = pump orelse return .{ .state = observe(self, timeout_ms) };
        var timer = std.time.Timer.start() catch return .{ .state = observe(self, timeout_ms) };
        const limit = @as(u64, timeout_ms) * std.time.ns_per_ms;
        while (true) {
            const proc = self.process orelse return .{ .state = win.WAIT_OBJECT_0 };
            const state = observe(self, 0);
            if (state != win.WAIT_TIMEOUT) return .{ .state = state };
            const elapsed = timer.read();
            if (elapsed >= limit) return .{ .state = win.WAIT_TIMEOUT };
            const remaining_ms: u32 = @intCast(@max(@as(u64, 1), (limit - elapsed) / std.time.ns_per_ms));
            const outcome = p(proc, @min(remaining_ms, 50)) catch {
                if (self.process == null) return .{ .state = win.WAIT_OBJECT_0 };
                return .{ .state = observe(self, remaining_ms) };
            };
            switch (outcome) {
                .continued => {},
                .session_ended => return error.SessionEnded,
                .quit_posted => {
                    if (self.process == null) return .{ .state = win.WAIT_OBJECT_0, .quit_posted = true };
                    return .{ .state = observe(self, remaining_ms), .quit_posted = true };
                },
            }
        }
    }

    fn stopWithWait(self: *Client, comptime observe: StopWait, pump: ?Pump) !void {
        if (self.stopping) return;
        self.stopping = true;
        defer self.stopping = false;
        self.registrations_current = false;
        const exit = try self.channel.stopProcess(&self.process, true, null, SyncStopWaiter(observe){
            .client = self,
            .pump = pump,
        });
        if (exit.quit_posted) return error.QuitPosted;
    }

    pub fn terminateForShutdown(self: *Client) void {
        self.registrations_current = false;
        self.channel.forceTerminate(&self.process, true);
    }

    fn ensure(self: *Client, launch: Launch, comptime observe: StopWait, pump: ?Pump) !void {
        if (self.channel.hasLiveChannel(self.process)) return;
        try self.stopWithWait(observe, pump);
        var name_buf: [64]u8 = undefined;
        try self.startNamed(launch, core.newPipeNameBuf(&name_buf), observe, null);
    }

    fn startNamed(self: *Client, launch: Launch, name: []const u8, comptime observe: StopWait, acquired: ?*StartupHandles) !void {
        errdefer self.stopWithWait(observe, null) catch |failure| {
            self.cleanup_failure = failure;
        };
        try self.channel.startNamed(&self.process, launch, name, acquired);
    }

    pub fn request(
        self: *Client,
        alloc: std.mem.Allocator,
        executable: [:0]const u16,
        mode: Mode,
        hwnd: usize,
        expected: []const u8,
        fields: []const Field,
        comptime pump: anytype,
    ) !Reply {
        const Fn = @TypeOf(pump);
        if (Fn == Pump or Fn == fn (win.HANDLE, u32) PumpError!PumpOutcome) {
            return self.requestWithLaunch(alloc, .{ .executable = executable }, true, mode, hwnd, expected, fields, pump);
        }
        // Compatibility adapter for legacy !void wait callbacks (e.g., preserved clean_install_scenario.zig).
        const Adapter = struct {
            fn call(signal: win.HANDLE, milliseconds: u32) PumpError!PumpOutcome {
                pump(signal, milliseconds) catch return error.WorkerWaitFailed;
                return .continued;
            }
        };
        return self.requestWithLaunch(alloc, .{ .executable = executable }, true, mode, hwnd, expected, fields, Adapter.call);
    }

    pub fn requestWithLaunch(
        self: *Client,
        alloc: std.mem.Allocator,
        launch: Launch,
        allow_start: bool,
        mode: Mode,
        hwnd: usize,
        expected: []const u8,
        fields: []const Field,
        pump: Pump,
    ) !Reply {
        return self.requestObserved(alloc, launch, allow_start, mode, hwnd, expected, fields, pump, waitForOwnedProcess);
    }

    fn requestObserved(
        self: *Client,
        alloc: std.mem.Allocator,
        launch: Launch,
        allow_start: bool,
        mode: Mode,
        hwnd: usize,
        expected: []const u8,
        fields: []const Field,
        pump: Pump,
        comptime observe: StopWait,
    ) !Reply {
        if (self.active or self.stopping) return error.WorkerBusy;
        const deadline = if (mode == .resolve) resolve_deadline.now() + resolve_deadline.total_ms else null;
        self.active = true;
        defer self.active = false;
        self.request_may_have_arrived = false;
        self.cleanup_failure = null;
        var timer = try std.time.Timer.start();
        if (allow_start) {
            try self.ensure(launch, observe, pump);
        } else if (!self.channel.hasLiveChannel(self.process)) {
            return error.WorkerExited;
        }
        self.sequence +%= 1;
        errdefer |failure| {
            self.registrations_current = false;
            self.stopping = true;
            defer self.stopping = false;
            const cleanup_pump: ?Pump = if (failure == error.QuitPosted) null else pump;
            if (self.channel.recoverFailedRequest(
                &self.process,
                true,
                mode,
                failure,
                true,
                SyncStopWaiter(observe){ .client = self, .pump = cleanup_pump },
            )) |cleanup| {
                self.cleanup_failure = cleanup;
            }
        }
        const work_deadline = if (deadline) |value| value - resolve_deadline.reply_reserve_ms else null;
        var small_buffer: [512]u8 = undefined;
        var large_buffer: ?*frame.Buffer = null;
        defer if (large_buffer) |buf| allocator.destroy(buf);
        var upper_bound: usize = 64 + expected.len;
        for (fields) |field| upper_bound +|= 2 + field.value.len;
        const target_buf: []u8 = if (upper_bound > small_buffer.len) blk: {
            large_buffer = try allocator.create(frame.Buffer);
            break :blk large_buffer.?;
        } else &small_buffer;
        const request_bytes = try core.formatRequest(target_buf, self.sequence, hwnd, mode, expected, fields, work_deadline);
        const limit_ns = mode.deadlineMs() * std.time.ns_per_ms;
        const waiter: SyncWaiter = .{ .client = self, .pump = pump };
        return self.channel.exchange(alloc, self.process, waiter, self.sequence, hwnd, request_bytes, &timer, limit_ns, deadline, &self.request_may_have_arrived);
    }

    const SyncWaiter = struct {
        client: *Client,
        pump: Pump,

        fn pumpUntil(self: SyncWaiter, signal: win.HANDLE, require_channel: bool, timeout_ms: u32) !void {
            var wait_timer = std.time.Timer.start() catch return error.WorkerWaitFailed;
            const limit_ns = @as(u64, timeout_ms) * std.time.ns_per_ms;
            while (true) {
                if (require_channel and (self.client.channel.pipe == null or self.client.channel.io_event == null))
                    return error.WorkerExited;
                if (win.WaitForSingleObject(signal, 0) == win.WAIT_OBJECT_0) return;
                if (!self.client.running()) return error.WorkerExited;
                const elapsed = wait_timer.read();
                if (elapsed >= limit_ns) return error.WorkerTimeout;
                const rem_ms = std.math.divCeil(u64, limit_ns - elapsed, std.time.ns_per_ms) catch 1;
                const slice_ms: u32 = @intCast(@min(@as(u64, 250), rem_ms));
                const outcome = try self.pump(signal, slice_ms);
                switch (outcome) {
                    .continued => {},
                    .session_ended => return error.SessionEnded,
                    .quit_posted => return error.QuitPosted,
                }
            }
        }

        pub fn waitReadyEvent(self: SyncWaiter, ready_event: win.HANDLE, timeout_ms: u32) !void {
            return self.pumpUntil(ready_event, false, timeout_ms);
        }

        pub fn waitOverlapped(self: SyncWaiter, ov: *win.OVERLAPPED, timeout_ms: u32) !win.DWORD {
            const io_event = self.client.channel.io_event orelse return error.WorkerExited;
            self.pumpUntil(io_event, true, timeout_ms) catch |err| {
                if (self.client.channel.pipe) |pipe| core.cancelPendingOverlapped(pipe, ov);
                return err;
            };
            return self.client.channel.readOverlappedResult(ov);
        }
    };
};

/// Used by the headless lifecycle test executable to exercise the production acquisition and wait paths.
pub const LifecycleProbe = struct {
    pub const Acquisition = enum { pipe_collision, disconnected_before_listen, ready_event_collision, missing_executable };

    pub fn checkAcquisition(alloc: std.mem.Allocator, missing: Launch, point: Acquisition) !void {
        const name = try core.newPipeName(alloc);
        defer alloc.free(name);
        const ready = try core.readyName(alloc, name);
        defer alloc.free(ready);

        const held = switch (point) {
            .pipe_collision => try core.createOverlappedPipe(name),
            .ready_event_collision => win.CreateEventW(null, 0, 0, ready) orelse return error.CreateFixtureEvent,
            .disconnected_before_listen, .missing_executable => null,
        };
        defer if (held != null) {
            _ = win.CloseHandle(held);
        };

        var client: Client = .{};
        defer client.stop() catch {};
        var acquired: StartupHandles = .{
            .before_listen = if (point == .disconnected_before_listen) closeFixturePeer else null,
        };
        const expected = switch (point) {
            .pipe_collision => error.CreateWorkerPipe,
            .disconnected_before_listen => error.ListenWorkerPipe,
            .ready_event_collision => error.CreateWorkerSignal,
            .missing_executable => error.StartWorker,
        };
        if (client.startNamed(missing, name, waitForOwnedProcess, &acquired)) |_| {
            return error.UnexpectedWorkerStart;
        } else |failure| {
            if (failure != expected) return failure;
        }
        if (client.channel.pipe != null or client.channel.ready_event != null or client.process != null or client.cleanup_failure != null)
            return error.WorkerStartupResourcesRetained;
        switch (point) {
            .pipe_collision => {
                if (acquired.pipe != null or acquired.signal != null) return error.PipeCollisionAcquiredWorkerResources;
                var flags: win.DWORD = 0;
                if (win.GetHandleInformation(held, &flags) == 0) return error.FixturePipeWasClosed;
            },
            .disconnected_before_listen => {
                try confirmHandleClosed(acquired.pipe);
                if (acquired.signal != null) return error.PipeListenFailureAcquiredReadyEvent;
                try confirmPipeClosed(name);
            },
            .ready_event_collision => {
                try confirmHandleClosed(acquired.pipe);
                try confirmHandleClosed(acquired.signal);
                if (win.SetEvent(held) == 0 or win.WaitForSingleObject(held, 0) != win.WAIT_OBJECT_0)
                    return error.FixtureEventWasClosed;
                try confirmPipeClosed(name);
            },
            .missing_executable => {
                try confirmHandleClosed(acquired.pipe);
                try confirmHandleClosed(acquired.signal);
                try confirmPipeClosed(name);
                if (win.OpenEventW(win.SYNCHRONIZE, 0, ready)) |unexpected| {
                    _ = win.CloseHandle(unexpected);
                    return error.FailedStartLeftReadyEvent;
                }
                if (win.GetLastError() != win.ERROR_FILE_NOT_FOUND) return error.ReadyEventStatusUnavailable;
            },
        }
    }

    fn closeFixturePeer(name: []const u8) !void {
        const path = try core.pipePath(name);
        defer allocator.free(path);
        const peer = win.CreateFileW(path, win.GENERIC_READ | win.GENERIC_WRITE, 0, null, win.OPEN_EXISTING, 0, null);
        if (peer == null or peer == invalid_handle) return error.OpenFixturePeer;
        // A peer that closes before the server listens leaves ConnectNamedPipe reporting ERROR_NO_DATA.
        if (win.CloseHandle(peer) == 0) return error.CloseFixturePeer;
    }

    fn confirmHandleClosed(handle: win.HANDLE) !void {
        var flags: win.DWORD = 0;
        if (handle == null or win.GetHandleInformation(handle, &flags) != 0 or win.GetLastError() != win.ERROR_INVALID_HANDLE)
            return error.WorkerStartupHandleWasNotReleased;
    }

    fn confirmPipeClosed(name: []const u8) !void {
        const ev = win.CreateEventW(null, 1, 0, null) orelse return error.CreateWorkerSignal;
        defer _ = win.CloseHandle(ev);
        const reopened = try core.createOverlappedPipe(name);
        defer _ = win.CloseHandle(reopened);
        var ov = std.mem.zeroes(win.OVERLAPPED);
        const connected = try core.startConnectOverlapped(reopened, &ov, ev);
        if (!connected) core.cancelPendingOverlapped(reopened, &ov);
    }

    pub fn requestWithUnconfirmedExit(
        client: *Client,
        alloc: std.mem.Allocator,
        launch: Launch,
        mode: Mode,
        fields: []const Field,
        pump: Pump,
    ) !Reply {
        return client.requestObserved(alloc, launch, true, mode, 0, "", fields, pump, unconfirmedExit);
    }

    // Withhold the OS confirmation only if cleanup still owns the request and
    // rejects a concurrent entry before changing its sequence or ownership.
    fn unconfirmedExit(client: *Client, milliseconds: u32) win.DWORD {
        const state = waitForOwnedProcess(client, milliseconds);
        if (state != win.WAIT_OBJECT_0) return state;
        const process = client.process;
        const sequence = client.sequence;
        const launch: Launch = .{ .executable = wide("") };
        const nested = client.requestWithLaunch(allocator, launch, false, .browser_context, 0, "", &.{}, unexpectedPump) catch |failure| {
            return if (failure == error.WorkerBusy and client.process == process and client.sequence == sequence and client.active)
                win.WAIT_FAILED
            else
                state;
        };
        nested.deinit();
        return state;
    }

    fn unexpectedPump(_: win.HANDLE, _: u32) PumpError!PumpOutcome {
        return error.WorkerWaitFailed;
    }

    pub fn checkMissingEndpoint(alloc: std.mem.Allocator, launch: Launch, missing: enum { pipe, ready_event }) !u32 {
        const name = try core.newPipeName(alloc);
        defer alloc.free(name);
        const observed = try missingEndpoint(launch, name, missing == .ready_event);
        try confirmHandleClosed(observed.child);
        if (observed.server != null) try confirmHandleClosed(observed.server);
        if (observed.exit_code != 1) return error.MissingWorkerEndpointWasAccepted;
        return observed.exit_code;
    }

    fn missingEndpoint(launch: Launch, name: []const u8, listen_without_event: bool) !struct { exit_code: u32, child: win.HANDLE, server: win.HANDLE } {
        const ev = if (listen_without_event) (win.CreateEventW(null, 1, 0, null) orelse return error.CreateWorkerSignal) else null;
        defer if (ev != null) {
            _ = win.CloseHandle(ev);
        };
        const server = if (listen_without_event) try core.createOverlappedPipe(name) else null;
        var ov = std.mem.zeroes(win.OVERLAPPED);
        var connect_pending = false;
        defer if (server != null) {
            if (connect_pending) core.cancelPendingOverlapped(server, &ov);
            _ = win.CloseHandle(server);
        };
        if (server != null) {
            connect_pending = !(try core.startConnectOverlapped(server, &ov, ev));
        }
        const child = try core.spawnWorker(launch, name);
        defer _ = win.CloseHandle(child);
        if (core.waitForProcess(child, 8000) != win.WAIT_OBJECT_0) {
            _ = win.TerminateProcess(child, 1);
            _ = core.waitForProcess(child, 2000);
            return error.WorkerEndpointExitUnconfirmed;
        }
        var exit_code: win.DWORD = 0;
        if (win.GetExitCodeProcess(child, &exit_code) == 0) return error.WorkerExitCodeUnavailable;
        return .{ .exit_code = exit_code, .child = child, .server = server };
    }
};

test "native child acquisition releases the pipe and the ready event at each failure boundary" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(alloc, ".");
    defer alloc.free(root);
    const missing = try std.fs.path.join(alloc, &.{ root, "missing-worker.exe" });
    defer alloc.free(missing);
    const missing_w = try std.unicode.utf8ToUtf16LeAllocZ(alloc, missing);
    defer alloc.free(missing_w);
    for (std.meta.tags(LifecycleProbe.Acquisition)) |case| {
        try LifecycleProbe.checkAcquisition(alloc, .{ .executable = missing_w }, case);
    }
}

test "stopWithWait ignores re-entrant stop and rejects nested requests while stopping" {
    const State = struct {
        var client: *Client = undefined;
        var polls: usize = 0;
        var reentrant_stop_ok: bool = false;
        var nested_request_busy: bool = false;

        fn observe(_: *Client, _: u32) win.DWORD {
            polls += 1;
            return if (polls == 1) win.WAIT_TIMEOUT else win.WAIT_OBJECT_0;
        }

        fn pump(_: win.HANDLE, _: u32) PumpError!PumpOutcome {
            client.stopWithWait(observe, pump) catch return error.WorkerWaitFailed;
            reentrant_stop_ok = true;
            if (client.requestWithLaunch(std.testing.allocator, .{ .executable = wide("missing.exe") }, false, .verify_input, 1, "", &.{}, pump)) |reply| {
                reply.deinit();
                return error.WorkerWaitFailed;
            } else |err| {
                nested_request_busy = err == error.WorkerBusy;
            }
            return .continued;
        }
    };
    const event = win.CreateEventW(null, 1, 0, null) orelse return error.CreateTestEvent;
    var client: Client = .{ .process = event };
    State.client = &client;
    State.polls = 0;
    State.reentrant_stop_ok = false;
    State.nested_request_busy = false;
    try client.stopWithWait(State.observe, State.pump);
    try std.testing.expect(State.reentrant_stop_ok);
    try std.testing.expect(State.nested_request_busy);
    try std.testing.expect(client.process == null);
    try std.testing.expect(!client.stopping);
}

test "stopWithWait handles PumpOutcome.session_ended and reaps worker on PumpOutcome.quit_posted" {
    const State = struct {
        var client: *Client = undefined;
        var observe_calls: usize = 0;

        fn observeNeverExit(_: *Client, _: u32) win.DWORD {
            observe_calls += 1;
            return win.WAIT_TIMEOUT;
        }

        fn observeExitsOnFallback(_: *Client, milliseconds: u32) win.DWORD {
            observe_calls += 1;
            return if (milliseconds == 0) win.WAIT_TIMEOUT else win.WAIT_OBJECT_0;
        }

        fn pumpSessionEnded(_: win.HANDLE, _: u32) PumpError!PumpOutcome {
            client.terminateForShutdown();
            return .session_ended;
        }

        fn pumpQuitPosted(_: win.HANDLE, _: u32) PumpError!PumpOutcome {
            return .quit_posted;
        }
    };

    // D18-1 / V19-1: WM_ENDSESSION during stopWithWait must propagate error.SessionEnded so ensure() never spawns a new worker.
    const ended_event = win.CreateEventW(null, 1, 0, null) orelse return error.CreateTestEvent;
    var ended_client: Client = .{ .process = ended_event };
    State.client = &ended_client;
    State.observe_calls = 0;
    try std.testing.expectError(error.SessionEnded, ended_client.stopWithWait(State.observeNeverExit, State.pumpSessionEnded));
    try std.testing.expect(ended_client.process == null);
    try std.testing.expect(!ended_client.stopping);

    // D18-1 / V19-1: WM_QUIT during stopWithWait must fall back to non-pumping observe, close process, and return error.QuitPosted.
    const quit_event = win.CreateEventW(null, 1, 0, null) orelse return error.CreateTestEvent;
    var quit_client: Client = .{ .process = quit_event };
    State.client = &quit_client;
    State.observe_calls = 0;
    try std.testing.expectError(error.QuitPosted, quit_client.stopWithWait(State.observeExitsOnFallback, State.pumpQuitPosted));
    try std.testing.expectEqual(@as(usize, 2), State.observe_calls);
    try std.testing.expect(quit_client.process == null);
    try std.testing.expect(!quit_client.stopping);
}
