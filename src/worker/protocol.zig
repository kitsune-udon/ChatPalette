//! In-process worker protocol: lock-free shared cancellation/modifier/sending state, unified mode policy,
//! flat typed requests, and value-typed replies (`ReplyPayload`).
const std = @import("std");
const spec_constants = @import("spec_constants");
const domain = @import("domain");
const win = @import("win_abi_core");

const Allocator = std.mem.Allocator;

pub const input_marker: win.ULONG_PTR = 0x4350_494E;
pub const resolve_total_ms: u64 = spec_constants.worker_default_deadline_ms;
pub const max_reaction_index: u8 = @intCast(spec_constants.reaction_token_count);
pub const VideoId = domain.youtube.VideoId;
pub const PageToken = [32]u8;
pub const FocusToken = [32]u8;

pub const PageTarget = union(enum) {
    none,
    bind,
    token: PageToken,
};

pub const modifier_vks = [_]u16{
    win.VK_LSHIFT,
    win.VK_RSHIFT,
    win.VK_LMENU,
    win.VK_RMENU,
    win.VK_LCONTROL,
    win.VK_RCONTROL,
    win.VK_LWIN,
    win.VK_RWIN,
};

pub const mod_bit_lshift: u8 = 1 << 0;
pub const mod_bit_rshift: u8 = 1 << 1;
pub const mod_bit_lmenu: u8 = 1 << 2;
pub const mod_bit_rmenu: u8 = 1 << 3;
pub const mod_bit_lcontrol: u8 = 1 << 4;
pub const mod_bit_rcontrol: u8 = 1 << 5;
pub const mod_bit_lwin: u8 = 1 << 6;
pub const mod_bit_rwin: u8 = 1 << 7;

pub fn modifierBitForVk(vk: u16) u8 {
    for (modifier_vks, 0..) |code, i| {
        if (code == vk) return @as(u8, 1) << @intCast(i);
    }
    return 0;
}

pub fn maskFromAsyncKeyState() u8 {
    return maskFromAsyncKeyStateMasked(0xFF);
}

pub fn maskFromAsyncKeyStateMasked(filter: u8) u8 {
    var mask: u8 = 0;
    for (modifier_vks, 0..) |vk, i| {
        const bit: u8 = @as(u8, 1) << @intCast(i);
        if (filter & bit == 0) continue;
        if (win.GetAsyncKeyState(vk) < 0) mask |= bit;
    }
    return mask;
}

pub fn pageToken(value: []const u8) ?PageToken {
    return domain.text.lowerHexToken32(value);
}

/// Shared atomic reference counter unifying `SharedHandle`, `RegSnapshot`, `HostCore`, and `WorkerSession`.
pub const RefCount = struct {
    refs: std.atomic.Value(u32),

    pub fn init(initial: u32) RefCount {
        return .{ .refs = std.atomic.Value(u32).init(initial) };
    }

    pub fn retain(self: *RefCount) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    /// Decrements the reference count and returns `true` iff this caller released the final reference.
    pub fn release(self: *RefCount) bool {
        return self.refs.fetchSub(1, .acq_rel) == 1;
    }
};

/// Process-local lock-free state shared directly between the Desktop keyboard hook (`WH_KEYBOARD_LL`)
/// and the dedicated worker thread (zero OS event handles, zero mutexes on hook path).
/// Single atomic `cancel_epoch` drives both abort checks and `std.Thread.Futex` wakeups directly.
pub const SharedState = struct {
    physical_modifiers: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    sending_input: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    cancel_epoch: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),

    pub fn writeModifiers(self: *SharedState, mask: u8) void {
        self.physical_modifiers.store(mask, .release);
    }

    pub fn readModifiers(self: *const SharedState) u8 {
        return self.physical_modifiers.load(.acquire);
    }

    pub fn beginSendingInput(self: *SharedState) void {
        _ = self.sending_input.fetchAdd(1, .acq_rel);
    }

    pub fn endSendingInput(self: *SharedState) void {
        _ = self.sending_input.fetchSub(1, .acq_rel);
    }

    pub fn isSendingInput(self: *const SharedState) bool {
        return self.sending_input.load(.acquire) != 0;
    }

    pub fn cancelEpoch(self: *const SharedState) u32 {
        return self.cancel_epoch.load(.acquire);
    }

    pub fn bumpCancelEpoch(self: *SharedState) u32 {
        const next: u32 = self.cancel_epoch.fetchAdd(1, .acq_rel) +% 1;
        std.Thread.Futex.wake(&self.cancel_epoch, std.math.maxInt(u32));
        return next;
    }

    pub fn isAborted(self: *const SharedState, expected_epoch: ?u32) bool {
        const expected = expected_epoch orelse return false;
        return self.cancel_epoch.load(.acquire) != expected;
    }

    /// Waits up to `timeout_ms` for `cancel_epoch` to diverge from `expected_epoch` using QPC monotonic timing
    /// so sub-tick intervals (e.g. 12ms IME settle) are not quantized to 15.6ms `GetTickCount64` ticks.
    /// Returns `true` if aborted (already or during the wait), `false` if the full timeout elapsed.
    pub fn waitForAbort(self: *const SharedState, expected_epoch: ?u32, timeout_ms: u64) bool {
        if (self.isAborted(expected_epoch)) return true;
        if (timeout_ms == 0) return false;
        const target_ns = timeout_ms *| std.time.ns_per_ms;
        const expected = expected_epoch orelse {
            std.Thread.sleep(target_ns);
            return false;
        };
        var timer = std.time.Timer.start() catch {
            std.Thread.sleep(target_ns);
            return self.cancel_epoch.load(.acquire) != expected;
        };
        while (true) {
            if (self.cancel_epoch.load(.acquire) != expected) return true;
            const elapsed = timer.read();
            if (elapsed >= target_ns) return false;
            std.Thread.Futex.timedWait(&self.cancel_epoch, expected, target_ns - elapsed) catch {};
        }
    }
};

/// Reference-counted heap wrapper around `SharedState` so background and detached
/// worker threads never observe a destroyed `SharedState`.
pub const SharedHandle = struct {
    state: SharedState,
    refs: RefCount = RefCount.init(1),

    pub fn create() !*SharedHandle {
        const ptr = try std.heap.c_allocator.create(SharedHandle);
        ptr.* = .{ .state = .{} };
        return ptr;
    }

    pub fn retain(self: *SharedHandle) *SharedHandle {
        self.refs.retain();
        return self;
    }

    pub fn release(self: *SharedHandle) void {
        if (self.refs.release()) {
            std.heap.c_allocator.destroy(self);
        }
    }
};

pub fn nowMs() u64 {
    return win.GetTickCount64();
}

pub fn deadlineAfter(ms: u64) u64 {
    return nowMs() +| ms;
}

pub fn remainingMs(deadline: u64, now: u64) u64 {
    return if (deadline > now) deadline - now else 0;
}

pub fn checkDeadline(deadline: u64) error{ResolveDeadlineExceeded}!void {
    if (nowMs() >= deadline) return error.ResolveDeadlineExceeded;
}

pub const AbortReason = enum {
    cancelled,
    deadline_exceeded,
};

pub const ExecutionToken = struct {
    deadline: ?u64 = null,
    shared: ?*SharedState = null,
    cancel_epoch: ?u32 = null,

    pub fn isCancelled(self: ExecutionToken) bool {
        if (self.shared) |s| return s.isAborted(self.cancel_epoch);
        return false;
    }

    pub fn isTimedOut(self: ExecutionToken) bool {
        if (self.deadline) |d| return nowMs() >= d;
        return false;
    }

    pub fn abortReason(self: ExecutionToken) ?AbortReason {
        if (self.isCancelled()) return .cancelled;
        if (self.isTimedOut()) return .deadline_exceeded;
        return null;
    }

    pub fn checkAbort(self: ExecutionToken) error{ WorkerRequestCancelled, ResolveDeadlineExceeded }!void {
        const reason = self.abortReason() orelse return;
        return switch (reason) {
            .cancelled => error.WorkerRequestCancelled,
            .deadline_exceeded => error.ResolveDeadlineExceeded,
        };
    }

    pub fn isAborted(self: ExecutionToken) bool {
        return self.abortReason() != null;
    }

    pub fn status(self: ExecutionToken) WaitBudget.SleepStatus {
        return switch (self.abortReason() orelse return .continued) {
            .cancelled => .cancelled,
            .deadline_exceeded => .deadline_exceeded,
        };
    }
};

pub const cold_document_wait_ms: u64 = 500;
pub const cold_document_poll_ms: u64 = 25;

pub const WaitBudget = struct {
    exec: ExecutionToken = .{},
    max_wait_ms: u64 = cold_document_wait_ms,
    poll_ms: u64 = cold_document_poll_ms,
    timer: ?std.time.Timer = null,

    pub const SleepStatus = enum { continued, budget_exhausted, deadline_exceeded, cancelled };

    pub fn fromToken(tok: ExecutionToken, max_wait_ms: u64, poll_ms: u64) WaitBudget {
        return .{ .exec = tok, .max_wait_ms = max_wait_ms, .poll_ms = poll_ms };
    }

    pub fn start(self: *WaitBudget) !void {
        self.timer = try std.time.Timer.start();
    }

    pub fn checkBeforeStep(self: *const WaitBudget) SleepStatus {
        return self.exec.status();
    }

    pub fn sleepNext(self: *WaitBudget) SleepStatus {
        const tok = self.exec;
        if (tok.isCancelled()) return .cancelled;
        if (tok.isTimedOut()) return .deadline_exceeded;
        if (self.max_wait_ms == 0) return .budget_exhausted;
        if (self.timer == null) self.timer = std.time.Timer.start() catch return .budget_exhausted;
        const elapsed_ns = self.timer.?.read();
        const limit_ns = self.max_wait_ms *| std.time.ns_per_ms;
        if (elapsed_ns >= limit_ns) return .budget_exhausted;
        var remaining_ms = std.math.divCeil(u64, limit_ns - elapsed_ns, std.time.ns_per_ms) catch 1;
        if (tok.deadline) |deadline| {
            const now = nowMs();
            if (now >= deadline) return .deadline_exceeded;
            remaining_ms = @min(remaining_ms, deadline - now);
        }
        if (remaining_ms == 0) return .budget_exhausted;
        const step_ms = @max(@as(u64, 1), @min(self.poll_ms, remaining_ms));
        if (tok.shared) |s| {
            _ = s.waitForAbort(tok.cancel_epoch, step_ms);
            return tok.status();
        }
        std.Thread.sleep(step_ms * std.time.ns_per_ms);
        return tok.status();
    }
};

pub const State = enum {
    ok,
    changed,
    wrong_input,
    wrong_window,
    unavailable,
    unknown,
    focused,
    focus_failed,
    chat_missing,
    chat_ambiguous,
    hovered,
    captured,
    ready,
    operated,
    menu_closed,
    not_registered,
    unsupported,
    cancelled,
    invalid_text,
    enter_sent,
    cleared,
    inserted,

    pub fn bindsPageProof(self: State, mode: Mode) bool {
        return switch (self) {
            .ok, .focused, .hovered, .captured, .ready, .operated => true,
            else => if (mode.inputOutcomeState()) |outcome| self == outcome else false,
        };
    }
};

pub fn isTransportError(err: anyerror) bool {
    return switch (err) {
        error.HttpOpenFailed,
        error.HttpSetupFailed,
        error.HttpConnectionFailed,
        error.HttpRequestFailed,
        error.HttpResponseFailed,
        error.HttpReadFailed,
        => true,
        else => false,
    };
}

pub const ResolveFailureKind = enum {
    deadline,
    network,
    metadata,
    automation,

    pub fn fromError(err: anyerror) ?ResolveFailureKind {
        if (isTransportError(err)) return .network;
        return switch (err) {
            error.ResolveDeadlineExceeded => .deadline,
            error.MetadataTooLarge,
            error.MetadataUnavailable,
            error.MissingAuthor,
            error.InvalidChannel,
            error.InvalidMetadata,
            => .metadata,
            error.AutomationUnavailable,
            error.ElementNotAvailable,
            error.ElementNotEnabled,
            error.InvalidAutomationOperation,
            error.CachePropertyNotRequested,
            error.InvalidAutomationArg,
            error.AutomationTimeout,
            error.AccessDenied,
            error.AutomationDisconnected,
            error.WindowUnavailable,
            error.InvalidElementText,
            error.InvalidAutomationIdentity,
            => .automation,
            else => null,
        };
    }
};

pub const Mode = enum {
    browser_context,
    resolve,
    chat_focus,
    reactions_show,
    reaction_capture,
    reaction_check,
    reaction_send,
    verify_and_insert,
    verify_and_enter,
    chat_focus_and_clear,

    pub fn deadlineMs(self: Mode) u64 {
        return switch (self) {
            .verify_and_insert, .verify_and_enter, .chat_focus_and_clear => spec_constants.worker_input_deadline_ms,
            else => spec_constants.worker_default_deadline_ms,
        };
    }

    pub fn deadlineMsFor(req: TypedRequest) u64 {
        if (req.op == .verify_and_insert and req.op.verify_and_insert.expected_channel.len != 0) {
            return spec_constants.worker_default_deadline_ms;
        }
        return req.mode().deadlineMs();
    }

    pub fn inputOutcomeState(self: Mode) ?State {
        return switch (self) {
            .verify_and_insert => .inserted,
            .verify_and_enter => .enter_sent,
            .chat_focus_and_clear => .cleared,
            else => null,
        };
    }

    pub fn retainsOutcome(self: Mode) bool {
        return switch (self) {
            .chat_focus, .reactions_show, .reaction_send, .verify_and_insert, .verify_and_enter, .chat_focus_and_clear => true,
            else => false,
        };
    }

    pub fn requiresReactionRegistry(self: Mode) bool {
        return self == .reaction_check or self == .reaction_send;
    }
};

pub const Operation = union(Mode) {
    browser_context,
    resolve,
    chat_focus,
    reactions_show,
    reaction_capture: struct { x: i32 = 0, y: i32 = 0 },
    reaction_check,
    reaction_send: struct { reaction: u8 = 1 },
    verify_and_insert: struct {
        focus_token: ?FocusToken = null,
        text: []const u8 = "",
        expected_channel: []const u8 = "",
    },
    verify_and_enter: struct { focus_token: ?FocusToken = null },
    chat_focus_and_clear,
};

pub const TypedRequest = struct {
    hwnd: usize,
    video: ?VideoId = null,
    page: PageTarget = .none,
    op: Operation,

    pub fn mode(self: TypedRequest) Mode {
        return std.meta.activeTag(self.op);
    }
};

/// Self-contained request value stored in `PendingWork`.
/// Only `verify_and_insert.{text,expected_channel}` require heap copies; all other fields are inline value types.
pub const OwnedRequest = struct {
    allocator: Allocator,
    req: TypedRequest,
    deadline: u64 = 0,
    cancel_epoch: ?u32 = null,
    text_owned: ?[]u8 = null,
    channel_owned: ?[]u8 = null,

    pub fn clone(allocator: Allocator, req: TypedRequest, deadline: u64, cancel_epoch: ?u32) !OwnedRequest {
        var cloned = req;
        var text_owned: ?[]u8 = null;
        errdefer if (text_owned) |b| allocator.free(b);
        var channel_owned: ?[]u8 = null;
        errdefer if (channel_owned) |b| allocator.free(b);
        if (cloned.op == .verify_and_insert) {
            if (cloned.op.verify_and_insert.text.len != 0) {
                text_owned = try allocator.dupe(u8, cloned.op.verify_and_insert.text);
                cloned.op.verify_and_insert.text = text_owned.?;
            }
            if (cloned.op.verify_and_insert.expected_channel.len != 0) {
                channel_owned = try allocator.dupe(u8, cloned.op.verify_and_insert.expected_channel);
                cloned.op.verify_and_insert.expected_channel = channel_owned.?;
            }
        }
        return .{
            .allocator = allocator,
            .req = cloned,
            .deadline = deadline,
            .cancel_epoch = cancel_epoch,
            .text_owned = text_owned,
            .channel_owned = channel_owned,
        };
    }

    pub fn deinit(self: *OwnedRequest) void {
        if (self.text_owned) |b| self.allocator.free(b);
        if (self.channel_owned) |b| self.allocator.free(b);
        self.text_owned = null;
        self.channel_owned = null;
    }
};

pub const ReplyPayload = union(enum) {
    none,
    resolved: struct {
        author: []u8,
        channel: []u8,
    },
    focused: FocusToken,
    captured: domain.reaction.Registration,
    resolve_err: ResolveFailureKind,
};

/// Unified Worker/Desktop reply with directly typed `ReplyPayload` (zero intra-process JSON round-trips).
pub const Reply = struct {
    allocator: ?Allocator = null,
    window_num: usize = 0,
    state: State = .unavailable,
    video_id: ?VideoId = null,
    page: ?PageToken = null,
    payload: ReplyPayload = .none,

    pub fn initState(hwnd: usize, state: State, video_id: []const u8, page_token: ?[]const u8) Reply {
        var r: Reply = .{
            .window_num = hwnd,
            .state = state,
        };
        if (video_id.len == 11) r.video_id = video_id[0..11].*;
        if (page_token) |pt| {
            if (pt.len == 32) r.page = pt[0..32].*;
        }
        return r;
    }

    pub fn initResolveError(hwnd: usize, resolve_err: ?ResolveFailureKind, video_id: []const u8, page_token: ?[]const u8) Reply {
        var r = initState(hwnd, .unavailable, video_id, page_token);
        if (resolve_err) |e| r.payload = .{ .resolve_err = e };
        return r;
    }

    pub fn initResolved(
        allocator: Allocator,
        hwnd: usize,
        video_id: []const u8,
        author_name: []const u8,
        channel_url: []const u8,
        page_token: ?[]const u8,
    ) !Reply {
        var r = initState(hwnd, .ok, video_id, page_token);
        const author_copy = try allocator.dupe(u8, author_name);
        errdefer allocator.free(author_copy);
        const channel_copy = try allocator.dupe(u8, channel_url);
        r.allocator = allocator;
        r.payload = .{ .resolved = .{ .author = author_copy, .channel = channel_copy } };
        return r;
    }

    pub fn setCaptured(
        self: *Reply,
        allocator: Allocator,
        browser: []const u8,
        tokens: [domain.reaction.token_count]domain.reaction.Token,
    ) !void {
        self.clearPayload();
        const reg: domain.reaction.Registration = .{ .browser = browser, .tokens = tokens };
        self.payload = .{ .captured = try reg.dupe(allocator) };
        self.allocator = allocator;
    }

    pub fn clearPayload(self: *Reply) void {
        if (self.allocator) |alloc| {
            switch (self.payload) {
                .resolved => |res| {
                    alloc.free(res.author);
                    alloc.free(res.channel);
                },
                .captured => |reg| reg.deinit(alloc),
                .none, .focused, .resolve_err => {},
            }
        }
        self.allocator = null;
        self.payload = .none;
    }

    pub fn deinit(self: *Reply) void {
        self.clearPayload();
    }

    pub fn stateKind(self: *const Reply) State {
        return self.state;
    }

    pub fn isState(self: *const Reply, expected: State) bool {
        return self.state == expected;
    }

    pub fn videoId(self: *const Reply) ?VideoId {
        return self.video_id;
    }

    pub fn pageTokenValue(self: *const Reply) ?PageToken {
        return self.page;
    }

    pub fn video(self: *const Reply) []const u8 {
        return if (self.video_id) |*v| v else "";
    }

    pub fn pageToken(self: *const Reply) []const u8 {
        return if (self.page) |*p| p else "";
    }

    pub fn author(self: *const Reply) []const u8 {
        return switch (self.payload) {
            .resolved => |res| res.author,
            else => "",
        };
    }

    pub fn channel(self: *const Reply) []const u8 {
        return switch (self.payload) {
            .resolved => |res| res.channel,
            else => "",
        };
    }

    pub fn focusToken(self: *const Reply) ?FocusToken {
        return switch (self.payload) {
            .focused => |tok| tok,
            else => null,
        };
    }

    pub fn capturedRegistration(self: *const Reply) ?domain.reaction.Registration {
        return switch (self.payload) {
            .captured => |reg| reg,
            else => null,
        };
    }

    pub fn resolveFailureKind(self: *const Reply) ?ResolveFailureKind {
        return switch (self.payload) {
            .resolve_err => |k| k,
            else => null,
        };
    }
};

test "protocol mode properties, ReplyPayload ownership/idempotency, and shared state" {
    const t = std.testing;
    try t.expectEqual(@as(u64, spec_constants.worker_input_deadline_ms), Mode.verify_and_insert.deadlineMs());
    try t.expectEqual(@as(u64, spec_constants.worker_default_deadline_ms), Mode.browser_context.deadlineMs());
    try t.expectEqual(@as(?State, .inserted), Mode.verify_and_insert.inputOutcomeState());
    try t.expect(Mode.reaction_send.requiresReactionRegistry());
    try t.expect(!Mode.reaction_capture.requiresReactionRegistry());
    try t.expect(Mode.chat_focus.retainsOutcome());
    try t.expect(!Mode.resolve.retainsOutcome());

    var resolved = try Reply.initResolved(t.allocator, 1, "ZigTest0001", "Author", "/@author", "0123456789abcdef0123456789abcdef");
    try t.expectEqualStrings("Author", resolved.author());
    try t.expectEqualStrings("/@author", resolved.channel());
    resolved.deinit();
    resolved.deinit(); // Idempotent double-deinit must not double-free.

    var focused = Reply.initState(1, .focused, "ZigTest0001", null);
    focused.payload = .{ .focused = "0123456789abcdef0123456789abcdef".* };
    try t.expectEqualStrings("0123456789abcdef0123456789abcdef", &focused.focusToken().?);

    var captured = Reply.initState(1, .captured, "ZigTest0001", null);
    try captured.setCaptured(t.allocator, "brave", .{
        .{ .name = "Heart", .id = "", .class = "c", .type = 50000 },
        .{ .name = "Smile", .id = "", .class = "c", .type = 50000 },
        .{ .name = "Party", .id = "", .class = "c", .type = 50000 },
        .{ .name = "Wow", .id = "", .class = "c", .type = 50000 },
        .{ .name = "100", .id = "", .class = "c", .type = 50000 },
    });
    try t.expectEqualStrings("brave", captured.capturedRegistration().?.browser);
    captured.deinit();

    var shared: SharedState = .{};
    const epoch = shared.cancelEpoch();
    try t.expect(!shared.isAborted(epoch));
    try t.expect(!shared.isSendingInput());
    shared.beginSendingInput();
    shared.beginSendingInput();
    try t.expect(shared.isSendingInput());
    shared.endSendingInput();
    try t.expect(shared.isSendingInput());
    shared.endSendingInput();
    try t.expect(!shared.isSendingInput());
    _ = shared.bumpCancelEpoch();
    try t.expect(shared.isAborted(epoch));
    shared.writeModifiers(mod_bit_lshift | mod_bit_lcontrol);
    try t.expectEqual(mod_bit_lshift | mod_bit_lcontrol, shared.readModifiers());
}
