const std = @import("std");
const domain = @import("domain");
const spec_constants = @import("spec_constants");
const framing = @import("worker_frame");
const input_channel = @import("input_channel");
const win = @import("windows.zig");
const uia = @import("uia.zig");
const sdk = win.sdk;
const eq = std.mem.eql;
const contains = std.ascii.indexOfIgnoreCase;

pub const ChatSearch = union(enum) {
    missing,
    ambiguous,
    cancelled,
    target: win.ComPtr(win.Element),
};

pub fn findChat(client: *uia.Client, window: *uia.Window) !ChatSearch {
    return findChatIn(client, window, null);
}

pub fn findChatIn(client: *uia.Client, window: *uia.Window, page: ?*win.Element) !ChatSearch {
    return findChatInCached(client, window, page, null, null);
}

pub fn findChatInCached(
    client: *uia.Client,
    window: *uia.Window,
    page: ?*win.Element,
    cached_chat: ?*win.Element,
    permit: ?*const input_channel.Authorization,
) !ChatSearch {
    if (permit) |p| if (!p.live()) return .cancelled;
    var owned_root: win.ComPtr(win.Element) = .{};
    defer owned_root.deinit();
    const root = page orelse blk: {
        owned_root = try client.root(window.hwnd);
        break :blk owned_root.get().?;
    };
    const condition = try client.chatCondition();
    const cache = try client.chatCache();
    if (permit) |p| if (!p.live()) return .cancelled;
    var iter = try uia.ElementArrayIter.init(root, sdk.TreeScope_Descendants, condition, cache);
    defer iter.deinit();
    var found: win.ComPtr(win.Element) = .{};
    defer found.deinit();
    var stack = std.heap.stackFallback(1024, std.heap.c_allocator);
    var arena = std.heap.ArenaAllocator.init(stack.get());
    defer arena.deinit();
    const temp = arena.allocator();
    while (true) {
        if (permit) |p| if (!p.live()) return .cancelled;
        var candidate_ptr = (try iter.next()) orelse break;
        defer candidate_ptr.deinit();
        _ = arena.reset(.retain_capacity);
        const candidate = candidate_ptr.get().?;
        // Filter cheap cached properties before incurring cross-process COM calls.
        const enabled = win.flag("get_CachedIsEnabled", candidate) catch |err| if (win.isTransientElementError(err)) continue else return err;
        const offscreen = win.flag("get_CachedIsOffscreen", candidate) catch |err| if (win.isTransientElementError(err)) continue else return err;
        if (!enabled or offscreen) continue;
        const id = win.string(temp, "get_CachedAutomationId", candidate) catch |err| if (win.isTransientElementError(err)) continue else return err;
        const name = win.string(temp, "get_CachedName", candidate) catch |err| if (win.isTransientElementError(err)) continue else return err;
        const decision = domain.youtube.inspectCandidate(id, name);
        if (!decision.possible) continue;
        // Skip comment-only candidates before ValuePattern/TextPattern or ancestor COM calls.
        if (!decision.chat and decision.direct_kind != .chat) continue;
        const editable = win.editableCached(candidate) catch |err| if (win.isTransientElementError(err)) continue else return err;
        if (!editable) continue;

        const is_chat = if (decision.direct_kind == .chat and page != null)
            true
        else if (cached_chat != null and (cached_chat.? == candidate or (client.same(cached_chat.?, candidate) catch |err| if (win.isTransientElementError(err)) false else return err)))
            true
        else if (decision.direct_kind == .chat) blk: {
            var doc = client.documentOfWithCache(window, candidate) catch |err| if (win.isTransientElementError(err)) continue else return err;
            defer doc.deinit();
            break :blk doc.get() != null;
        } else blk: {
            var resolved = client.resolveInputAncestry(candidate, window, temp, decision, id, false, page != null) catch |err| if (win.isTransientElementError(err)) continue else return err;
            defer resolved.deinit();
            break :blk resolved.kind == .chat;
        };
        if (!is_chat) continue;
        if (found.get() != null) return .ambiguous;
        found = win.ComPtr(win.Element).initRetained(candidate);
    }
    if (found.get() == null) return .missing;
    return .{ .target = found.move() };
}

pub const focus_wait_ms: u64 = spec_constants.focus_wait_ms;

pub fn waitChatFocusIn(
    client: *uia.Client,
    window: *uia.Window,
    target: *win.Element,
    video: uia.Video,
    page: ?*win.Element,
    permit: ?*const input_channel.Authorization,
) !framing.State {
    return waitChatFocusImpl(client, window, target, video, page, permit, focus_wait_ms, spec_constants.focus_poll_ms);
}

fn waitChatFocusImpl(
    client: anytype,
    window: anytype,
    target: anytype,
    video: uia.Video,
    page: ?@TypeOf(target),
    permit: ?*const input_channel.Authorization,
    timeout_ms: u64,
    poll_ms: u64,
) !framing.State {
    var budget: uia.WaitBudget = .{
        .permit = permit,
        .max_wait_ms = timeout_ms,
        .poll_ms = poll_ms,
    };
    try budget.start();
    while (true) {
        if (budget.checkBeforeStep() == .cancelled) return .cancelled;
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
                // `focusedInputScoped` already verified `page` document ownership on every return path.
                if (owned_focused.kind == .chat) {
                    if (budget.checkBeforeStep() == .cancelled) return .cancelled;
                    const latest = try client.readVideo(window) orelse return .changed;
                    if (!eq(u8, &latest, &video)) return .changed;
                    if (budget.checkBeforeStep() == .cancelled) return .cancelled;
                    if (!window.isForeground()) return .wrong_window;
                    const focused_now = try client.stillFocused(window, target);
                    if (budget.checkBeforeStep() == .cancelled) return .cancelled;
                    if (!window.isForeground()) return .wrong_window;
                    return if (focused_now) .focused else .focus_failed;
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
    return if (eq(u8, &latest, &video)) .focus_failed else .changed;
}

const Launcher = domain.youtube.Launcher;
const Candidate = struct { kind: Launcher, panel_id: bool };
pub const containsWord = domain.text.containsWord;
const classifyLauncher = domain.youtube.classifyLauncher;

fn launcherWithCache(client: *uia.Client, window: *uia.Window, element: *win.Element, allocator: std.mem.Allocator, in_bound_page: bool) !?Candidate {
    const is_enabled = try win.flag("get_CachedIsEnabled", element);
    const is_offscreen = try win.flag("get_CachedIsOffscreen", element);
    if (!is_enabled or is_offscreen) return null;
    const id = try win.string(allocator, "get_CachedAutomationId", element);
    const class = try win.string(allocator, "get_CachedClassName", element);
    const name = try win.string(allocator, "get_CachedName", element);
    const kind = classifyLauncher(id, class, name) orelse return null;
    if (!in_bound_page and !try window.belongs(element)) return null;
    const cache = try client.ancestorCache();
    var walk = uia.AncestorWalker.init(client.raw.get().?, cache, element, uia.max_dom_ancestor_depth);
    defer walk.deinit();
    var contextual = false;
    var collapsed = false;
    while (walk.node() != null) {
        if (!contextual or (kind == .collapsed and !collapsed)) {
            const found_id = if (walk.depth == 0) id else walk.automationId(allocator) catch |err| switch (err) {
                error.InvalidElementText => "",
                else => return err,
            };
            const found_class = if (walk.depth == 0) class else walk.className(allocator) catch |err| switch (err) {
                error.InvalidElementText => "",
                else => return err,
            };
            for ([_][]const u8{ found_id, found_class }) |value| {
                contextual = contextual or contains(value, "yt-live-chat") != null or contains(value, "yt-reaction-control-panel") != null;
                collapsed = collapsed or containsWord(value, "collapsed-button");
            }
        }
        if (try walk.controlType() == sdk.UIA_DocumentControlTypeId) {
            if (!contextual or (kind == .collapsed and !collapsed)) return null;
            return .{ .kind = kind, .panel_id = std.ascii.eqlIgnoreCase(id, "reaction-control-panel") };
        }
        if (try walk.nativeHandle() == @as(sdk.UIA_HWND, @ptrFromInt(window.hwnd))) break;
        if (contextual and (kind != .collapsed or collapsed)) {
            if (in_bound_page) {
                return .{ .kind = kind, .panel_id = std.ascii.eqlIgnoreCase(id, "reaction-control-panel") };
            }
            if (window.document_walker.get()) |doc_walker| {
                walk.walker = doc_walker;
                walk.cache = try client.documentCache();
            }
        }
        try walk.advance();
    }
    return null;
}

const Choice = struct {
    element: win.ComPtr(win.Element) = .{},
    count: usize = 0,

    fn record(self: *Choice, element: *win.Element) void {
        self.count += 1;
        if (self.count != 1) return;
        self.element = win.ComPtr(win.Element).initRetained(element);
    }

    fn result(self: *Choice) win.ComPtr(win.Element) {
        if (self.count != 1) return .{};
        return self.element.move();
    }

    fn deinit(self: *Choice) void {
        self.element.deinit();
    }
};

pub fn findLauncher(client: *uia.Client, window: *uia.Window) !win.ComPtr(win.Element) {
    return findLauncherIn(client, window, null);
}

pub fn findLauncherIn(client: *uia.Client, window: *uia.Window, page: ?*win.Element) !win.ComPtr(win.Element) {
    var owned_root: win.ComPtr(win.Element) = .{};
    defer owned_root.deinit();
    const root = page orelse blk: {
        owned_root = try client.root(window.hwnd);
        break :blk owned_root.get().?;
    };
    const condition = try client.launcherCondition();
    const cache = try client.launcherCache();
    var iter = try uia.ElementArrayIter.init(root, sdk.TreeScope_Descendants, condition, cache);
    defer iter.deinit();
    var buttons: Choice = .{};
    defer buttons.deinit();
    var panels: Choice = .{};
    defer panels.deinit();
    var all: Choice = .{};
    defer all.deinit();
    var stack = std.heap.stackFallback(4096, std.heap.c_allocator);
    var arena = std.heap.ArenaAllocator.init(stack.get());
    defer arena.deinit();
    const temp = arena.allocator();
    while (try iter.next()) |owned_el| {
        _ = arena.reset(.retain_capacity);
        var element_ptr = owned_el;
        defer element_ptr.deinit();
        const element = element_ptr.get().?;
        const match = (launcherWithCache(client, window, element, temp, page != null) catch |err| if (win.isTransientElementError(err)) continue else return err) orelse continue;
        if (match.kind == .collapsed) buttons.record(element);
        if (match.panel_id) panels.record(element);
        all.record(element);
    }
    if (buttons.count != 0) return buttons.result();
    const panel = panels.result();
    return if (panel.get() != null) panel else all.result();
}

pub fn hoverPoint(client: *uia.Client, target: *win.Element) !?win.Point {
    var point: win.Point = undefined;
    var known: sdk.BOOL = sdk.FALSE;
    win.check(win.call("GetClickablePoint", target, .{ &point, &known })) catch |err| {
        if (win.isTransientElementError(err)) return null;
        return err;
    };
    if (known == sdk.FALSE) return null;
    const nav_cache = try client.documentCache();
    const raw_hit = win.objectOrNull(win.Element, "ElementFromPointBuildCache", client.automation.get().?, .{ point, nav_cache }) catch |err| {
        if (win.isTransientElementError(err)) return null;
        return err;
    };
    var hit = win.ComPtr(win.Element).fromOwned(raw_hit);
    defer hit.deinit();
    for (0..12) |_| {
        const element = hit.get() orelse return null;
        const matched = client.same(target, element) catch |err| {
            if (win.isTransientElementError(err)) return null;
            return err;
        };
        if (matched) return point;
        const role = win.get(i32, "get_CachedControlType", element, .{}) catch |err| {
            if (win.isTransientElementError(err)) return null;
            return err;
        };
        if (role == sdk.UIA_WindowControlTypeId) return null;
        const parent = win.objectOrNull(win.Element, "GetParentElementBuildCache", client.raw.get().?, .{ element, nav_cache }) catch |err| {
            if (win.isTransientElementError(err)) return null;
            return err;
        };
        hit.reset(parent);
    }
    return null;
}

test "launcher labels preserve priority and require complete class words" {
    try std.testing.expectEqual(Launcher.collapsed, classifyLauncher("reaction-control-panel", "icon yt-reaction-control-panel-button-view-model active", "React").?);
    try std.testing.expectEqual(Launcher.panel, classifyLauncher("reaction-control-panel", "", "Other").?);
    try std.testing.expectEqual(Launcher.labelled, classifyLauncher("", "", "リアクションを表示").?);
    try std.testing.expect(classifyLauncher("", "not_yt-reaction-control-panel-button-view-model", "") == null);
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
        video: uia.Video = "ZigTest0001".*,

        fn focusedInputScoped(self: *@This(), _: *const MockWindow, expected: ?usize, _: ?usize) !Outcome {
            self.polls += 1;
            if (self.polls <= self.transient_unavailable_until) return error.ElementNotAvailable;
            if (self.polls < self.switch_at) return .wrong_input;
            if (expected != null and expected.? != 2) return .wrong_input;
            return .{ .matched = .{ .kind = .chat, .element = 2 } };
        }
        fn readVideo(self: *@This(), _: *const MockWindow) !?uia.Video {
            return self.video;
        }
        fn stillFocused(_: *@This(), _: *const MockWindow, target: usize) !bool {
            return target == 2;
        }
    };
    const fg_window: MockWindow = .{ .fg = true };
    var transitions: Mock = .{ .switch_at = 3 };
    try std.testing.expectEqual(framing.State.focused, try waitChatFocusImpl(&transitions, &fg_window, @as(usize, 2), transitions.video, null, null, 100, 1));
    try std.testing.expectEqual(@as(usize, 3), transitions.polls);

    var transient: Mock = .{ .switch_at = 3, .transient_unavailable_until = 2 };
    try std.testing.expectEqual(framing.State.focused, try waitChatFocusImpl(&transient, &fg_window, @as(usize, 2), transient.video, null, null, 100, 1));
    try std.testing.expectEqual(@as(usize, 3), transient.polls);

    var stuck: Mock = .{ .switch_at = 1000 };
    try std.testing.expectEqual(framing.State.focus_failed, try waitChatFocusImpl(&stuck, &fg_window, @as(usize, 2), stuck.video, null, null, 15, 2));
    try std.testing.expect(stuck.polls >= 2);

    const bg_window: MockWindow = .{ .fg = false };
    var background: Mock = .{ .switch_at = 1 };
    try std.testing.expectEqual(framing.State.wrong_window, try waitChatFocusImpl(&background, &bg_window, @as(usize, 2), background.video, null, null, 100, 1));
    try std.testing.expectEqual(@as(usize, 0), background.polls);

    var cancel = try input_channel.Cancellation.create();
    defer cancel.close();
    cancel.cancel();
    const auth: input_channel.Authorization = .{ .cancellation = cancel.handle, .pipe = null };
    var cancelled_wait: Mock = .{ .switch_at = 1000 };
    try std.testing.expectEqual(framing.State.cancelled, try waitChatFocusImpl(&cancelled_wait, &fg_window, @as(usize, 2), cancelled_wait.video, null, &auth, 500, 25));
    try std.testing.expectEqual(@as(usize, 0), cancelled_wait.polls);
}
