//! Role-split host sinks (`PaletteSink`, `ManagementSink`, `EventSink`) and kernel-event-backed
//! thread-safe coalescing `EventQueue` for single-level Desktop message loops.
const std = @import("std");
const windows = @import("desktop_win");
const win = windows.api;

pub const wm_host_event = windows.app_msg.host_event;

pub const ReactionChoice = struct {
    kind: u8,
    count: u32,
    interval: u32,
};

pub const HostEvent = union(enum) {
    drain,
    advance_reaction: u64,
    popup_closed,
    present_reaction_progress,
    stop_reaction,
    worker_done: u64,
    executable_hash_done,
    recall_manager,
    recall_shortcut_editor,
    sync_buttons,
};

pub const EventQueue = struct {
    const Flags = packed struct(u8) {
        drain: bool = false,
        popup_closed: bool = false,
        present_reaction_progress: bool = false,
        stop_reaction: bool = false,
        executable_hash_done: bool = false,
        recall_manager: bool = false,
        recall_shortcut_editor: bool = false,
        sync_buttons: bool = false,

        fn any(self: Flags) bool {
            return @as(u8, @bitCast(self)) != 0;
        }
    };

    mutex: std.Thread.Mutex = .{},
    pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    main_loop_active: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    nested_loops: u32 = 0,
    flags: Flags = .{},
    advance_reaction: ?u64 = null,
    worker_done: ?u64 = null,
    host_window: win.HWND = null,
    wake_event: win.HANDLE = null,
    wake_signaled: bool = false,
    wakeup_posted: bool = false,

    pub fn init(self: *EventQueue) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.wake_event == null) {
            self.wake_event = win.CreateEventW(null, 0, 0, null) orelse return error.CreateDesktopEvent;
        }
    }

    pub fn deinit(self: *EventQueue) void {
        self.mutex.lock();
        self.flags = .{};
        self.advance_reaction = null;
        self.worker_done = null;
        self.host_window = null;
        self.wake_signaled = false;
        self.wakeup_posted = false;
        self.pending.store(false, .release);
        self.main_loop_active.store(false, .release);
        self.nested_loops = 0;
        const ev = self.wake_event;
        self.wake_event = null;
        self.mutex.unlock();
        if (ev != null) _ = win.CloseHandle(ev);
    }

    pub fn setMainLoopActive(self: *EventQueue, active: bool) void {
        self.main_loop_active.store(active, .release);
    }

    /// Linearizes nested-loop entry with `pushFromWorker` under `self.mutex`, immediately flushing
    /// a coalesced `wm_host_event` if events arrived just before the modal/menu loop started.
    pub fn enterNestedLoop(self: *EventQueue) void {
        var post_hwnd: win.HWND = null;
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.nested_loops += 1;
            if (!self.isEmptyLocked() and !self.wakeup_posted and self.host_window != null) {
                self.wakeup_posted = true;
                post_hwnd = self.host_window;
            }
        }
        if (post_hwnd != null) {
            if (win.PostMessageW(post_hwnd, wm_host_event, 0, 0) == 0) {
                self.mutex.lock();
                self.wakeup_posted = false;
                self.mutex.unlock();
            }
        }
    }

    pub fn leaveNestedLoop(self: *EventQueue) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.nested_loops > 0) self.nested_loops -= 1;
    }

    pub fn clearWakeIfEmpty(self: *EventQueue) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.isEmptyLocked() and self.wake_event != null and self.wake_signaled) {
            self.wake_signaled = false;
            _ = win.ResetEvent(self.wake_event);
        }
    }

    pub fn attachWindow(self: *EventQueue, hwnd: win.HWND) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.host_window = hwnd;
    }

    pub fn detachWindow(self: *EventQueue) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.host_window = null;
    }

    pub fn waitHandle(self: *const EventQueue) ?win.HANDLE {
        return self.wake_event;
    }

    fn isEmptyLocked(self: *const EventQueue) bool {
        return !self.flags.any() and self.advance_reaction == null and self.worker_done == null;
    }

    fn mergeLocked(self: *EventQueue, event: HostEvent) void {
        switch (event) {
            .drain => self.flags.drain = true,
            .popup_closed => self.flags.popup_closed = true,
            .present_reaction_progress => self.flags.present_reaction_progress = true,
            .stop_reaction => self.flags.stop_reaction = true,
            .executable_hash_done => self.flags.executable_hash_done = true,
            .recall_manager => self.flags.recall_manager = true,
            .recall_shortcut_editor => self.flags.recall_shortcut_editor = true,
            .sync_buttons => self.flags.sync_buttons = true,
            .advance_reaction => |generation| self.advance_reaction = generation,
            .worker_done => |request_id| self.worker_done = request_id,
        }
    }

    fn pushInternal(self: *EventQueue, explicit_window: win.HWND, from_worker: bool, event: HostEvent) bool {
        var wake_ev: win.HANDLE = null;
        var post_hwnd: win.HWND = null;
        var gui_loop_fast_path = false;
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.mergeLocked(event);
            self.pending.store(true, .release);
            const main_active = self.main_loop_active.load(.acquire);
            const in_nested = self.nested_loops != 0;
            const needs_post = !main_active or in_nested;
            // GUI-thread events during the normal main loop are drained directly via `hasPending()` before wait.
            gui_loop_fast_path = !from_worker and main_active and !in_nested;
            if (!gui_loop_fast_path and self.wake_event != null) {
                self.wake_signaled = true;
                wake_ev = self.wake_event;
            }
            const target = if (explicit_window != null) explicit_window else self.host_window;
            if ((needs_post or self.wake_event == null) and !self.wakeup_posted and target != null) {
                self.wakeup_posted = true;
                post_hwnd = target;
            }
        }
        if (gui_loop_fast_path and post_hwnd == null) return true;
        var signaled = false;
        if (wake_ev != null) {
            signaled = win.SetEvent(wake_ev) != 0;
        }
        if (post_hwnd != null) {
            if (win.PostMessageW(post_hwnd, wm_host_event, 0, 0) != 0) {
                signaled = true;
            } else {
                self.mutex.lock();
                self.wakeup_posted = false;
                self.mutex.unlock();
            }
        }
        return signaled or (wake_ev == null and post_hwnd == null);
    }

    /// GUI-thread event enqueue: skips kernel SetEvent in the active single-level main loop,
    /// and posts coalesced `wm_host_event` when in a nested modal/menu loop.
    pub fn push(self: *EventQueue, host_window: win.HWND, event: HostEvent) bool {
        return self.pushInternal(host_window, false, event);
    }

    /// Thread-safe enqueue for background worker threads: never touches GUI-only `App` state.
    pub fn pushFromWorker(self: *EventQueue, event: HostEvent) void {
        _ = self.pushInternal(null, true, event);
    }

    /// Lock-free check for pending host events.
    pub fn hasPending(self: *const EventQueue) bool {
        return self.pending.load(.acquire);
    }

    pub fn pop(self: *EventQueue) ?HostEvent {
        self.mutex.lock();
        defer self.mutex.unlock();
        const next: ?HostEvent = blk: {
            if (self.flags.stop_reaction) {
                self.flags.stop_reaction = false;
                break :blk .stop_reaction;
            }
            if (self.worker_done) |request_id| {
                self.worker_done = null;
                break :blk .{ .worker_done = request_id };
            }
            if (self.flags.executable_hash_done) {
                self.flags.executable_hash_done = false;
                break :blk .executable_hash_done;
            }
            if (self.flags.popup_closed) {
                self.flags.popup_closed = false;
                break :blk .popup_closed;
            }
            if (self.flags.recall_shortcut_editor) {
                self.flags.recall_shortcut_editor = false;
                break :blk .recall_shortcut_editor;
            }
            if (self.flags.recall_manager) {
                self.flags.recall_manager = false;
                break :blk .recall_manager;
            }
            if (self.flags.present_reaction_progress) {
                self.flags.present_reaction_progress = false;
                break :blk .present_reaction_progress;
            }
            if (self.advance_reaction) |generation| {
                self.advance_reaction = null;
                break :blk .{ .advance_reaction = generation };
            }
            if (self.flags.drain) {
                self.flags.drain = false;
                break :blk .drain;
            }
            if (self.flags.sync_buttons) {
                self.flags.sync_buttons = false;
                break :blk .sync_buttons;
            }
            break :blk null;
        };
        if (self.isEmptyLocked()) {
            self.wakeup_posted = false;
            self.pending.store(false, .release);
        }
        return next;
    }

    pub fn clear(self: *EventQueue) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.flags = .{};
        self.advance_reaction = null;
        self.worker_done = null;
        self.wakeup_posted = false;
        self.pending.store(false, .release);
        if (self.wake_event != null and self.wake_signaled) {
            self.wake_signaled = false;
            _ = win.ResetEvent(self.wake_event);
        }
    }
};

/// Role-specific host sink for `Palette`.
pub const PaletteSink = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        paletteInsert: *const fn (*anyopaque, usize) void,
        paletteStop: *const fn (*anyopaque) void,
        paletteManage: *const fn (*anyopaque) void,
        paletteLink: *const fn (*anyopaque) void,
        paletteSupport: *const fn (*anyopaque, win.HWND) void,
        paletteReactionMenu: *const fn (*anyopaque, win.HWND) void,
        paletteMode: *const fn (*anyopaque, bool) void,
        paletteProfile: *const fn (*anyopaque, usize) void,
        paletteReaction: *const fn (*anyopaque, ReactionChoice, bool) void,
        paletteNestedLoop: *const fn (*anyopaque, bool, bool) void,
    };

    pub fn paletteInsert(self: PaletteSink, index: usize) void {
        self.vtable.paletteInsert(self.context, index);
    }
    pub fn paletteStop(self: PaletteSink) void {
        self.vtable.paletteStop(self.context);
    }
    pub fn paletteManage(self: PaletteSink) void {
        self.vtable.paletteManage(self.context);
    }
    pub fn paletteLink(self: PaletteSink) void {
        self.vtable.paletteLink(self.context);
    }
    pub fn paletteSupport(self: PaletteSink, anchor: win.HWND) void {
        self.vtable.paletteSupport(self.context, anchor);
    }
    pub fn paletteReactionMenu(self: PaletteSink, anchor: win.HWND) void {
        self.vtable.paletteReactionMenu(self.context, anchor);
    }
    pub fn paletteMode(self: PaletteSink, automatic: bool) void {
        self.vtable.paletteMode(self.context, automatic);
    }
    pub fn paletteProfile(self: PaletteSink, index: usize) void {
        self.vtable.paletteProfile(self.context, index);
    }
    pub fn paletteReaction(self: PaletteSink, choice: ReactionChoice, save_defaults: bool) void {
        self.vtable.paletteReaction(self.context, choice, save_defaults);
    }
    pub fn paletteNestedLoop(self: PaletteSink, entering: bool, is_menu: bool) void {
        self.vtable.paletteNestedLoop(self.context, entering, is_menu);
    }
};

/// Role-specific host sink for `Management` and `Editor`.
pub const ManagementSink = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        managementChanged: *const fn (*anyopaque) bool,
        managementBack: *const fn (*anyopaque) void,
        managementSupport: *const fn (*anyopaque, win.HWND) void,
        managementShortcuts: *const fn (*anyopaque) void,
        managementEditAllowed: *const fn (*anyopaque) bool,
        managementStartChannelLookup: *const fn (*anyopaque, []const u8, bool) void,
        managementStartChannelVerify: *const fn (*anyopaque, win.HWND, u64, []const u8, []const u8) bool,
        managementPopupClosed: *const fn (*anyopaque) void,
        managementNestedLoop: *const fn (*anyopaque, bool, bool) void,
    };

    pub fn managementChanged(self: ManagementSink) bool {
        return self.vtable.managementChanged(self.context);
    }
    pub fn managementBack(self: ManagementSink) void {
        self.vtable.managementBack(self.context);
    }
    pub fn managementSupport(self: ManagementSink, anchor: win.HWND) void {
        self.vtable.managementSupport(self.context, anchor);
    }
    pub fn managementShortcuts(self: ManagementSink) void {
        self.vtable.managementShortcuts(self.context);
    }
    pub fn managementEditAllowed(self: ManagementSink) bool {
        return self.vtable.managementEditAllowed(self.context);
    }
    pub fn managementStartChannelLookup(self: ManagementSink, origin: []const u8, return_to_palette: bool) void {
        self.vtable.managementStartChannelLookup(self.context, origin, return_to_palette);
    }
    pub fn managementStartChannelVerify(self: ManagementSink, editor_window: win.HWND, editor_generation: u64, target_id: []const u8, display_name: []const u8) bool {
        return self.vtable.managementStartChannelVerify(self.context, editor_window, editor_generation, target_id, display_name);
    }
    pub fn managementPopupClosed(self: ManagementSink) void {
        self.vtable.managementPopupClosed(self.context);
    }
    pub fn managementNestedLoop(self: ManagementSink, entering: bool, is_menu: bool) void {
        self.vtable.managementNestedLoop(self.context, entering, is_menu);
    }
};

/// Role-specific host sink for asynchronous event emitters (`reaction_progress.Overlay`).
pub const EventSink = struct {
    context: *anyopaque,
    post_event: *const fn (*anyopaque, HostEvent) void,

    pub fn postEvent(self: EventSink, event: HostEvent) void {
        self.post_event(self.context, event);
    }
};

/// Role-specific host sink for Win32 internal nested loop notifications (`WM_ENTERSIZEMOVE` / `WM_ENTERMENULOOP`).
pub const NestedLoopSink = struct {
    context: *anyopaque,
    on_nested_loop: *const fn (*anyopaque, bool, bool) void,

    pub fn notify(self: NestedLoopSink, entering: bool, is_menu: bool) void {
        self.on_nested_loop(self.context, entering, is_menu);
    }
};

/// Aggregate host vtable table attached once by `main.zig` and projected per screen role.
pub const HostVTables = struct {
    palette: *const PaletteSink.VTable,
    management: *const ManagementSink.VTable,
    post_event: *const fn (*anyopaque, HostEvent) void,
    nested_loop: *const fn (*anyopaque, bool, bool) void,
};

test "EventQueue coalesces idempotent events without overflow and wakes kernel event from worker thread" {
    try @import("test_mode.zig").requireHeadless();
    const t = std.testing;
    var queue: EventQueue = .{};
    try queue.init();
    defer queue.deinit();
    try t.expect(queue.waitHandle() != null);
    try t.expect(queue.pop() == null);

    // Flood with 1,000 non-worker events before pushing worker_done; nothing overflows or drops.
    for (0..1000) |i| {
        try t.expect(queue.push(null, .drain));
        try t.expect(queue.push(null, .{ .advance_reaction = i }));
        try t.expect(queue.push(null, .popup_closed));
        try t.expect(queue.push(null, .present_reaction_progress));
    }
    try t.expect(queue.push(null, .{ .worker_done = 42 }));
    try t.expect(queue.push(null, .stop_reaction));

    // Priority order: stop_reaction -> worker_done -> popup_closed -> present_reaction_progress -> advance_reaction -> drain.
    try t.expectEqual(HostEvent.stop_reaction, queue.pop().?);
    try t.expectEqual(@as(u64, 42), queue.pop().?.worker_done);
    try t.expectEqual(HostEvent.popup_closed, queue.pop().?);
    try t.expectEqual(HostEvent.present_reaction_progress, queue.pop().?);
    try t.expectEqual(@as(u64, 999), queue.pop().?.advance_reaction);
    try t.expectEqual(HostEvent.drain, queue.pop().?);
    try t.expect(queue.pop() == null);

    // Consume any pending signal before verifying cross-thread worker wakeup.
    _ = win.WaitForSingleObject(queue.waitHandle().?, 0);
    const Worker = struct {
        fn run(q: *EventQueue) void {
            q.pushFromWorker(.{ .worker_done = 77 });
        }
    };
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&queue});
    defer thread.join();
    try t.expectEqual(@as(win.DWORD, win.WAIT_OBJECT_0), win.WaitForSingleObject(queue.waitHandle().?, 2000));
    try t.expectEqual(@as(u64, 77), queue.pop().?.worker_done);
    try t.expect(!queue.hasPending());
}

test "V30-14C EventQueue lock-free hasPending, executable_hash_done priority, and main-loop vs nested-loop wakeup" {
    try @import("test_mode.zig").requireHeadless();
    const t = std.testing;
    var queue: EventQueue = .{};
    try queue.init();
    defer queue.deinit();

    const host = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide(""), 0, 0, 0, 1, 1, null, null, win.GetModuleHandleW(null), null) orelse
        return error.TestEventQueueHost;
    defer _ = win.DestroyWindow(host);
    queue.attachWindow(host);
    defer queue.detachWindow();

    try t.expect(!queue.hasPending());
    // When main_loop_active is true and nested_loops == 0, push signals wake_event without posting wm_host_event.
    queue.setMainLoopActive(true);
    try t.expect(queue.push(host, .executable_hash_done));
    try t.expect(queue.hasPending());
    var msg: win.MSG = undefined;
    try t.expectEqual(@as(win.BOOL, 0), win.PeekMessageW(&msg, host, wm_host_event, wm_host_event, win.PM_REMOVE));
    try t.expectEqual(HostEvent.executable_hash_done, queue.pop().?);
    try t.expect(!queue.hasPending());
    queue.clearWakeIfEmpty();
    try t.expectEqual(@as(win.DWORD, win.WAIT_TIMEOUT), win.WaitForSingleObject(queue.waitHandle().?, 0));

    // Inside a nested modal loop, push posts wm_host_event so the nested loop dispatches it.
    queue.enterNestedLoop();
    try t.expect(queue.push(host, .drain));
    try t.expect(queue.hasPending());
    try t.expect(win.PeekMessageW(&msg, host, wm_host_event, wm_host_event, win.PM_REMOVE) != 0);
    queue.leaveNestedLoop();
    queue.clear();
    try t.expect(!queue.hasPending());
    try t.expectEqual(@as(win.DWORD, win.WAIT_TIMEOUT), win.WaitForSingleObject(queue.waitHandle().?, 0));

    // V31 15C: GUI-thread push in active single-level loop skips SetEvent, while worker push + enterNestedLoop flushes wm_host_event.
    try t.expect(queue.push(host, .drain));
    try t.expectEqual(@as(win.DWORD, win.WAIT_TIMEOUT), win.WaitForSingleObject(queue.waitHandle().?, 0));
    try t.expectEqual(HostEvent.drain, queue.pop().?);
    queue.clearWakeIfEmpty();

    queue.pushFromWorker(.{ .worker_done = 99 });
    try t.expectEqual(@as(win.BOOL, 0), win.PeekMessageW(&msg, host, wm_host_event, wm_host_event, win.PM_REMOVE));
    queue.enterNestedLoop();
    try t.expect(win.PeekMessageW(&msg, host, wm_host_event, wm_host_event, win.PM_REMOVE) != 0);
    try t.expectEqual(@as(u64, 99), queue.pop().?.worker_done);
    queue.leaveNestedLoop();
    queue.clear();
}
