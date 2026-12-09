//! Unit and mock-UIA integration tests for the Worker layer.
const std = @import("std");
const domain = @import("domain");
const framing = @import("protocol.zig");
const main = @import("main.zig");
const input_ops = @import("input_ops.zig");
const reactions_mod = @import("reactions.zig");
const session = @import("session.zig");
const uia_core = @import("uia_core.zig");
const uia_chrome = @import("uia_chrome.zig");
const win = @import("windows.zig");

const Worker = main.Worker;
const Mode = main.Mode;
const Reply = main.Reply;
const PageSession = session.PageSession;
const Handle = win.core.HANDLE;

pub fn testMoveFocus(
    worker: *Worker,
    allocator: std.mem.Allocator,
    window: *uia_core.Window,
    video: uia_core.Video,
    page: ?*win.Element,
    page_token: ?[32]u8,
    obs: *uia_chrome.RequestObservation,
    reply: *Reply,
) !void {
    const bound: session.BoundPage = if (page) |doc|
        if (page_token) |tok|
            .{ .document = doc, .token = tok, .token_resolved = true, .saved_video = video }
        else
            .{ .document = doc, .lookup = .foreground }
    else
        .{};
    return input_ops.moveFocus(.{
        .client = &worker.client,
        .sessions = &worker.sessions,
    }, .{
        .window = window,
        .video = video,
        .page = bound,
        .fg_loss_state = .wrong_window,
        .obs = obs,
        .scratch = allocator,
    }, null, reply);
}

pub fn testHover(worker: *Worker, window: *uia_core.Window, video: uia_core.Video, page: ?*win.Element, obs: *uia_chrome.RequestObservation, reply: *Reply) !void {
    const bound: session.BoundPage = if (page) |doc|
        .{ .document = doc, .lookup = .foreground }
    else
        .{};
    return reactions_mod.hover(.{
        .client = &worker.client,
        .sessions = &worker.sessions,
        .registry = &worker.registry,
    }, .{
        .window = window,
        .video = video,
        .page = bound,
        .fg_loss_state = .wrong_window,
        .obs = obs,
        .scratch = std.heap.c_allocator,
    }, reply);
}

pub const Scope = struct { document: *win.Element, token: [32]u8 };

pub fn testReact(
    worker: *Worker,
    allocator: std.mem.Allocator,
    window: *uia_core.Window,
    video: uia_core.Video,
    reaction_num: ?u8,
    scope: ?Scope,
    obs: *uia_chrome.RequestObservation,
    reply: *Reply,
) !void {
    const bound: session.BoundPage = if (scope) |s|
        .{ .document = s.document, .token = s.token, .token_resolved = true, .saved_video = video }
    else
        .{};
    return reactions_mod.react(.{
        .client = &worker.client,
        .sessions = &worker.sessions,
        .registry = &worker.registry,
    }, .{
        .window = window,
        .video = video,
        .page = bound,
        .fg_loss_state = .wrong_window,
        .obs = obs,
        .scratch = allocator,
    }, reaction_num, reply);
}

pub fn putTestWindow(client: *uia_core.UiaCore, window: uia_core.Window) *uia_core.Window {
    return client.windows.push(window);
}

pub fn seedTestSession(sessions: *session.PageSessionCache, hwnd: usize, doc: *win.Element, token: [32]u8, video: uia_core.Video) void {
    _ = sessions.lru.push(.{
        .hwnd = hwnd,
        .element = win.ComPtr(win.Element).initRetained(doc),
        .token = token,
        .video = video,
    });
}

