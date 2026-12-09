//! Typed `HostCommand` / `HostQuery` split on `HostPort`, lock-free `WH_KEYBOARD_LL`
//! shortcut ring, and coalesced `PostMessageW`-backed thread-safe `EventQueue`.
const std = @import("std");
const ui_contract = @import("ui_contract");
const windows = @import("desktop_win");
const win = windows.api;
const OrderedMutex = windows.core.sync.OrderedMutex;
const shortcuts = @import("shortcuts.zig");

pub const wm_host_event = ui_contract.wm_host_event;

/// Strongly-typed reaction workflow generation token (cannot be confused with `operations.QueueGen`).
pub const ReactionGen = enum(u64) {
    initial = 0,
    _,

    pub fn next(self: ReactionGen) ReactionGen {
        return @enumFromInt(@intFromEnum(self) +% 1);
    }
};

pub const ReactionChoice = struct {
    kind: u8,
    count: u32,
    interval: u32,
};

/// Events enqueued via `EventQueue.push` / `pushFromWorker` (shortcuts use the lock-free `ShortcutRing`).
pub const QueuedEvent = union(enum) {
    drain,
    advance_reaction: ReactionGen,
    popup_closed,
    stop_reaction,
    worker_done: u64,
};

pub const HostEvent = union(enum) {
    drain,
    advance_reaction: ReactionGen,
    popup_closed,
    stop_reaction,
    shortcut: shortcuts.Event,
    worker_done: u64,
};

/// Fixed-size lock-free SPSC ring buffer for `WH_KEYBOARD_LL` shortcut events.
/// Producer (`WH_KEYBOARD_LL` callback) never acquires a mutex or allocates heap memory;
/// consumer (`drainHostEvents` on the GUI thread) drains events in FIFO order.
pub const ShortcutRing = struct {
    pub const capacity: usize = 16;
    const mask: usize = capacity - 1;

    slots: [capacity]shortcuts.Event = undefined,
    head: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    tail: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    pub fn push(self: *ShortcutRing, ev: shortcuts.Event) bool {
        const tail = self.tail.load(.monotonic);
        const head = self.head.load(.acquire);
        if (tail -% head >= capacity) return false;
        self.slots[tail & mask] = ev;
        self.tail.store(tail +% 1, .release);
        return true;
    }

    pub fn pop(self: *ShortcutRing) ?shortcuts.Event {
        const head = self.head.load(.monotonic);
        const tail = self.tail.load(.acquire);
        if (head == tail) return null;
        const ev = self.slots[head & mask];
        self.head.store(head +% 1, .release);
        return ev;
    }

    pub fn isEmpty(self: *const ShortcutRing) bool {
        return self.head.load(.acquire) == self.tail.load(.acquire);
    }

    pub fn clear(self: *ShortcutRing) void {
        const tail = self.tail.load(.acquire);
        self.head.store(tail, .release);
    }
};

pub const EventQueue = struct {
    mutex: OrderedMutex(0) = .{},
    drain_pending: bool = false,
    advance_reaction: ?ReactionGen = null,
    /// Single completion slot matching `HostCore.completed` (at most 1 in-flight request).
    worker_done: ?u64 = null,
    /// Lock-free SPSC shortcut ring populated from `WH_KEYBOARD_LL` without acquiring `mutex`.
    shortcut_ring: ShortcutRing = .{},
    stop_pending_atomic: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    popup_closed_atomic: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    host_window_atomic: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    detached: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    wakeup_posted_atomic: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn clearLocked(self: *EventQueue) void {
        self.drain_pending = false;
        self.advance_reaction = null;
        self.worker_done = null;
        self.shortcut_ring.clear();
        self.stop_pending_atomic.store(false, .release);
        self.popup_closed_atomic.store(false, .release);
        self.wakeup_posted_atomic.store(false, .release);
    }

    fn resolveTarget(self: *const EventQueue, explicit_window: win.HWND) win.HWND {
        if (explicit_window != null) return explicit_window;
        const addr = self.host_window_atomic.load(.acquire);
        return if (addr != 0) @ptrFromInt(addr) else null;
    }

    pub fn deinit(self: *EventQueue) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.clearLocked();
        self.host_window_atomic.store(0, .release);
        self.detached.store(true, .release);
    }

    /// Marks the delivered `wm_host_event` message as consumed so any event queued while dispatching
    /// (including inside a nested modal/menu loop entered from `drainHostEvents`) posts a fresh wakeup.
    pub fn acknowledgeWakeupMessage(self: *EventQueue) void {
        self.wakeup_posted_atomic.store(false, .release);
    }

    pub fn attachWindow(self: *EventQueue, hwnd: win.HWND) void {
        var post_hwnd: win.HWND = null;
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.host_window_atomic.store(if (hwnd) |h| @intFromPtr(h) else 0, .release);
            self.detached.store(false, .release);
            if (hwnd != null and !self.isEmptyLocked() and !self.wakeup_posted_atomic.swap(true, .acq_rel)) {
                post_hwnd = hwnd;
            }
        }
        if (post_hwnd != null) {
            if (win.PostMessageW(post_hwnd, wm_host_event, 0, 0) == 0) {
                self.wakeup_posted_atomic.store(false, .release);
            }
        }
    }

    pub fn detachWindow(self: *EventQueue) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.detached.store(true, .release);
        self.host_window_atomic.store(0, .release);
        self.wakeup_posted_atomic.store(false, .release);
    }

    fn postWakeup(self: *EventQueue, target: win.HWND) bool {
        if (self.detached.load(.acquire) or target == null) return false;
        if (self.wakeup_posted_atomic.swap(true, .seq_cst)) return true;
        if (self.detached.load(.acquire)) {
            self.wakeup_posted_atomic.store(false, .seq_cst);
            return false;
        }
        if (win.PostMessageW(target, wm_host_event, 0, 0) != 0) return true;
        self.wakeup_posted_atomic.store(false, .seq_cst);
        return false;
    }

    fn isEmptyLocked(self: *const EventQueue) bool {
        return !self.drain_pending and
            self.advance_reaction == null and
            self.worker_done == null and
            !self.stop_pending_atomic.load(.seq_cst) and
            !self.popup_closed_atomic.load(.seq_cst) and
            self.shortcut_ring.isEmpty();
    }

    /// Fully lock-free enqueue for `WH_KEYBOARD_LL` callbacks: zero mutex, zero heap allocation,
    /// coalesced single `PostMessageW(host_hwnd, wm_host_event, 0, 0)` wakeup across normal and nested loops.
    pub fn pushShortcutLockFree(self: *EventQueue, explicit_window: win.HWND, ev: shortcuts.Event) bool {
        var accepted = true;
        if (ev.action == .stop) {
            self.stop_pending_atomic.store(true, .seq_cst);
        } else {
            accepted = self.shortcut_ring.push(ev);
        }
        _ = self.postWakeup(self.resolveTarget(explicit_window));
        return accepted;
    }

    fn mergeLocked(self: *EventQueue, event: QueuedEvent) void {
        switch (event) {
            .drain => self.drain_pending = true,
            .popup_closed => self.popup_closed_atomic.store(true, .seq_cst),
            .stop_reaction => self.stop_pending_atomic.store(true, .seq_cst),
            .advance_reaction => |generation| self.advance_reaction = generation,
            .worker_done => |request_id| self.worker_done = request_id,
        }
    }

    fn pushInternal(self: *EventQueue, explicit_window: win.HWND, event: QueuedEvent) bool {
        var target: win.HWND = null;
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.mergeLocked(event);
            target = self.resolveTarget(explicit_window);
        }
        if (target == null) return true;
        return self.postWakeup(target);
    }

    /// GUI-thread event enqueue with coalesced `wm_host_event` delivery (works identically in main and nested loops).
    pub fn push(self: *EventQueue, host_window: win.HWND, event: QueuedEvent) bool {
        return self.pushInternal(host_window, event);
    }

    /// Thread-safe enqueue for background worker threads: never touches GUI-only `App` state.
    pub fn pushFromWorker(self: *EventQueue, event: QueuedEvent) void {
        _ = self.pushInternal(null, event);
    }

    pub fn hasPending(self: *EventQueue) bool {
        if (self.stop_pending_atomic.load(.seq_cst) or
            self.popup_closed_atomic.load(.seq_cst) or
            !self.shortcut_ring.isEmpty()) return true;
        self.mutex.lock();
        defer self.mutex.unlock();
        return !self.isEmptyLocked();
    }

    pub fn pop(self: *EventQueue) ?HostEvent {
        var repost_target: win.HWND = null;
        const next: ?HostEvent = blk_locked: {
            self.mutex.lock();
            defer self.mutex.unlock();
            const item: ?HostEvent = blk: {
                if (self.stop_pending_atomic.swap(false, .seq_cst)) {
                    break :blk .stop_reaction;
                }
                if (self.worker_done) |request_id| {
                    self.worker_done = null;
                    break :blk .{ .worker_done = request_id };
                }
                if (self.popup_closed_atomic.swap(false, .seq_cst)) {
                    break :blk .popup_closed;
                }
                if (self.advance_reaction) |generation| {
                    self.advance_reaction = null;
                    break :blk .{ .advance_reaction = generation };
                }
                if (self.shortcut_ring.pop()) |ev| {
                    break :blk .{ .shortcut = ev };
                }
                if (self.drain_pending) {
                    self.drain_pending = false;
                    break :blk .drain;
                }
                break :blk null;
            };
            if (self.isEmptyLocked()) {
                // Dekker clear-then-recheck: if WH_KEYBOARD_LL pushed lock-free right before store(false),
                // re-observing non-empty guarantees a fresh wakeup is posted so no event is ever stranded.
                self.wakeup_posted_atomic.store(false, .seq_cst);
                if (!self.isEmptyLocked()) {
                    repost_target = self.resolveTarget(null);
                }
            }
            break :blk_locked item;
        };
        if (repost_target != null) _ = self.postWakeup(repost_target);
        return next;
    }

    pub fn clearReconcile(self: *EventQueue) void {
        if (self.popup_closed_atomic.load(.acquire)) {
            self.popup_closed_atomic.store(false, .release);
        }
    }

    pub fn clear(self: *EventQueue) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.clearLocked();
    }
};

pub const ConfirmDialogRequest = struct {
    parent: win.HWND,
    text: [:0]const u16,
    title: [:0]const u16,
    flags: win.UINT,
};

/// Void host commands (one-way side-effect actions from screens to `App`).
pub const HostCommand = union(enum) {
    // Palette commands
    palette_insert: usize,
    palette_stop,
    palette_support: win.HWND,
    palette_reaction_menu: win.HWND,
    palette_mode: bool,
    palette_profile: usize,
    palette_reaction: struct {
        choice: ReactionChoice,
        save_defaults: bool,
    },
    palette_key_capture: bool,

    // Palette-hosted library editor / popup commands
    library_start_channel_lookup: []const u8,
    library_popup: bool,
    library_editor_state: struct {
        open: bool,
        owner: win.HWND = null,
    },

    // Cross-screen events & nested menu loops
    request_stop_reaction,
    nested_loop: bool,
};

/// Synchronous boolean queries / confirmations from screens to `App`.
pub const HostQuery = union(enum) {
    library_changed,
    library_edit_allowed,
    library_start_channel_verify: struct {
        editor_window: win.HWND,
        editor_generation: u64,
        target_id: []const u8,
        display_name: []const u8,
    },
    library_confirm: ConfirmDialogRequest,
    shortcut_save: struct {
        keys: [shortcuts.action_count][]const u8,
    },
    shortcut_confirm: ConfirmDialogRequest,
};

/// Reusable non-generic one-way event bridge for child tabs and controllers.
pub fn EventPort(comptime Event: type) type {
    return struct {
        ctx: *anyopaque,
        dispatch: *const fn (*anyopaque, Event) void,

        pub fn send(self: @This(), event: Event) void {
            self.dispatch(self.ctx, event);
        }
    };
}

/// Reusable non-generic typed action/query bridge for modal editors and controllers.
pub fn ActionPort(comptime Action: type, comptime Ret: type) type {
    return struct {
        ctx: *anyopaque,
        dispatch: *const fn (*anyopaque, Action) Ret,

        pub fn call(self: @This(), action: Action) Ret {
            return self.dispatch(self.ctx, action);
        }
    };
}

/// Non-generic host port separating void commands (`send`) from typed boolean queries (`query` / `tryQuery`).
pub const HostPort = struct {
    context: *anyopaque,
    command_fn: *const fn (*anyopaque, HostCommand) void,
    query_fn: ?*const fn (*anyopaque, HostQuery) bool = null,

    pub fn send(self: HostPort, command: HostCommand) void {
        self.command_fn(self.context, command);
    }

    pub fn query(self: HostPort, q: HostQuery) bool {
        if (self.query_fn) |f| return f(self.context, q);
        return false;
    }

    pub fn tryQuery(self: HostPort, q: HostQuery) ?bool {
        if (self.query_fn) |f| return f(self.context, q);
        return null;
    }
};

test "EventQueue coalesces idempotent events without overflow in priority order" {
    const t = std.testing;
    var queue: EventQueue = .{};
    defer queue.deinit();
    try t.expect(queue.pop() == null);

    // Flood with 1,000 non-worker events before pushing worker_done; nothing overflows or drops.
    for (0..1000) |i| {
        try t.expect(queue.push(null, .drain));
        try t.expect(queue.push(null, .{ .advance_reaction = @enumFromInt(i) }));
        try t.expect(queue.push(null, .popup_closed));
    }
    try t.expect(queue.push(null, .{ .worker_done = 42 }));
    try t.expect(queue.push(null, .stop_reaction));

    // Priority order: stop_reaction -> worker_done -> popup_closed -> advance_reaction -> drain.
    try t.expectEqual(HostEvent.stop_reaction, queue.pop().?);
    try t.expectEqual(@as(u64, 42), queue.pop().?.worker_done);
    try t.expectEqual(HostEvent.popup_closed, queue.pop().?);
    try t.expectEqual(@as(ReactionGen, @enumFromInt(999)), queue.pop().?.advance_reaction);
    try t.expectEqual(HostEvent.drain, queue.pop().?);
    try t.expect(queue.pop() == null);
}
