//! Level-2 Worker input operations: focus discovery, fail-closed verification, and keyboard delivery.
const std = @import("std");
const domain = @import("domain");
const framing = @import("worker_frame");
const keyboard = @import("worker_keyboard");
const pages = @import("pages.zig");
const session = @import("session.zig");
const uia = @import("uia.zig");
const win = @import("windows.zig");

const eq = std.mem.eql;
const Reply = session.Reply;
const RequestContext = session.RequestContext;

pub const Runtime = struct {
    client: *uia.Client,
    sessions: *session.PageSessionCache,
    focus: *?session.FocusProof,
    prepared_input: *?session.PreparedInput,
};

fn replaceFocus(slot: *?session.FocusProof, next: session.FocusProof) void {
    if (slot.*) |*prev| prev.deinit();
    slot.* = next;
}

fn replacePreparedInput(slot: *?session.PreparedInput, next: session.PreparedInput) void {
    if (slot.*) |*prev| prev.deinit();
    slot.* = next;
}

fn cancelledByPermit(permit: ?*const keyboard.Authorization, reply: *Reply) bool {
    if (permit) |p| {
        if (!p.live()) {
            reply.state = .cancelled;
            reply.detail = "";
            return true;
        }
    }
    return false;
}

pub fn tryAlreadyFocusedChat(
    rt: Runtime,
    window: *uia.Window,
    video: uia.Video,
    page: ?*win.Element,
    page_token: ?[32]u8,
    obs: *uia.RequestObservation,
) !win.ComPtr(win.Element) {
    const cached = rt.sessions.cachedChat(window.hwnd, page_token, video);
    return rt.client.tryObservedFocusedChat(window, cached, page, obs);
}

fn confirmFocusedStillValid(
    rt: Runtime,
    window: *uia.Window,
    video: uia.Video,
    element: *win.Element,
    permit: ?*const keyboard.Authorization,
    lost_focus_state: framing.State,
    fg_loss_state: framing.State,
    reply: *Reply,
) !bool {
    if (cancelledByPermit(permit, reply)) return false;
    if (!try session.sameVideo(rt.client, window, video)) {
        reply.state = .changed;
        return false;
    }
    if (!window.isForeground()) {
        reply.state = fg_loss_state;
        return false;
    }
    if (cancelledByPermit(permit, reply)) return false;
    if (!try rt.client.stillFocused(window, element)) {
        reply.state = lost_focus_state;
        return false;
    }
    if (cancelledByPermit(permit, reply)) return false;
    if (!window.isForeground()) {
        reply.state = fg_loss_state;
        return false;
    }
    return true;
}

fn recordVerifiedChat(
    rt: Runtime,
    window: *uia.Window,
    video: uia.Video,
    page: ?*win.Element,
    page_token: ?[32]u8,
    verified_chat: ?*win.ComPtr(win.Element),
    element: *win.Element,
) void {
    if (page_token != null or page == null or verified_chat == null) {
        rt.sessions.storeChat(window.hwnd, page_token, video, element);
    } else {
        verified_chat.?.resetRetained(element);
    }
}

pub fn verify(
    rt: Runtime,
    window: *uia.Window,
    video: uia.Video,
    expected_input: ?*win.Element,
    require_chat: bool,
    page: ?*win.Element,
    page_token: ?[32]u8,
    prepare: bool,
    permit: ?*const keyboard.Authorization,
    obs: ?*uia.RequestObservation,
    verified_chat: ?*win.ComPtr(win.Element),
    reply: *Reply,
) !?domain.youtube.InputKind {
    if (cancelledByPermit(permit, reply)) return null;
    if (!window.isForeground()) {
        reply.state = .wrong_input;
        return null;
    }
    const cached_chat = rt.sessions.cachedChat(window.hwnd, page_token, video);
    // `focusedInputObserved` uniformly enforces `expected_document` (`page`) on every return path.
    var focused = switch (try rt.client.focusedInputObserved(window, expected_input, cached_chat, page, obs)) {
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
    if (!try confirmFocusedStillValid(rt, window, video, focused.element.get().?, permit, .wrong_input, .wrong_input, reply))
        return null;
    if (focused.kind == .chat) {
        recordVerifiedChat(rt, window, video, page, page_token, verified_chat, focused.element.get().?);
    }
    reply.state = .ok;
    reply.detail = focused.kind.name();
    if (prepare) {
        if (page_token) |token| {
            replacePreparedInput(rt.prepared_input, .{
                .element = focused.element.clone(),
                .page_token = token,
                .kind = focused.kind,
                .used_focus_proof = require_chat,
            });
        }
    }
    return focused.kind;
}

fn markSendUnknown(reply: *Reply) void {
    reply.state = .unknown;
    reply.detail = "";
}

fn sendAuthorizedBatch(
    allocator: std.mem.Allocator,
    hwnd: usize,
    batch: keyboard.Batch,
    permit: keyboard.Authorization,
    committed_state: framing.State,
    foreground_loss_state: framing.State,
    obs: *uia.RequestObservation,
    reply: *Reply,
) !void {
    // Reset prior `.ok` from verify() before allocating buffers; `.unknown` is only set right before the first SendInput.
    reply.state = .unavailable;
    reply.detail = "";
    defer obs.invalidate();
    batch.sendNotifying(allocator, @ptrFromInt(hwnd), permit, reply, markSendUnknown) catch |failure| switch (failure) {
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

pub fn deliverVerifiedInput(
    rt: Runtime,
    allocator: std.mem.Allocator,
    ctx: RequestContext,
    expected_input: ?*win.Element,
    require_chat: bool,
    expected_kind: ?domain.youtube.InputKind,
    reply: *Reply,
) !void {
    const permit = (ctx.permit orelse {
        reply.state = .cancelled;
        return;
    }).*;
    if (!permit.live()) {
        reply.state = .cancelled;
        return;
    }
    const is_insert = ctx.mode == .input_insert or ctx.mode == .verify_and_insert;
    // Prefer inline binary frame payload (<= 16 KiB) and fall back to SHM only for > 16 KiB.
    var shm_payload: ?keyboard.PayloadView = if (is_insert and ctx.req.inline_payload == null)
        try keyboard.PayloadView.open(ctx.req.cancel_token, try ctx.req.payloadByteCount())
    else
        null;
    defer if (shm_payload) |*view| view.close();
    const effect: keyboard.Effect = switch (ctx.mode) {
        .chat_enter, .verify_and_enter => .enter,
        .chat_clear => .clear,
        .input_insert, .verify_and_insert => .{ .insert = ctx.req.inline_payload orelse shm_payload.?.text },
        else => unreachable,
    };
    const batch = keyboard.Batch.prepare(effect) catch |failure| switch (failure) {
        error.TextContainsEditingKey => {
            reply.state = .invalid_text;
            return;
        },
        else => return failure,
    };
    const verified_kind = (try verify(rt, ctx.window, ctx.video, expected_input, require_chat, ctx.page.?, ctx.page_token, false, ctx.permit, ctx.obs, ctx.verified_chat, reply)) orelse return;
    if (expected_kind) |kind| {
        if (verified_kind != kind) {
            reply.state = .changed;
            reply.detail = "";
            return;
        }
    }
    const fg_loss = ctx.mode.spec().foregroundLossState() orelse .wrong_input;
    try sendAuthorizedBatch(allocator, ctx.window.hwnd, batch, permit, ctx.committed_state.?, fg_loss, ctx.obs, reply);
}

pub fn commitInput(rt: Runtime, allocator: std.mem.Allocator, ctx: RequestContext, reply: *Reply) !void {
    const prepared = ctx.prepared_input.?;
    if (ctx.mode == .chat_clear and !prepared.used_focus_proof) {
        reply.state = .wrong_input;
        return;
    }
    return deliverVerifiedInput(rt, allocator, ctx, prepared.element.get(), ctx.mode != .input_insert, prepared.kind, reply);
}

/// Composite fail-closed verification + key delivery in one IPC round-trip (verify_and_insert / verify_and_enter).
pub fn verifyAndCommit(rt: Runtime, allocator: std.mem.Allocator, ctx: RequestContext, reply: *Reply) !void {
    // Focus proof (hwnd, token, video) has already been validated in Worker.execute's single auth/context phase.
    const expected_input: ?*win.Element = if (ctx.req.token.len != 0) ctx.proof.?.element.get() else null;
    const require_chat = ctx.mode == .verify_and_enter or expected_input != null;
    return deliverVerifiedInput(rt, allocator, ctx, expected_input, require_chat, null, reply);
}

/// Shared fail-closed chat discovery & focus confirmation for both `chat_focus` and `chat_focus_and_clear`.
pub fn acquireChatFocus(
    rt: Runtime,
    window: *uia.Window,
    video: uia.Video,
    page: ?*win.Element,
    page_token: ?[32]u8,
    permit: ?*const keyboard.Authorization,
    already_lost_state: framing.State,
    mark_unknown_on_setfocus: bool,
    obs: *uia.RequestObservation,
    verified_chat: ?*win.ComPtr(win.Element),
    reply: *Reply,
) !?win.ComPtr(win.Element) {
    if (cancelledByPermit(permit, reply)) return null;
    var already = try tryAlreadyFocusedChat(rt, window, video, page, page_token, obs);
    if (already.get() != null) {
        errdefer already.deinit();
        if (!try confirmFocusedStillValid(rt, window, video, already.get().?, permit, already_lost_state, .wrong_window, reply)) {
            already.deinit();
            return null;
        }
        recordVerifiedChat(rt, window, video, page, page_token, verified_chat, already.get().?);
        return already.move();
    }
    var target_ptr = switch (try pages.findChatInCached(rt.client, window, page, rt.sessions.cachedChat(window.hwnd, page_token, video), permit)) {
        .missing => {
            rt.sessions.evictChat(window.hwnd, page_token);
            reply.state = .chat_missing;
            return null;
        },
        .ambiguous => {
            rt.sessions.evictChat(window.hwnd, page_token);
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
    if (!try session.validPageContext(rt.client, window, video, page, reply)) {
        target_ptr.deinit();
        return null;
    }
    if (!session.requireForeground(window, reply)) {
        target_ptr.deinit();
        return null;
    }
    if (cancelledByPermit(permit, reply)) {
        target_ptr.deinit();
        return null;
    }
    if (mark_unknown_on_setfocus) reply.state = .unknown;
    try win.check(win.call("SetFocus", target, .{}));
    obs.invalidate();
    const focus_state = try pages.waitChatFocusIn(rt.client, window, target, video, page, permit);
    if (focus_state != .focused) {
        target_ptr.deinit();
        reply.state = focus_state;
        return null;
    }
    if (cancelledByPermit(permit, reply)) {
        target_ptr.deinit();
        return null;
    }
    if (!session.requireForeground(window, reply)) {
        target_ptr.deinit();
        return null;
    }
    recordVerifiedChat(rt, window, video, page, page_token, verified_chat, target);
    return target_ptr.move();
}

/// Composite fail-closed chat discovery/focus + verification + clear key delivery in 1 IPC round-trip.
pub fn chatFocusAndClear(rt: Runtime, allocator: std.mem.Allocator, ctx: RequestContext, reply: *Reply) !void {
    const permit = (ctx.permit orelse {
        reply.state = .cancelled;
        return;
    }).*;
    if (!permit.live()) {
        reply.state = .cancelled;
        return;
    }
    const batch = keyboard.Batch.prepare(.clear) catch |failure| switch (failure) {
        error.TextContainsEditingKey => {
            reply.state = .invalid_text;
            return;
        },
        else => return failure,
    };
    // Do NOT mark `.unknown` on `SetFocus` for `chat_focus_and_clear`: destructive keystrokes are only
    // sent inside `sendAuthorizedBatch` (whose `markSendUnknown` callback triggers right before `SendInput`).
    var focused = (try acquireChatFocus(rt, ctx.window, ctx.video, ctx.page, ctx.page_token, ctx.permit, .wrong_input, false, ctx.obs, ctx.verified_chat, reply)) orelse return;
    defer focused.deinit();
    const fg_loss = ctx.mode.spec().foregroundLossState() orelse .wrong_window;
    try sendAuthorizedBatch(allocator, ctx.window.hwnd, batch, permit, .cleared, fg_loss, ctx.obs, reply);
}

pub fn moveFocus(
    rt: Runtime,
    allocator: std.mem.Allocator,
    window: *uia.Window,
    video: uia.Video,
    page: ?*win.Element,
    page_token: ?[32]u8,
    obs: *uia.RequestObservation,
    verified_chat: ?*win.ComPtr(win.Element),
    reply: *Reply,
) !void {
    var target = (try acquireChatFocus(rt, window, video, page, page_token, null, .focus_failed, true, obs, verified_chat, reply)) orelse return;
    defer target.deinit();
    var bytes: [16]u8 = undefined;
    std.crypto.random.bytes(&bytes);
    const token = std.fmt.bytesToHex(bytes, .lower);
    reply.detail = try allocator.dupe(u8, &token);
    replaceFocus(rt.focus, .{ .hwnd = window.hwnd, .element = target.clone(), .video = video, .token = token });
    reply.state = .focused;
}
