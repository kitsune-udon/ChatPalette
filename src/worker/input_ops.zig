//! Worker input operations: focus discovery, fail-closed verification, and keyboard delivery.
const std = @import("std");
const domain = @import("domain");
const protocol = @import("protocol.zig");
const keyboard = @import("keyboard.zig");
const session = @import("session.zig");
const uia_core = @import("uia_core.zig");
const uia_chrome = @import("uia_chrome.zig");
const uia_input = @import("uia_input.zig");
const win = @import("windows.zig");
const sdk = win.sdk;
const eq = std.mem.eql;

const Reply = session.Reply;
const RequestContext = session.RequestContext;

pub const Runtime = struct {
    client: *uia_core.UiaCore,
    sessions: *session.PageSessionCache,
};

pub const ChatSearch = union(enum) {
    missing,
    ambiguous,
    cancelled,
    target: win.ComPtr(win.Element),
};

pub fn findChatInCachedWithToken(
    core: *uia_core.UiaCore,
    window: *uia_core.Window,
    page: ?*win.Element,
    cached_chat: ?*win.Element,
    exec_token: protocol.ExecutionToken,
    backing_allocator: std.mem.Allocator,
) !ChatSearch {
    if (exec_token.isAborted()) return .cancelled;
    var root_scope = try core.resolveRoot(page, window.hwnd);
    defer root_scope.deinit();
    const condition = try core.conditionFor(.chat);
    const cache = try core.cacheFor(.input);
    if (exec_token.isAborted()) return .cancelled;
    var iter = try uia_core.ElementArrayIter.init(root_scope.element, sdk.TreeScope_Descendants, condition, cache);
    defer iter.deinit();
    var found: win.ComPtr(win.Element) = .{};
    defer found.deinit();
    var stack = std.heap.stackFallback(1024, backing_allocator);
    var arena = std.heap.ArenaAllocator.init(stack.get());
    defer arena.deinit();
    const temp = arena.allocator();
    var live_cached_chat = cached_chat;
    var iter_idx: usize = 0;
    while (true) {
        if (exec_token.isAbortedThrottled(iter_idx)) return .cancelled;
        iter_idx += 1;
        var candidate_ptr = (try iter.next()) orelse break;
        defer candidate_ptr.deinit();
        _ = arena.reset(.retain_capacity);
        const candidate = candidate_ptr.get().?;
        // Filter cheap cached properties before incurring cross-process COM calls.
        const visible = win.isEnabledOnscreenCached(candidate) catch |err| if (win.isTransientElementError(err)) continue else return err;
        if (!visible) continue;
        const id = win.string(temp, "get_CachedAutomationId", candidate) catch |err| if (win.isTransientElementError(err)) continue else return err;
        const name = win.string(temp, "get_CachedName", candidate) catch |err| if (win.isTransientElementError(err)) continue else return err;
        const decision = domain.youtube.inspectCandidate(id, name);
        if (!decision.possible) continue;
        // Skip comment-only candidates before ValuePattern/TextPattern or ancestor COM calls.
        if (!decision.chat and decision.direct_kind != .chat) continue;
        const editable = win.editableCached(candidate) catch |err| if (win.isTransientElementError(err)) continue else return err;
        if (!editable) continue;

        var is_chat = decision.direct_kind == .chat and page != null;
        if (!is_chat) {
            if (live_cached_chat) |cached_el| {
                switch (try core.sameOrStale(cached_el, candidate)) {
                    .equal => is_chat = true,
                    .stale => live_cached_chat = null,
                    .not_equal => {},
                }
            }
        }
        if (!is_chat) {
            if (decision.direct_kind == .chat) {
                var doc = uia_chrome.documentOfWithCache(core, window, candidate) catch |err| if (win.isTransientElementError(err)) continue else return err;
                defer doc.deinit();
                is_chat = doc.get() != null;
            } else {
                var resolved = uia_input.resolveInputAncestry(core, candidate, window, temp, decision, id, false, page != null) catch |err| if (win.isTransientElementError(err)) continue else return err;
                defer resolved.deinit();
                is_chat = resolved.kind == .chat;
            }
        }
        if (!is_chat) continue;
        if (found.get()) |existing| {
            if (try core.sameOrStale(existing, candidate) == .equal) continue;
            return .ambiguous;
        }
        found = win.ComPtr(win.Element).initRetained(candidate);
    }
    if (found.get() == null) return .missing;
    return .{ .target = found.move() };
}

/// Post-match fail-closed verification for `waitChatFocusImpl`:
/// reconfirms video, foreground, and live cancel permit immediately after `focusedInputScoped` matched.
fn confirmFocusedTarget(
    probe: anytype,
    window: anytype,
    video: uia_core.Video,
    exec_token: protocol.ExecutionToken,
    fg_loss_state: protocol.State,
) !?protocol.State {
    const latest = try probe.readVideo(window) orelse return .changed;
    if (!eq(u8, &latest, &video)) return .changed;
    if (!window.isForeground()) return fg_loss_state;
    if (exec_token.isCancelled()) return .cancelled;
    if (!window.isForeground()) return fg_loss_state;
    return null;
}

const RealFocusProbe = struct {
    core: *uia_core.UiaCore,
    allocator: std.mem.Allocator,

    fn focusedInputScoped(self: *const RealFocusProbe, window: *uia_core.Window, expected: ?*win.Element, expected_doc: ?*win.Element) !uia_input.FocusedInputResult {
        const cached: ?uia_input.CachedInput = if (expected) |exp| .{ .element = exp, .kind = .chat } else null;
        return uia_input.focusedInputObserved(self.core, window, expected, cached, expected_doc, null, self.allocator, null);
    }

    fn readVideo(self: *const RealFocusProbe, window: *uia_core.Window) !?uia_core.Video {
        return uia_chrome.readVideoObserved(self.core, window, null, self.allocator);
    }

    fn documentActiveStateObserved(self: *const RealFocusProbe, window: *uia_core.Window, expected: *win.Element) !uia_chrome.DocumentActiveState {
        return uia_chrome.documentActiveStateObserved(self.core, window, expected, null);
    }
};

const focus_wait_ms: u64 = 350;
const focus_poll_ms: u64 = 25;

pub fn waitChatFocusIn(
    core: *uia_core.UiaCore,
    allocator: std.mem.Allocator,
    window: *uia_core.Window,
    target: *win.Element,
    video: uia_core.Video,
    page: ?*win.Element,
    exec_token: protocol.ExecutionToken,
) !protocol.State {
    var probe: RealFocusProbe = .{ .core = core, .allocator = allocator };
    return waitChatFocusImpl(&probe, window, target, video, page, exec_token, focus_wait_ms, focus_poll_ms);
}

fn waitChatFocusImpl(
    client: anytype,
    window: anytype,
    target: anytype,
    video: uia_core.Video,
    page: ?@TypeOf(target),
    exec_token: protocol.ExecutionToken,
    timeout_ms: u64,
    poll_ms: u64,
) !protocol.State {
    var budget = protocol.WaitBudget.fromToken(exec_token, timeout_ms, poll_ms);
    try budget.start();
    while (true) {
        switch (budget.checkBeforeStep()) {
            .continued => {},
            .cancelled => return .cancelled,
            .timed_out => break,
        }
        if (!window.isForeground()) return .wrong_window;
        const outcome = client.focusedInputScoped(window, target, page) catch |err| switch (err) {
            error.ElementNotAvailable => {
                switch (budget.sleepNext()) {
                    .continued => continue,
                    .timed_out => break,
                    .cancelled => return .cancelled,
                }
            },
            else => return err,
        };
        switch (outcome) {
            .matched => |focused| {
                var owned_focused = focused;
                defer if (@hasDecl(@TypeOf(owned_focused), "deinit")) owned_focused.deinit();
                if (owned_focused.kind == .chat) {
                    const confirm_outcome = confirmFocusedTarget(client, window, video, exec_token, .wrong_window) catch |err| switch (err) {
                        error.ElementNotAvailable => .focus_failed,
                        else => return err,
                    };
                    if (confirm_outcome) |failure| {
                        if (failure != .focus_failed) return failure;
                    } else {
                        return .focused;
                    }
                }
            },
            .document_changed => return .changed,
            .wrong_input => {},
        }
        switch (budget.sleepNext()) {
            .continued => {},
            .timed_out => break,
            .cancelled => return .cancelled,
        }
    }
    if (budget.checkBeforeStep() == .cancelled) return .cancelled;
    if (!window.isForeground()) return .wrong_window;
    const latest = try client.readVideo(window) orelse return .changed;
    if (!window.isForeground()) return .wrong_window;
    if (!eq(u8, &latest, &video)) return .changed;
    if (page) |doc| {
        if (@hasDecl(@TypeOf(client.*), "documentActiveStateObserved")) {
            return switch (try client.documentActiveStateObserved(window, doc)) {
                .active => .focus_failed,
                .wrong_window => .wrong_window,
                .changed => .changed,
            };
        }
    }
    return .focus_failed;
}

fn confirmFocusedStillValid(
    rt: Runtime,
    ctx: RequestContext,
    element: *win.Element,
    lost_focus_state: protocol.State,
    fg_loss_state: protocol.State,
    reply: *Reply,
) !bool {
    if (!try ctx.recheck(rt.client, .{ .video = true, .foreground = true, .fresh = true, .fg_loss_state = fg_loss_state }, reply)) return false;
    if (!try uia_input.stillFocused(rt.client, ctx.window, element)) {
        reply.state = lost_focus_state;
        return false;
    }
    return ctx.recheck(rt.client, .{ .foreground = true, .fg_loss_state = fg_loss_state }, reply);
}

fn recordVerifiedInput(
    rt: Runtime,
    window: *uia_core.Window,
    video: uia_core.Video,
    page: ?*win.Element,
    page_token: ?[32]u8,
    verified_input: ?*session.VerifiedInput,
    element: *win.Element,
    kind: domain.youtube.InputKind,
) void {
    if (page_token != null or page == null or verified_input == null) {
        rt.sessions.storeInput(window.hwnd, page_token, video, element, kind);
        if (verified_input) |vi| vi.set(element, kind, true);
    } else {
        verified_input.?.set(element, kind, false);
    }
}

pub fn verifyContext(
    rt: Runtime,
    allocator: std.mem.Allocator,
    ctx: RequestContext,
    expected_input: ?*win.Element,
    require_chat: bool,
    verified_out: ?*session.VerifiedInput,
    reply: *Reply,
) !?domain.youtube.InputKind {
    if (!ctx.window.isForeground()) {
        reply.state = .wrong_input;
        return null;
    }
    const page = ctx.page.document;
    const page_token = ctx.page.token;
    const cached_input = rt.sessions.cachedInput(ctx.window.hwnd, page_token, ctx.video, if (require_chat) .chat else null);
    var stale_cache = false;
    const observed = try uia_input.focusedInputObserved(rt.client, ctx.window, expected_input, cached_input, page, ctx.obs, allocator, &stale_cache);
    if (stale_cache) rt.sessions.evictInput(ctx.window.hwnd, page_token, if (require_chat) .chat else null);
    var focused = switch (observed) {
        .wrong_input => {
            reply.state = .wrong_input;
            return null;
        },
        .document_changed => {
            reply.state = .changed;
            return null;
        },
        .matched => |found| found,
    };
    defer focused.deinit();
    if (require_chat and focused.kind != .chat) {
        reply.state = .wrong_input;
        return null;
    }
    const focus_fresh = ctx.obs.isFocusFreshForCommit();
    if (!focus_fresh) {
        if (!try uia_input.stillFocused(rt.client, ctx.window, focused.element.get().?)) {
            reply.state = .wrong_input;
            return null;
        }
    }
    if (!try ctx.recheck(rt.client, .{ .video = true, .foreground = true, .fresh = !focus_fresh, .fg_loss_state = .wrong_input }, reply))
        return null;
    recordVerifiedInput(rt, ctx.window, ctx.video, page, page_token, verified_out, focused.element.get().?, focused.kind);
    reply.state = .ok;
    return focused.kind;
}

fn markSendUnknown(reply: *Reply) void {
    reply.state = .unknown;
    reply.clearPayload();
}

fn sendAuthorizedBatch(
    hwnd: usize,
    batch: keyboard.Batch,
    ctx: RequestContext,
    committed_state: protocol.State,
    foreground_loss_state: protocol.State,
    reply: *Reply,
) !void {
    reply.state = .unavailable;
    reply.clearPayload();
    defer ctx.obs.reset();
    batch.sendNotifying(@ptrFromInt(hwnd), ctx.exec, reply, markSendUnknown) catch |failure| switch (failure) {
        error.InputCancelled => {
            reply.state = .cancelled;
            return;
        },
        error.ForegroundChanged => {
            reply.state = foreground_loss_state;
            return;
        },
        else => return failure,
    };
    reply.state = committed_state;
}

pub fn verifyAndCommit(
    rt: Runtime,
    allocator: std.mem.Allocator,
    ctx: RequestContext,
    effect: keyboard.Effect,
    committed_state: protocol.State,
    expected_input: ?*win.Element,
    require_chat: bool,
    verified_out: ?*session.VerifiedInput,
    reply: *Reply,
) !void {
    if (ctx.exec.isCancelled()) {
        reply.state = .cancelled;
        return;
    }
    const batch = keyboard.Batch.prepare(effect) catch |failure| switch (failure) {
        error.TextContainsEditingKey => {
            reply.state = .invalid_text;
            return;
        },
        else => return failure,
    };
    if (ctx.page.document == null) {
        reply.state = .changed;
        return;
    }
    if ((try verifyContext(rt, allocator, ctx, expected_input, require_chat, verified_out, reply)) == null)
        return;
    try sendAuthorizedBatch(ctx.window.hwnd, batch, ctx, committed_state, .wrong_input, reply);
}

pub fn acquireChatFocus(
    rt: Runtime,
    allocator: std.mem.Allocator,
    ctx: RequestContext,
    already_lost_state: protocol.State,
    mark_unknown_on_setfocus: bool,
    verified_out: ?*session.VerifiedInput,
    reply: *Reply,
) !?win.ComPtr(win.Element) {
    const page = ctx.page.document;
    const page_token = ctx.page.token;
    if (ctx.window.isForeground()) {
        const cached = rt.sessions.cachedInput(ctx.window.hwnd, page_token, ctx.video, .chat);
        var stale_cache = false;
        const observed = try uia_input.focusedInputObserved(rt.client, ctx.window, null, cached, page, ctx.obs, allocator, &stale_cache);
        if (stale_cache) rt.sessions.evictChat(ctx.window.hwnd, page_token);
        switch (observed) {
            .document_changed => {
                reply.state = .changed;
                return null;
            },
            .matched => |found| {
                var owned = found;
                defer owned.deinit();
                if (owned.kind == .chat) {
                    if (!try confirmFocusedStillValid(rt, ctx, owned.element.get().?, already_lost_state, .wrong_window, reply)) {
                        return null;
                    }
                    recordVerifiedInput(rt, ctx.window, ctx.video, page, page_token, verified_out, owned.element.get().?, .chat);
                    return owned.element.move();
                }
            },
            .wrong_input => {},
        }
    }
    var target_ptr = switch (try findChatInCachedWithToken(rt.client, ctx.window, page, rt.sessions.cachedChat(ctx.window.hwnd, page_token, ctx.video), ctx.exec, allocator)) {
        .missing => {
            rt.sessions.evictChat(ctx.window.hwnd, page_token);
            reply.state = .chat_missing;
            return null;
        },
        .ambiguous => {
            rt.sessions.evictChat(ctx.window.hwnd, page_token);
            reply.state = .chat_ambiguous;
            return null;
        },
        .cancelled => {
            reply.state = .cancelled;
            return null;
        },
        .target => |element| element,
    };
    errdefer target_ptr.deinit();
    const target = target_ptr.get().?;
    if (!try ctx.recheck(rt.client, .{
        .video = true,
        .page = true,
        .foreground = true,
        .fresh = true,
        .fg_loss_state = .wrong_window,
    }, reply)) {
        target_ptr.deinit();
        return null;
    }
    if (mark_unknown_on_setfocus) reply.state = .unknown;
    try win.check(win.call("SetFocus", target, .{}));
    ctx.obs.reset();
    const focus_state = try waitChatFocusIn(rt.client, allocator, ctx.window, target, ctx.video, page, ctx.exec);
    if (focus_state != .focused) {
        target_ptr.deinit();
        reply.state = focus_state;
        return null;
    }
    recordVerifiedInput(rt, ctx.window, ctx.video, page, page_token, verified_out, target, .chat);
    return target_ptr.move();
}

pub fn chatFocusAndClear(
    rt: Runtime,
    allocator: std.mem.Allocator,
    ctx: RequestContext,
    verified_out: ?*session.VerifiedInput,
    reply: *Reply,
) !void {
    if (ctx.exec.isCancelled()) {
        reply.state = .cancelled;
        return;
    }
    const batch = try keyboard.Batch.prepare(.clear);
    var focused = (try acquireChatFocus(rt, allocator, ctx, .wrong_input, false, verified_out, reply)) orelse return;
    defer focused.deinit();
    try sendAuthorizedBatch(ctx.window.hwnd, batch, ctx, .cleared, .wrong_window, reply);
}

pub fn moveFocus(
    rt: Runtime,
    allocator: std.mem.Allocator,
    ctx: RequestContext,
    verified_out: ?*session.VerifiedInput,
    reply: *Reply,
) !void {
    var target = (try acquireChatFocus(rt, allocator, ctx, .focus_failed, true, verified_out, reply)) orelse return;
    defer target.deinit();
    var bytes: [16]u8 = undefined;
    std.crypto.random.bytes(&bytes);
    const token = std.fmt.bytesToHex(bytes, .lower);
    reply.clearPayload();
    reply.payload = .{ .focused = token };
    rt.sessions.setFocus(.{
        .hwnd = ctx.window.hwnd,
        .window_pid = win.windowProcessId(ctx.window.hwnd),
        .element = target.clone(),
        .video = ctx.video,
        .token = token,
        .page_token = ctx.page.token,
    });
    reply.state = .focused;
}

test "waitChatFocus keeps waiting across mismatched focus, transient null focus, and ElementNotAvailable" {
    const InputKind = domain.youtube.InputKind;
    const MockWindow = struct {
        fg: bool = true,
        fn isForeground(self: @This()) bool {
            return self.fg;
        }
    };
    const Mock = struct {
        const Focused = struct { kind: InputKind, element: usize };
        const Outcome = union(enum) {
            wrong_input,
            document_changed,
            matched: Focused,
        };
        polls: usize = 0,
        switch_at: usize,
        transient_unavailable_until: usize = 0,
        video: uia_core.Video = "ZigTest0001".*,

        fn focusedInputScoped(self: *@This(), _: *const MockWindow, expected: ?usize, _: ?usize) !Outcome {
            self.polls += 1;
            if (self.polls <= self.transient_unavailable_until) return error.ElementNotAvailable;
            if (self.polls < self.switch_at) return .wrong_input;
            if (expected != null and expected.? != 2) return .wrong_input;
            return .{ .matched = .{ .kind = .chat, .element = 2 } };
        }
        fn readVideo(self: *@This(), _: *const MockWindow) !?uia_core.Video {
            return self.video;
        }
    };
    const fg_window: MockWindow = .{ .fg = true };
    var transitions: Mock = .{ .switch_at = 3 };
    try std.testing.expectEqual(protocol.State.focused, try waitChatFocusImpl(&transitions, &fg_window, @as(usize, 2), transitions.video, null, .{}, 100, 1));
    try std.testing.expectEqual(@as(usize, 3), transitions.polls);

    var transient: Mock = .{ .switch_at = 3, .transient_unavailable_until = 2 };
    try std.testing.expectEqual(protocol.State.focused, try waitChatFocusImpl(&transient, &fg_window, @as(usize, 2), transient.video, null, .{}, 100, 1));
    try std.testing.expectEqual(@as(usize, 3), transient.polls);

    var stuck: Mock = .{ .switch_at = 1000 };
    try std.testing.expectEqual(protocol.State.focus_failed, try waitChatFocusImpl(&stuck, &fg_window, @as(usize, 2), stuck.video, null, .{}, 15, 2));
    try std.testing.expect(stuck.polls >= 2);

    const bg_window: MockWindow = .{ .fg = false };
    var background: Mock = .{ .switch_at = 1 };
    try std.testing.expectEqual(protocol.State.wrong_window, try waitChatFocusImpl(&background, &bg_window, @as(usize, 2), background.video, null, .{}, 100, 1));
    try std.testing.expectEqual(@as(usize, 0), background.polls);

    var shared: protocol.SharedState = .{};
    const epoch = shared.cancelEpoch();
    _ = shared.bumpCancelEpoch();
    var epoch_wait: Mock = .{ .switch_at = 1000 };
    try std.testing.expectEqual(protocol.State.cancelled, try waitChatFocusImpl(&epoch_wait, &fg_window, @as(usize, 2), epoch_wait.video, null, .{
        .shared = &shared,
        .cancel_epoch = epoch,
    }, 500, 25));
    try std.testing.expectEqual(@as(usize, 0), epoch_wait.polls);
}
