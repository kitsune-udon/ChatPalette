//! Level-2 Worker reaction operations: launcher hover, button registration capture, check, and send.
const std = @import("std");
const framing = @import("worker_frame");
const pages = @import("pages.zig");
const reactions = @import("reactions.zig");
const session = @import("session.zig");
const uia = @import("uia.zig");
const win = @import("windows.zig");

const Reply = session.Reply;

pub const Runtime = struct {
    client: *uia.Client,
    registry: *reactions.Registry,
};

pub fn hover(rt: Runtime, window: *uia.Window, video: uia.Video, page: ?*win.Element, obs: *uia.RequestObservation, reply: *Reply) !void {
    var target = try pages.findLauncherIn(rt.client, window, page);
    defer target.deinit();
    const target_el = target.get() orelse {
        if (!session.requireForeground(window, reply)) return;
        if (!try session.activePageMatches(rt.client, window, page, reply)) return;
        reply.state = .unsupported;
        return;
    };
    const point = (try pages.hoverPoint(rt.client, target_el)) orelse {
        if (!session.requireForeground(window, reply)) return;
        if (!try session.activePageMatches(rt.client, window, page, reply)) return;
        reply.state = .unsupported;
        return;
    };
    // Intentional TOCTOU recheck (`obs = null`) after `findLauncherIn` + `hoverPoint` before cursor side effect.
    // `findLauncherIn` already searched strictly inside `page` when `page != null`, so redundant `inDocumentCached` is unnecessary.
    if (!try session.validPageContext(rt.client, window, video, page, reply)) return;
    if (!session.requireForeground(window, reply)) return;
    if (win.sdk.SetPhysicalCursorPos(point.x, point.y) != win.sdk.FALSE) {
        obs.invalidate();
        reply.state = .hovered;
    } else {
        reply.state = .unavailable;
    }
}

pub fn captureReaction(
    rt: Runtime,
    allocator: std.mem.Allocator,
    window: *uia.Window,
    video: uia.Video,
    req: framing.ParsedRequest,
    page: ?*win.Element,
    obs: *uia.RequestObservation,
    reply: *Reply,
) !void {
    if (!try session.activePageMatchesObserved(rt.client, window, page, obs, reply)) return;
    const point: win.Point = .{
        .x = req.x_num orelse 0,
        .y = req.y_num orelse 0,
    };
    const captured = rt.registry.capture(allocator, rt.client, window, point, page) catch |err| {
        if (err != error.WrongWindow) return err;
        if (try session.activePageMatches(rt.client, window, page, reply)) reply.state = .wrong_window;
        return;
    };
    defer if (captured.tokens) |tokens| reactions.freeTokens(allocator, tokens);
    const detail = if (captured.tokens) |tokens| detail: {
        if (!try session.sameVideo(rt.client, window, video)) {
            reply.state = .changed;
            return;
        }
        const entry: reactions.Registration = .{ .browser = try reactions.windowBrowserName(allocator, window), .tokens = tokens };
        break :detail try std.json.Stringify.valueAlloc(allocator, entry, .{});
    } else captured.detail;
    if (!try session.activePageMatches(rt.client, window, page, reply)) return;
    reply.state = if (captured.tokens == null) .unsupported else .captured;
    reply.detail = detail;
}

pub fn react(
    rt: Runtime,
    allocator: std.mem.Allocator,
    window: *uia.Window,
    video: uia.Video,
    req: framing.ParsedRequest,
    scope: ?reactions.Scope,
    obs: *uia.RequestObservation,
    reply: *Reply,
) !void {
    const page = if (scope) |bound| bound.document else null;
    const send = req.mode == .reaction_send;
    const index = if (send) (if (req.reaction_num) |num|
        (if (num >= 1 and num <= framing.max_reaction_index) @as(usize, num - 1) else null)
    else
        null) orelse {
        reply.detail = "InvalidReaction";
        return;
    } else 0;
    if (!session.requireForeground(window, reply)) return;
    const browser = try reactions.windowBrowserName(allocator, window);
    const registration = rt.registry.registration(browser);
    // For `reaction_send` with a registered browser, the post-lookup `activePageMatches` (miss/unsupported)
    // and pre-invoke `validPageContext` (L129) already enforce fail-closed page & video checks without a
    // redundant pre-lookup `activePageMatchesObserved` round-trip. Keep it for read-only `reaction_check`
    // and for `registration == null` (preserving `.changed` vs `.not_registered` precedence).
    if (!send or registration == null) {
        if (!try session.activePageMatchesObserved(rt.client, window, page, obs, reply)) return;
    }
    const reg = registration orelse {
        reply.state = .not_registered;
        return;
    };
    const found = try rt.registry.find(allocator, rt.client, window, video, reg, scope, if (send) index else null);
    const group = found.group orelse {
        if (!try session.activePageMatches(rt.client, window, page, reply)) return;
        reply.state = .menu_closed;
        reply.detail = found.detail;
        return;
    };
    if (!session.requireForeground(window, reply)) return;
    var pattern: ?win.Invoker = null;
    defer if (pattern) |*invoke| invoke.deinit();
    if (send) {
        const element = group[index].get().?;
        // Both cache hits (BuildUpdatedCache) and cache misses (FindAllBuildCache with reaction_record)
        // already verified fresh IsEnabled && !IsOffscreen moments ago; avoid redundant live COM calls.
        pattern = try win.invokerCached(element);
        if (pattern == null) {
            if (!try session.activePageMatches(rt.client, window, page, reply)) return;
            reply.state = .unsupported;
            return;
        }
    }
    // Always reconfirm both video and active page immediately before `reaction_send` side effects
    // or after a cold DOM lookup. Read-only `reaction_check` cache hits already verified foreground
    // (above) and `activePageMatchesObserved` (at entry) without invalidating `obs`.
    if (!found.cached or send) {
        if (!try session.validPageContext(rt.client, window, video, page, reply)) return;
    }
    if (pattern) |invoke| {
        if (!session.requireForeground(window, reply)) return;
        reply.state = .unknown;
        try invoke.operate();
        obs.invalidate();
        reply.state = .operated;
    } else reply.state = .ready;
}
