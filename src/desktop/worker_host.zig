//! Single-process single-lane worker host running:
//! 1. Dedicated COM/MTA UIA + async WinHTTP oEmbed thread (`ChatPalette.Worker`)
//! 2. Watchdog supervision thread (`ChatPalette.Watchdog`)
//! with reference-counted lifetime (`HostCore`, `SharedHandle`), bounded detach recovery,
//! cooperative WinHTTP abort, lock-free-of-mutex completion notification, and single-budget teardown.
const std = @import("std");
const builtin = @import("builtin");
const spec_constants = @import("spec_constants");
const domain = @import("domain");
const desktop_win = @import("desktop_win");
const worker = @import("worker");

pub const protocol = worker.protocol;
pub const oembed = worker.oembed;
pub const Mode = protocol.Mode;
pub const Reply = protocol.Reply;
pub const SharedState = protocol.SharedState;
pub const SharedHandle = protocol.SharedHandle;

const Allocator = std.mem.Allocator;
const bg_alloc = std.heap.c_allocator;

const worker_shutdown_wait_ms: u64 = spec_constants.worker_shutdown_wait_ms;
const max_detached_workers: u32 = spec_constants.max_detached_workers;

const setCurrentThreadName = desktop_win.core.setCurrentThreadName;
const OrderedMutex = desktop_win.core.sync.OrderedMutex;

pub const AsyncClient = struct {
    pub const State = enum(u8) { idle, active, stopping };
    pub const NotifyFn = *const fn (*anyopaque, u64) void;

    pub const Outcome = union(enum) {
        reply: Reply,
        stopped,
        failed: anyerror,

        pub fn deinit(self: *Outcome) void {
            switch (self.*) {
                .reply => |*r| r.deinit(),
                .stopped, .failed => {},
            }
        }
    };

    pub const Completed = struct {
        request_id: u64,
        outcome: Outcome,
        request_may_have_arrived: bool = false,

        pub fn deinit(self: *Completed) void {
            self.outcome.deinit();
        }
    };

    const PendingWork = struct {
        request_id: u64,
        generation: u64,
        owned: protocol.OwnedRequest,
        shared_handle: ?*SharedHandle,
        reg_snapshot: ?*worker.RegSnapshot = null,

        fn deinit(self: *PendingWork) void {
            self.owned.deinit();
            if (self.shared_handle) |h| {
                h.release();
                self.shared_handle = null;
            }
            if (self.reg_snapshot) |regs| {
                regs.release();
                self.reg_snapshot = null;
            }
        }
    };

    const WorkerSession = struct {
        core: *HostCore,
        generation: u64,
        mutex: OrderedMutex(2) = .{},
        cond: std.Thread.Condition = .{},
        done_cond: std.Thread.Condition = .{},
        thread: ?std.Thread = null,
        pending: ?PendingWork = null,
        stop_req_id: ?u64 = null,
        stop: bool = false,
        detached: bool = false,
        counted_detached: bool = false,
        done: bool = false,
        cancel: oembed.CancelSlot = .{},
        refs: protocol.RefCount = protocol.RefCount.init(2),

        fn release(self: *WorkerSession) void {
            if (self.refs.release()) {
                if (self.pending) |*p| {
                    p.deinit();
                    self.pending = null;
                }
                const core = self.core;
                bg_alloc.destroy(self);
                core.release();
            }
        }
    };

    /// Reference-counted coordination core shared between `AsyncClient` (GUI thread),
    /// the watchdog thread, and live/detached `WorkerSession`.
    /// Strict lock hierarchy: `HostCore.mutex` -> `WorkerSession.mutex` -> `CancelSlot.mutex` -> `AsyncOp.mutex`.
    /// `SharedMetadataCache.mutex` is an independent leaf mutex never nested with any other lock.
    /// Neither `WorkerSession.release()` nor `notify(ctx, req_id)` is ever invoked while holding a mutex.
    const HostCore = struct {
        refs: protocol.RefCount = protocol.RefCount.init(1),
        state: std.atomic.Value(State) = std.atomic.Value(State).init(.idle),

        mutex: OrderedMutex(1) = .{},
        watchdog_cond: std.Thread.Condition = .{},
        watchdog_thread: ?std.Thread = null,
        watchdog_stop: bool = false,
        watchdog_done: bool = false,
        watchdog_done_cond: std.Thread.Condition = .{},
        watchdog_waiting_deadline_ms: u64 = 0,
        host_alive: bool = true,

        notify_in_flight: u32 = 0,
        notify_cond: std.Thread.Condition = .{},

        session: ?*WorkerSession = null,
        session_gen: u64 = 0,
        detached_workers: u32 = 0,
        metadata_cache: oembed.SharedMetadataCache = oembed.SharedMetadataCache.init(bg_alloc),

        next_id: u64 = 1,

        active_req_id: u64 = 0,
        active_deadline_ms: u64 = 0,
        active_claimed: bool = true,
        active_is_stop: bool = false,

        completed: ?Completed = null,
        notify_ctx: ?*anyopaque = null,
        notify_fn: ?NotifyFn = null,
        shared_handle: ?*SharedHandle = null,

        reg_snapshot: ?*worker.RegSnapshot = null,

        fn retain(self: *HostCore) *HostCore {
            self.refs.retain();
            return self;
        }

        fn release(self: *HostCore) void {
            if (self.refs.release()) {
                if (self.completed) |*old| old.deinit();
                if (self.reg_snapshot) |regs| regs.release();
                if (self.shared_handle) |h| h.release();
                self.metadata_cache.deinit();
                bg_alloc.destroy(self);
            }
        }

        fn finishNotify(self: *HostCore, cb: ?NotifyFn, ctx: ?*anyopaque, req_id: u64) void {
            const notify = cb orelse return;
            const user = ctx orelse return;
            notify(user, req_id);
            self.mutex.lock();
            self.notify_in_flight -= 1;
            if (self.notify_in_flight == 0) self.notify_cond.broadcast();
            self.mutex.unlock();
        }

        const NotifyPair = struct {
            cb: ?NotifyFn = null,
            ctx: ?*anyopaque = null,
        };

        fn completeLocked(self: *HostCore, req_id: u64, outcome: Outcome, may_have_arrived: bool) NotifyPair {
            if (self.completed) |*old| old.deinit();
            self.completed = .{
                .request_id = req_id,
                .outcome = outcome,
                .request_may_have_arrived = may_have_arrived,
            };
            self.state.store(.idle, .release);
            if (self.host_alive and self.notify_fn != null and self.notify_ctx != null) {
                self.notify_in_flight += 1;
                return .{ .cb = self.notify_fn, .ctx = self.notify_ctx };
            }
            return .{};
        }

        const DetachedSession = struct {
            session: *WorkerSession,
            thread: ?std.Thread = null,
            finished: bool = false,
            dropped_pending: ?PendingWork = null,

            fn cleanup(self: *DetachedSession) void {
                if (self.dropped_pending) |*p| p.deinit();
                if (self.thread) |t| {
                    if (self.finished) t.join() else t.detach();
                }
                self.session.release();
            }
        };

        /// Detaches `s` under `self.mutex` using canonical `self.mutex -> s.mutex` lock order
        /// and returns all OS handles and heap objects for teardown outside every mutex.
        fn detachSessionLocked(self: *HostCore, s: *WorkerSession, request_stop: bool) DetachedSession {
            s.mutex.lock();
            const already_done = s.done;
            if (request_stop) {
                s.stop = true;
                s.stop_req_id = null;
            }
            const dropped_pending = if (request_stop) blk: {
                const p = s.pending;
                s.pending = null;
                break :blk p;
            } else null;
            if (!already_done) {
                s.detached = true;
                if (!s.counted_detached) {
                    s.counted_detached = true;
                    self.detached_workers +|= 1;
                }
                if (request_stop) s.cond.signal();
            } else {
                s.detached = true;
            }
            const thr = s.thread;
            s.thread = null;
            s.mutex.unlock();
            return .{
                .session = s,
                .thread = thr,
                .finished = already_done,
                .dropped_pending = dropped_pending,
            };
        }

        fn publishCompletion(
            self: *HostCore,
            req_id: u64,
            generation: u64,
            outcome_in: Outcome,
        ) void {
            var outcome = outcome_in;
            var notify_pair: NotifyPair = .{};
            var drop_outcome = false;
            var stopped_session: ?DetachedSession = null;

            self.mutex.lock();
            if (self.host_alive and self.active_req_id == req_id and !self.active_claimed and self.session_gen == generation) {
                self.active_claimed = true;
                self.active_deadline_ms = 0;
                if (outcome == .stopped) {
                    if (self.session) |s| {
                        if (s.generation == generation) {
                            self.session = null;
                            stopped_session = self.detachSessionLocked(s, false);
                        }
                    }
                }
                notify_pair = self.completeLocked(req_id, outcome, false);
            } else {
                drop_outcome = true;
            }
            self.mutex.unlock();

            if (stopped_session) |*det| {
                // Worker thread itself publishes `.stopped`; detach handle instead of self-joining.
                det.finished = false;
                det.cleanup();
            }
            if (drop_outcome) outcome.deinit();
            self.finishNotify(notify_pair.cb, notify_pair.ctx, req_id);
        }
    };

    const TestOverrides = if (builtin.is_test) struct {
        state: ?State = null,
    } else void;

    core: ?*HostCore = null,
    test_overrides: TestOverrides = if (builtin.is_test) .{} else {},

    pub fn setTestState(self: *AsyncClient, next: ?State) void {
        if (!builtin.is_test) @compileError("test-only");
        self.test_overrides.state = next;
    }

    fn ensureCore(self: *AsyncClient) !*HostCore {
        if (self.core) |c| return c;
        const c = try bg_alloc.create(HostCore);
        c.* = .{};
        self.core = c;
        return c;
    }

    pub fn configureNotifier(self: *AsyncClient, ctx: ?*anyopaque, cb: ?NotifyFn) !void {
        const c = try self.ensureCore();
        c.mutex.lock();
        defer c.mutex.unlock();
        c.notify_ctx = ctx;
        c.notify_fn = cb;
        if (ctx == null or cb == null) {
            while (c.notify_in_flight != 0) c.mutex.wait(&c.notify_cond);
        }
    }

    pub fn setSharedHandle(self: *AsyncClient, handle: ?*SharedHandle) !void {
        const c = try self.ensureCore();
        const retained = if (handle) |h| h.retain() else null;
        c.mutex.lock();
        const prev = c.shared_handle;
        c.shared_handle = retained;
        c.mutex.unlock();
        if (prev) |old| old.release();
    }

    pub fn setRegistrations(self: *AsyncClient, entries: []const domain.reaction.Registration) !void {
        const c = try self.ensureCore();
        const next = try worker.RegSnapshot.create(bg_alloc, entries);
        c.mutex.lock();
        const prev = c.reg_snapshot;
        c.reg_snapshot = next;
        c.mutex.unlock();
        if (prev) |old| old.release();
    }

    pub fn isActive(self: *const AsyncClient) bool {
        if (builtin.is_test) {
            if (self.test_overrides.state) |st| return st == .active;
        }
        const c = self.core orelse return false;
        return c.state.load(.acquire) == .active;
    }

    pub fn isStopping(self: *const AsyncClient) bool {
        if (builtin.is_test) {
            if (self.test_overrides.state) |st| return st == .stopping;
        }
        const c = self.core orelse return false;
        return c.state.load(.acquire) == .stopping;
    }

    pub fn isWorkerRunning(self: *const AsyncClient) bool {
        if (!builtin.is_test) @compileError("test-only");
        const c = self.core orelse return false;
        c.mutex.lock();
        defer c.mutex.unlock();
        return c.session != null;
    }

    /// Cooperatively aborts any in-flight async WinHTTP oEmbed request (worker retains sole handle ownership).
    pub fn abortActiveHttp(self: *AsyncClient) void {
        const c = self.core orelse return;
        c.mutex.lock();
        if (c.session) |s| s.cancel.abort();
        c.mutex.unlock();
    }

    pub fn cancelActiveForQuit(self: *AsyncClient) void {
        const c = self.core orelse return;
        c.mutex.lock();
        if (c.session) |s| s.cancel.abort();
        if (!c.active_claimed and !c.active_is_stop) {
            const quit_deadline = protocol.nowMs() +| spec_constants.worker_quit_cancel_ms;
            c.active_deadline_ms = if (c.active_deadline_ms == 0)
                quit_deadline
            else
                @min(c.active_deadline_ms, quit_deadline);
            c.watchdog_cond.signal();
        }
        c.mutex.unlock();
    }

    fn ensureThreadsLocked(c: *HostCore) !*WorkerSession {
        if (c.watchdog_thread == null) {
            c.watchdog_stop = false;
            c.watchdog_done = false;
            _ = c.retain();
            errdefer c.release();
            c.watchdog_thread = try std.Thread.spawn(.{}, watchdogMain, .{c});
        }
        if (c.session) |s| return s;
        if (c.detached_workers >= max_detached_workers) return error.WorkerThreadLimitExceeded;
        c.session_gen +|= 1;
        const s = try bg_alloc.create(WorkerSession);
        errdefer bg_alloc.destroy(s);
        _ = c.retain();
        errdefer c.release();
        s.* = .{ .core = c, .generation = c.session_gen };
        s.thread = try std.Thread.spawn(.{}, workerMain, .{s});
        c.session = s;
        return s;
    }

    pub fn submitTypedWithEpoch(
        self: *AsyncClient,
        req: protocol.TypedRequest,
        cancel_epoch: ?u32,
    ) !u64 {
        if (builtin.is_test) {
            if (self.test_overrides.state) |st| {
                if (st != .idle) return error.WorkerBusy;
            }
        }
        const c = try self.ensureCore();
        c.mutex.lock();
        defer c.mutex.unlock();

        if (c.state.load(.acquire) != .idle) return error.WorkerBusy;
        if (c.completed) |*old| {
            old.deinit();
            c.completed = null;
        }

        const mode = req.mode();
        const now = protocol.nowMs();
        const work_deadline = now +| protocol.Mode.deadlineMsFor(req);
        var owned = try protocol.OwnedRequest.clone(bg_alloc, req, work_deadline, cancel_epoch);
        errdefer owned.deinit();

        const session = try ensureThreadsLocked(c);
        const reg_snapshot: ?*worker.RegSnapshot = if (mode.requiresReactionRegistry())
            (if (c.reg_snapshot) |regs| regs.retain() else null)
        else
            null;
        const shared_ref = if (c.shared_handle) |h| h.retain() else null;

        const req_id = c.next_id;
        c.next_id +|= 1;

        const next_deadline = work_deadline +| spec_constants.worker_watchdog_slack_ms;
        c.active_req_id = req_id;
        c.active_deadline_ms = next_deadline;
        c.active_claimed = false;
        c.active_is_stop = false;
        c.state.store(.active, .release);

        session.mutex.lock();
        session.cancel.reset();
        session.pending = .{
            .request_id = req_id,
            .generation = session.generation,
            .owned = owned,
            .shared_handle = shared_ref,
            .reg_snapshot = reg_snapshot,
        };
        session.cond.signal();
        session.mutex.unlock();

        if (c.watchdog_waiting_deadline_ms == 0 or next_deadline < c.watchdog_waiting_deadline_ms) {
            c.watchdog_cond.signal();
        }
        return req_id;
    }

    pub fn submitStop(self: *AsyncClient) !?u64 {
        const c = self.core orelse return null;
        var req_id: u64 = 0;

        {
            c.mutex.lock();
            defer c.mutex.unlock();

            if (c.state.load(.acquire) != .idle) return error.WorkerBusy;
            const session = c.session orelse return null;
            if (c.completed) |*old| {
                old.deinit();
                c.completed = null;
            }
            req_id = c.next_id;
            c.next_id +|= 1;
            const now = protocol.nowMs();

            c.active_req_id = req_id;
            c.active_deadline_ms = now +| spec_constants.worker_stop_deadline_ms;
            c.active_claimed = false;
            c.active_is_stop = true;
            c.state.store(.stopping, .release);

            session.cancel.abort();

            session.mutex.lock();
            session.stop = true;
            session.stop_req_id = req_id;
            session.cond.signal();
            session.mutex.unlock();

            c.watchdog_cond.signal();
        }
        return req_id;
    }

    pub fn takeResultInto(self: *AsyncClient, request_id: u64, out: *Completed) bool {
        const c = self.core orelse return false;
        c.mutex.lock();
        defer c.mutex.unlock();
        const done = c.completed orelse return false;
        if (done.request_id != request_id) return false;
        out.* = done;
        c.completed = null;
        return true;
    }

    fn joinSessionBounded(c: *HostCore, s: *WorkerSession, deadline_ms: u64) void {
        s.mutex.lock();
        while (!s.done) {
            const now = protocol.nowMs();
            if (now >= deadline_ms) break;
            const wait_ns = (deadline_ms - now) *| std.time.ns_per_ms;
            s.mutex.timedWait(&s.done_cond, wait_ns) catch {};
        }
        s.mutex.unlock();

        // Canonical lock order `c.mutex -> s.mutex` guarantees `c.detached_workers`
        // is incremented BEFORE `workerMain` can observe `s.counted_detached == true`.
        c.mutex.lock();
        var detached = c.detachSessionLocked(s, false);
        c.mutex.unlock();
        detached.cleanup();
    }

    pub fn deinit(self: *AsyncClient) void {
        const c = self.core orelse return;
        self.core = null;
        // Single bounded shutdown budget covering watchdog join + active session teardown (strictly <= 1.5s).
        const shutdown_deadline = protocol.nowMs() +| worker_shutdown_wait_ms;

        var wt: ?std.Thread = null;
        var session_to_stop: ?*WorkerSession = null;
        var dropped_pending: ?PendingWork = null;

        c.mutex.lock();
        c.host_alive = false;
        c.watchdog_stop = true;
        c.active_claimed = true;
        c.active_deadline_ms = 0;
        c.notify_fn = null;
        c.notify_ctx = null;
        wt = c.watchdog_thread;
        c.watchdog_thread = null;
        session_to_stop = c.session;
        c.session = null;
        if (session_to_stop) |s| {
            // Signal the worker to stop in parallel with the watchdog (canonical `c.mutex -> s.mutex`).
            s.mutex.lock();
            s.stop = true;
            s.stop_req_id = null;
            if (s.pending) |p| {
                dropped_pending = p;
                s.pending = null;
            }
            s.cond.signal();
            s.mutex.unlock();
            s.cancel.abort();
        }
        c.state.store(.idle, .release);
        var dropped_completed: ?Completed = null;
        if (c.completed) |old| {
            dropped_completed = old;
            c.completed = null;
        }
        if (c.shared_handle) |h| {
            _ = h.state.bumpCancelEpoch();
        }
        c.watchdog_cond.signal();
        // Wait for any in-flight `notify_fn(notify_ctx, ...)` (leaf EventQueue lock + PostMessageW only)
        // so `notify_ctx` is never accessed after `deinit()` returns.
        while (c.notify_in_flight != 0) c.mutex.wait(&c.notify_cond);
        c.mutex.unlock();
        if (dropped_pending) |*p| p.deinit();
        if (dropped_completed) |*old| old.deinit();

        if (wt) |t| {
            c.mutex.lock();
            while (!c.watchdog_done) {
                const now = protocol.nowMs();
                if (now >= shutdown_deadline) break;
                const wait_ns = (shutdown_deadline - now) *| std.time.ns_per_ms;
                c.mutex.timedWait(&c.watchdog_done_cond, wait_ns) catch {};
            }
            const wd_done = c.watchdog_done;
            c.mutex.unlock();
            if (wd_done) t.join() else t.detach();
        }
        if (session_to_stop) |s| joinSessionBounded(c, s, shutdown_deadline);

        c.release();
    }

    fn watchdogMain(c: *HostCore) void {
        setCurrentThreadName("ChatPalette.Watchdog");
        defer {
            c.mutex.lock();
            c.watchdog_done = true;
            c.watchdog_done_cond.broadcast();
            c.mutex.unlock();
            c.release();
        }
        while (true) {
            var timed_out_id: u64 = 0;
            var detached_session: ?HostCore.DetachedSession = null;

            c.mutex.lock();
            if (c.watchdog_stop) {
                c.watchdog_waiting_deadline_ms = 0;
                c.mutex.unlock();
                return;
            }
            if (c.active_claimed or c.active_deadline_ms == 0) {
                c.watchdog_waiting_deadline_ms = 0;
                c.mutex.wait(&c.watchdog_cond);
                c.mutex.unlock();
                continue;
            }
            const now = protocol.nowMs();
            if (now < c.active_deadline_ms) {
                c.watchdog_waiting_deadline_ms = c.active_deadline_ms;
                const wait_ns = (c.active_deadline_ms - now) *| std.time.ns_per_ms;
                c.mutex.timedWait(&c.watchdog_cond, wait_ns) catch {};
                c.watchdog_waiting_deadline_ms = 0;
                c.mutex.unlock();
                continue;
            }

            c.active_claimed = true;
            c.active_deadline_ms = 0;
            timed_out_id = c.active_req_id;
            const is_stop = c.active_is_stop;

            if (c.session) |s| {
                s.cancel.abort();
                c.session = null;
                detached_session = c.detachSessionLocked(s, true);
            }
            if (!is_stop) {
                if (c.shared_handle) |h| {
                    _ = h.state.bumpCancelEpoch();
                }
            }
            const notify_pair = c.completeLocked(
                timed_out_id,
                if (is_stop) .stopped else .{ .failed = error.WorkerTimeout },
                !is_stop,
            );
            c.mutex.unlock();

            if (detached_session) |*det| {
                det.finished = false;
                det.cleanup();
            }
            c.finishNotify(notify_pair.cb, notify_pair.ctx, timed_out_id);
        }
    }

    fn workerMain(session: *WorkerSession) void {
        setCurrentThreadName("ChatPalette.Worker");
        var worker_inst: ?worker.Worker = null;
        var arena = std.heap.ArenaAllocator.init(bg_alloc);
        defer {
            arena.deinit();
            if (worker_inst) |*w| w.deinit();

            session.mutex.lock();
            const was_counted_detached = session.counted_detached;
            if (!session.done) {
                session.done = true;
                session.done_cond.broadcast();
            }
            session.mutex.unlock();

            if (was_counted_detached) {
                session.core.mutex.lock();
                if (session.core.detached_workers > 0) session.core.detached_workers -= 1;
                session.core.mutex.unlock();
            }
            session.release();
        }

        while (true) {
            var work: ?PendingWork = null;
            var stop_id: ?u64 = null;

            session.mutex.lock();
            while (session.pending == null and !session.stop and !session.detached) {
                session.mutex.wait(&session.cond);
            }
            if (session.detached) {
                const dropped = session.pending;
                session.pending = null;
                session.mutex.unlock();
                if (dropped) |p| {
                    var owned_p = p;
                    owned_p.deinit();
                }
                break;
            }
            if (session.pending) |p| {
                work = p;
                session.pending = null;
            } else if (session.stop) {
                stop_id = session.stop_req_id;
                session.stop_req_id = null;
                session.mutex.unlock();
                if (worker_inst) |*w| {
                    w.deinit();
                    worker_inst = null;
                }
                _ = arena.reset(.free_all);
                // Mark done before publishing `.stopped` so normal stop does not falsely
                // count this exiting thread against `detached_workers`.
                session.mutex.lock();
                session.done = true;
                session.done_cond.broadcast();
                session.mutex.unlock();
                if (stop_id) |id| {
                    session.core.publishCompletion(id, session.generation, .stopped);
                }
                break;
            }
            session.mutex.unlock();

            if (work) |*w| {
                defer w.deinit();
                defer _ = arena.reset(if (arena.queryCapacity() > 256 * 1024) .free_all else .retain_capacity);

                var outcome = runWork(session, &worker_inst, arena.allocator(), w);

                session.mutex.lock();
                const is_detached = session.detached;
                session.mutex.unlock();
                if (is_detached) {
                    outcome.deinit();
                    break;
                }
                session.core.publishCompletion(w.request_id, w.generation, outcome);
            }
        }
    }

    fn runWork(
        session: *WorkerSession,
        worker_slot: *?worker.Worker,
        scratch: Allocator,
        w: *const PendingWork,
    ) Outcome {
        if (worker_slot.* == null) {
            var created = worker.Worker.init() catch |err| return .{ .failed = err };
            created.metadata_cache = &session.core.metadata_cache;
            created.oembed_cancel = &session.cancel;
            worker_slot.* = created;
        }
        const inst = &(worker_slot.*.?);
        const req = w.owned.req;

        if (req.mode().requiresReactionRegistry()) {
            inst.setRegistrationSnapshot(w.reg_snapshot) catch return .{ .failed = error.WorkerRegistrationSyncFailed };
        }

        const shared_ptr: ?*SharedState = if (w.shared_handle) |h| &h.state else null;
        const reply = inst.handle(
            bg_alloc,
            scratch,
            req,
            w.owned.deadline,
            shared_ptr,
            w.owned.cancel_epoch,
        ) catch |err| return .{ .failed = err };
        return .{ .reply = reply };
    }
};

test "oembed.splitPhaseTimeouts bounds 4 phases to total budget and CancelSlot signals abort cooperatively" {
    const t = std.testing;
    const p = oembed.splitPhaseTimeouts(8000);
    try t.expectEqual(@as(i32, 8000), p.resolve + p.connect + p.send + p.receive);
    const small = oembed.splitPhaseTimeouts(1000);
    try t.expectEqual(@as(i32, 1000), small.resolve + small.connect + small.send + small.receive);
    const capped = oembed.splitPhaseTimeouts(99_000);
    try t.expectEqual(@as(i32, 8000), capped.resolve + capped.connect + capped.send + capped.receive);

    var slot: oembed.CancelSlot = .{};
    var op: oembed.AsyncOp = .{};
    try t.expect(slot.attach(&op));
    slot.abort();
    try t.expect(slot.isAborted());
    try t.expect(op.cancelled);
    slot.detach(&op);
    try t.expect(!slot.attach(&op));
    slot.reset();
    try t.expect(!slot.isAborted());
    op = .{};
    try t.expect(slot.attach(&op));
    slot.detach(&op);
}
