//! Worker reaction scope, launcher, capture, and send tests.
const std = @import("std");
const domain = @import("domain");
const framing = @import("protocol.zig");
const main = @import("main.zig");
const input_ops = @import("input_ops.zig");
const reactions_mod = @import("reactions.zig");
const session = @import("session.zig");
const uia_core = @import("uia_core.zig");
const uia_chrome = @import("uia_chrome.zig");
const uia_input = @import("uia_input.zig");
const win = @import("windows.zig");
const h = @import("worker_test_helpers.zig");

const Worker = main.Worker;
const Mode = main.Mode;
const Reply = main.Reply;
const PageSession = session.PageSession;
const Handle = win.core.HANDLE;
const testMoveFocus = h.testMoveFocus;
const testHover = h.testHover;
const testReact = h.testReact;
const putTestWindow = h.putTestWindow;
const seedTestSession = h.seedTestSession;

test "all scoped reaction modes reject missing page proof before accessibility lookup" {
    var fresh: Worker = .{ .client = undefined };
    for ([_]framing.PageTarget{ .bind, .{ .token = "0123456789abcdef0123456789abcdef".* } }) |target| {
        for ([_]framing.TypedRequest{
            .{ .hwnd = 1234, .video = "ZigTest0001".*, .page = target, .op = .{ .reaction_capture = .{ .x = 0, .y = 0 } } },
            .{ .hwnd = 1234, .video = "ZigTest0001".*, .page = target, .op = .reaction_check },
        }) |req| {
            var refused: Reply = .{};
            try fresh.execute(std.testing.allocator, req, &refused);
            try std.testing.expectEqual(framing.State.changed, refused.state);
            try std.testing.expectEqual(@as(?[32]u8, null), refused.page);
        }
    }
    var refused_send: Reply = .{};
    try fresh.execute(std.testing.allocator, .{
        .hwnd = 1234,
        .video = "ZigTest0001".*,
        .page = .{ .token = "0123456789abcdef0123456789abcdef".* },
        .op = .{ .reaction_send = .{ .reaction = 1 } },
    }, &refused_send);
    try std.testing.expectEqual(framing.State.changed, refused_send.state);
    try std.testing.expectEqual(@as(?[32]u8, null), refused_send.page);
}

test "launcher discovery tolerates unreadable ancestor attributes but rejects ambiguous launchers" {
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;
    const Node = provider.Node;
    var root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
    var document: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root, .leaf_attributes_fail = true };
    var chat: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &document, .class = provider.text("yt-live-chat-renderer"), .leaf_attributes_fail = true };
    var collapsed_parent: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &chat, .id = provider.text("collapsed-button"), .leaf_attributes_fail = true };
    var labelled: Node = .{ .kind = sdk.UIA_ButtonControlTypeId, .parent = &chat, .name = provider.text("Send a reaction") };
    var panel: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &chat, .id = provider.text("reaction-control-panel") };
    var collapsed: Node = .{ .kind = sdk.UIA_ButtonControlTypeId, .parent = &collapsed_parent, .class = provider.text("yt-reaction-control-panel-button-view-model") };
    var other_collapsed = collapsed;
    var other_panel = panel;
    var broken = labelled;
    broken.parent_fails = true;

    var worker: Worker = .{ .client = provider.client() };
    var window = provider.window();
    window.test_foreground = true;
    for ([_]struct { order: []const *Node, expected: *Node }{
        .{ .order = &.{ &broken, &labelled }, .expected = &labelled },
        .{ .order = &.{ &labelled, &panel }, .expected = &panel },
        .{ .order = &.{ &collapsed, &panel, &labelled }, .expected = &collapsed },
        .{ .order = &.{ &labelled, &panel, &collapsed }, .expected = &collapsed },
    }) |example| {
        provider.setCandidates(&root, example.order);
        var target = try reactions_mod.findLauncherInAllocWithToken(&worker.client, &window, null, .{}, std.testing.allocator);
        defer target.deinit();
        try std.testing.expectEqual(&example.expected.element, target.get() orelse return error.ExpectedLauncher);
    }
    for ([_][]const *Node{ &.{&broken}, &.{ &collapsed, &other_collapsed, &panel, &labelled }, &.{ &panel, &other_panel, &labelled } }) |order| {
        provider.setCandidates(&root, order);
        var reply: Reply = .{};
        var obs: uia_chrome.RequestObservation = .{};
        defer obs.deinit();
        try testHover(&worker, &window, "ZigTest0001".*, null, &obs, &reply);
        try std.testing.expectEqual(framing.State.unsupported, reply.state);
    }
    // Non-foreground window during missing launcher reports .wrong_window rather than .unsupported.
    window.test_foreground = false;
    provider.setCandidates(&root, &.{&broken});
    var bg_reply: Reply = .{};
    var bg_obs: uia_chrome.RequestObservation = .{};
    defer bg_obs.deinit();
    try testHover(&worker, &window, "ZigTest0001".*, null, &bg_obs, &bg_reply);
    try std.testing.expectEqual(framing.State.wrong_window, bg_reply.state);
    // A chat-looking subtree under browser chrome still needs a document.
    chat.parent = &root;
    provider.setCandidates(&root, &.{&labelled});
    var none = try reactions_mod.findLauncherInAllocWithToken(&worker.client, &window, null, .{}, std.testing.allocator);
    defer none.deinit();
    try std.testing.expect(none.get() == null);
    for ([_]*Node{ &collapsed_parent, &chat, &document, &root }) |ancestor|
        try std.testing.expectEqual(@as(usize, 0), ancestor.leaf_reads);
    for ([_]*Node{ &labelled, &panel, &collapsed, &other_collapsed, &other_panel, &broken, &collapsed_parent, &chat, &document, &root }) |node| {
        try std.testing.expectEqual(@as(usize, 0), node.geometry_reads);
        try node.expectReleased();
    }
}

test "cache-hit reaction_check skips redundant address-bar sameVideo COM round-trip" {
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;
    const t = std.testing;
    const Node = provider.Node;

    var root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
    var document: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var address: Node = .{
        .kind = sdk.UIA_EditControlTypeId,
        .id = provider.text("addressEditBox"),
        .value = provider.text("https://www.youtube.com/watch?v=ZigTest0001"),
        .parent = &root,
        .editable = true,
        .focused = false,
    };
    var buttons: [5]Node = .{
        .{ .kind = sdk.UIA_ButtonControlTypeId, .parent = &document, .name = provider.text("Heart"), .class = provider.text("btn"), .invokable = true },
        .{ .kind = sdk.UIA_ButtonControlTypeId, .parent = &document, .name = provider.text("Smile"), .class = provider.text("btn"), .invokable = true },
        .{ .kind = sdk.UIA_ButtonControlTypeId, .parent = &document, .name = provider.text("Party"), .class = provider.text("btn"), .invokable = true },
        .{ .kind = sdk.UIA_ButtonControlTypeId, .parent = &document, .name = provider.text("Wow"), .class = provider.text("btn"), .invokable = true },
        .{ .kind = sdk.UIA_ButtonControlTypeId, .parent = &document, .name = provider.text("100"), .class = provider.text("btn"), .invokable = true },
    };

    var worker: Worker = .{ .client = provider.client(), .registry = .{ .allocator = t.allocator } };
    defer worker.registry.deinit();
    try worker.registry.configureDirect(&.{.{
        .browser = "brave",
        .tokens = .{
            .{ .name = "Heart", .id = "", .class = "btn", .type = 50000 },
            .{ .name = "Smile", .id = "", .class = "btn", .type = 50000 },
            .{ .name = "Party", .id = "", .class = "btn", .type = 50000 },
            .{ .name = "Wow", .id = "", .class = "btn", .type = 50000 },
            .{ .name = "100", .id = "", .class = "btn", .type = 50000 },
        },
    }});
    var window = provider.windowWithDocumentWalker();
    window.test_foreground = true;
    _ = window.storeBrowser(1, "brave");
    const video: uia_core.Video = "ZigTest0001".*;
    const token: [32]u8 = @splat('e');

    // Prime the address element so we can count address value_reads.
    provider.setCandidates(&root, &.{&address});
    _ = try uia_chrome.readVideoObserved(&worker.client, &window, null, std.heap.c_allocator);
    defer if (window.address) |*cached| cached.deinit();
    const before_reads = address.value_reads;

    // Seed unified PageSession with a valid reaction group for (hwnd, token, video, "brave").
    seedTestSession(&worker.sessions, window.hwnd, &document.element, token, video);
    defer worker.sessions.deinit();
    var group: [5]win.ComPtr(win.Element) = undefined;
    for (&buttons, &group) |*btn, *slot| {
        slot.* = win.ComPtr(win.Element).initRetained(&btn.element);
    }
    worker.sessions.storeReactions(window.hwnd, token, video, "brave", group);

    provider.resetCounts();
    provider.setFocusObservations(&buttons[0], &buttons[0]);
    var reply: Reply = .{};
    var obs_check: uia_chrome.RequestObservation = .{};
    defer obs_check.deinit();
    // reaction_check (read-only) cache hit skips redundant address-bar sameVideo COM round-trip.
    try testReact(&worker, t.allocator, &window, video, null, .{ .document = &document.element, .token = token }, &obs_check, &reply);
    try t.expectEqual(before_reads, address.value_reads);
    try t.expectEqual(@as(usize, 0), provider.state.candidate_reads);
    try t.expectEqual(@as(usize, 0), provider.state.get_focused_calls);

    // V26-10B [B5]: reaction_send ALWAYS re-verifies video right before invoking, even on cache hit.
    address.value = provider.text("https://www.youtube.com/watch?v=ZigTest9999");
    var send_reply: Reply = .{};
    var obs_send: uia_chrome.RequestObservation = .{};
    defer obs_send.deinit();
    try testReact(&worker, t.allocator, &window, video, 1, .{ .document = &document.element, .token = token }, &obs_send, &send_reply);
    try t.expect(address.value_reads > before_reads);
    try t.expectEqual(framing.State.changed, send_reply.state);
    try t.expectEqual(@as(usize, 0), buttons[0].invoke_calls);
}

test "P0-3 and P0-4: chat_focus_and_clear rejects same-video tab switch, reaction_send requires scope, and changes_page reports wrong_window" {
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;
    const t = std.testing;
    const Node = provider.Node;

    // P0-4a: unscoped reaction_capture / reaction_check / reaction_send fail closed even before UIA lookup.
    var fresh: Worker = .{ .client = undefined };
    for ([_]framing.TypedRequest{
        .{ .hwnd = provider.hwnd, .video = "ZigTest0001".*, .page = .none, .op = .{ .reaction_capture = .{ .x = 0, .y = 0 } } },
        .{ .hwnd = provider.hwnd, .video = "ZigTest0001".*, .page = .none, .op = .reaction_check },
        .{ .hwnd = provider.hwnd, .video = "ZigTest0001".*, .page = .none, .op = .{ .reaction_send = .{ .reaction = 1 } } },
    }) |req| {
        var refused: Reply = .{};
        try fresh.execute(t.allocator, req, &refused);
        try t.expectEqual(framing.State.changed, refused.state);
    }

    // P0-3a: chat_focus_and_clear with existing PageToken on page_a rejects focus in replacement same-video tab page_b with .changed (without touching SetFocus).
    var root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
    var page_a: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var page_b: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var address: Node = .{
        .kind = sdk.UIA_EditControlTypeId,
        .id = provider.text("addressEditBox"),
        .value = provider.text("https://www.youtube.com/watch?v=ZigTest0001"),
        .parent = &root,
        .editable = true,
        .focused = false,
    };
    var chat_group_a: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &page_a, .class = provider.text("yt-live-chat-text-input-field-renderer") };
    var chat_a: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &chat_group_a, .id = provider.text("input"), .editable = true };
    var page_b_input: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &page_b, .editable = true };

    var worker: Worker = .{ .client = provider.client() };
    const win_ref = putTestWindow(&worker.client, provider.windowWithDocumentWalker());
    win_ref.test_foreground = true;
    const video: uia_core.Video = "ZigTest0001".*;
    const token: [32]u8 = @splat('f');
    seedTestSession(&worker.sessions, provider.hwnd, &page_a.element, token, video);
    provider.setCandidates(&root, &.{&address});
    _ = try uia_chrome.readVideoObserved(&worker.client, win_ref, null, std.heap.c_allocator);
    defer {
        worker.sessions.deinit();
        if (win_ref.address) |*cached| cached.deinit();
    }

    provider.resetCounts();
    provider.setCandidates(&page_a, &.{&chat_a});
    provider.setFocusObservations(&page_b_input, &page_b_input);
    var tab_switch_reply: Reply = .{};
    try worker.execute(t.allocator, .{
        .hwnd = provider.hwnd,
        .video = video,
        .page = .{ .token = token },
        .op = .chat_focus_and_clear,
    }, &tab_switch_reply);
    try t.expectEqual(framing.State.changed, tab_switch_reply.state);
    try t.expectEqual(@as(usize, 0), chat_a.focus_calls);
    try t.expectEqual(@as(usize, 0), provider.state.candidate_reads);

    // P0-4b: foreground loss after binding on changes_page modes reports .wrong_window (not .changed).
    win_ref.test_foreground = false;
    var obs: uia_chrome.RequestObservation = .{};
    defer obs.deinit();
    var fg_loss_reply: Reply = .{};
    const fg_ctx: Worker.RequestContext = .{
        .window = win_ref,
        .video = video,
        .page = .{ .document = &page_a.element, .lookup = .foreground },
        .fg_loss_state = .wrong_window,
        .obs = &obs,
    };
    try t.expect(!try worker.validateResolvedPage(fg_ctx, video, .{ .fg_loss_state = .wrong_window, .reconfirm_new_video = false }, &fg_loss_reply));
    try t.expectEqual(framing.State.wrong_window, fg_loss_reply.state);
}

test "V27-11B regressions: resolve video guard, reaction foreground guard, storeChat ordering, SetFocus unknown, cancel permit, and cross-tab non-input" {
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;
    const t = std.testing;
    const Node = provider.Node;

    var root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
    var doc_a: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var doc_b: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var address: Node = .{
        .kind = sdk.UIA_EditControlTypeId,
        .id = provider.text("addressEditBox"),
        .value = provider.text("https://www.youtube.com/watch?v=ZigTest0002"),
        .parent = &root,
        .editable = true,
        .focused = false,
    };
    var chat_group_a: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &doc_a, .class = provider.text("yt-live-chat-text-input-field-renderer") };
    var chat_a: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &chat_group_a, .id = provider.text("input"), .editable = true, .focused = false };
    var doc_b_button: Node = .{ .kind = sdk.UIA_ButtonControlTypeId, .parent = &doc_b, .name = provider.text("Other"), .focused = true };

    var worker: Worker = .{
        .client = provider.client(),
        .registry = .{ .allocator = t.allocator },
    };
    defer worker.registry.deinit();
    const win_ref = putTestWindow(&worker.client, provider.windowWithDocumentWalker());
    win_ref.test_foreground = true;
    const video_1: uia_core.Video = "ZigTest0001".*;
    const video_2: uia_core.Video = "ZigTest0002".*;
    const token: [32]u8 = @splat('9');
    seedTestSession(&worker.sessions, provider.hwnd, &doc_a.element, token, video_2);
    provider.setCandidates(&root, &.{&address});
    _ = try uia_chrome.readVideoObserved(&worker.client, win_ref, null, std.heap.c_allocator);
    defer {
        worker.sessions.deinit();
        if (win_ref.address) |*cached| cached.deinit();
    }

    // 1. P0-1: `.resolve` with non-empty expected `req.video` mismatches current video -> `.changed` with no page bind.
    defer provider.setFocusObservations(null, null);
    provider.setFocusObservations(&doc_a, &doc_a);
    var resolve_reply: Reply = .{};
    try worker.executeWithContext(t.allocator, .{
        .hwnd = provider.hwnd,
        .video = video_1,
        .page = .bind,
        .op = .resolve,
    }, .{ .deadline = framing.deadlineAfter(framing.resolve_total_ms) }, &resolve_reply);
    try t.expectEqual(framing.State.changed, resolve_reply.state);
    try t.expect(resolve_reply.page == null);

    // 2. P0-2: reaction_capture / reaction_check / reaction_send fail closed with `.wrong_window` before UIA lookup when backgrounded.
    win_ref.test_foreground = false;
    const addr_reads_before = address.value_reads;
    for ([_]framing.TypedRequest{
        .{ .hwnd = provider.hwnd, .video = video_2, .page = .{ .token = token }, .op = .{ .reaction_capture = .{ .x = 10, .y = 10 } } },
        .{ .hwnd = provider.hwnd, .video = video_2, .page = .{ .token = token }, .op = .reaction_check },
        .{ .hwnd = provider.hwnd, .video = video_2, .page = .{ .token = token }, .op = .{ .reaction_send = .{ .reaction = 1 } } },
    }) |req| {
        var bg_reply: Reply = .{};
        try worker.execute(t.allocator, req, &bg_reply);
        try t.expectEqual(framing.State.wrong_window, bg_reply.state);
    }
    try t.expectEqual(addr_reads_before, address.value_reads);
    win_ref.test_foreground = true;

    // 3. Pre-validating FocusProof on verify_and_insert rejects wrong token BEFORE readVideo / findDocumentObservedBudgeted.
    const reads_before_tok = address.value_reads;
    var bad_tok_reply: Reply = .{};
    try worker.execute(t.allocator, .{
        .hwnd = provider.hwnd,
        .video = video_2,
        .page = .{ .token = token },
        .op = .{ .verify_and_insert = .{
            .focus_token = "0123456789abcdef0123456789abcdef".*,
            .text = "x",
        } },
    }, &bad_tok_reply);
    try t.expectEqual(framing.State.wrong_input, bad_tok_reply.state);
    try t.expectEqual(reads_before_tok, address.value_reads);

    // 4. P0-3: chat_focus_and_clear does NOT mark `.unknown` when SetFocus fails before any SendInput.
    provider.resetCounts();
    provider.setCandidates(&doc_a, &.{&chat_a});
    provider.setFocusObservations(&doc_a, &doc_a);
    var setfocus_fail_reply: Reply = .{};
    try t.expectError(error.AutomationUnavailable, worker.execute(t.allocator, .{
        .hwnd = provider.hwnd,
        .video = video_2,
        .page = .{ .token = token },
        .op = .chat_focus_and_clear,
    }, &setfocus_fail_reply));
    try t.expectEqual(@as(usize, 1), chat_a.focus_calls);
    try t.expect(setfocus_fail_reply.state != .unknown);

    // 5. P0-6: findChatInCachedWithToken honours bumped cancel_epoch immediately without reading any candidates.
    var shared: framing.SharedState = .{};
    const epoch = shared.cancelEpoch();
    _ = shared.bumpCancelEpoch();
    provider.resetCounts();
    provider.setCandidates(&doc_a, &.{&chat_a});
    try t.expectEqual(input_ops.ChatSearch.cancelled, try input_ops.findChatInCachedWithToken(&worker.client, win_ref, &doc_a.element, null, .{ .shared = &shared, .cancel_epoch = epoch }, t.allocator));
    try t.expectEqual(@as(usize, 0), provider.state.candidate_reads);

    // 6. uia_input: expected == null with non-input focused in another tab (doc_b != doc_a) returns `.document_changed`.
    provider.resetCounts();
    provider.setFocusObservations(&doc_b_button, &doc_b_button);
    var obs_tab: uia_chrome.RequestObservation = .{};
    defer obs_tab.deinit();
    try t.expectEqual(
        uia_input.FocusedInputResult.document_changed,
        try uia_input.focusedInputObserved(&worker.client, win_ref, null, null, &doc_a.element, &obs_tab, .{}, t.allocator, null),
    );

    // 7. PageSessionCache.cachedChat updates slot LRU tick on hit.
    var lru_cache: session.PageSessionCache = .{};
    defer lru_cache.deinit();
    const tok_1: [32]u8 = @splat('1');
    const tok_2: [32]u8 = @splat('2');
    seedTestSession(&lru_cache, provider.hwnd, &doc_a.element, tok_1, video_1);
    seedTestSession(&lru_cache, provider.hwnd, &doc_b.element, tok_2, video_2);
    lru_cache.storeInput(provider.hwnd, tok_1, video_1, &chat_a.element, .chat);
    lru_cache.storeInput(provider.hwnd, tok_2, video_2, &doc_b_button.element, .chat);
    try t.expect(lru_cache.lru.ticks[1] > lru_cache.lru.ticks[0]);
    try t.expectEqual(&chat_a.element, lru_cache.cachedChat(provider.hwnd, tok_1, video_1).?);
    try t.expect(lru_cache.lru.ticks[0] > lru_cache.lru.ticks[1]);
}

test "V29-13B regressions: react short-circuits background tab before DOM scan, cached_chat fast path, and null-video focus cleanup" {
    const t = std.testing;
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;
    const Node = provider.Node;

    var root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
    var doc_a: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var doc_b: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var chat_box: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &doc_a, .class = provider.text("yt-live-chat-text-input-field-renderer") };
    var chat_a: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &chat_box, .editable = true, .id = provider.text("input") };
    var btn_b: Node = .{ .kind = sdk.UIA_ButtonControlTypeId, .parent = &doc_b, .name = provider.text("Other") };

    const reg_entries = [_]reactions_mod.Registration{.{
        .browser = "brave",
        .tokens = .{
            .{ .name = "Heart", .id = "", .class = "", .type = 50000 },
            .{ .name = "Smile", .id = "", .class = "", .type = 50000 },
            .{ .name = "Party", .id = "", .class = "", .type = 50000 },
            .{ .name = "Surprise", .id = "", .class = "", .type = 50000 },
            .{ .name = "100 points", .id = "", .class = "", .type = 50000 },
        },
    }};
    var worker: Worker = .{
        .client = provider.client(),
        .registry = .{ .allocator = t.allocator },
    };
    defer worker.deinit();
    try worker.registry.configureDirect(&reg_entries);
    var window = provider.window();
    window.test_foreground = true;
    window.browser_len = 5;
    @memcpy(window.browser_buf[0..5], "brave");

    // 1. reaction_ops.react checks activePageMatchesObserved BEFORE registry.find:
    // when focus is on doc_b while bound to doc_a, react returns `.changed` with 0 DOM candidate scans.
    provider.resetCounts();
    provider.setCandidates(&doc_a, &.{&btn_b});
    provider.setFocusObservations(&btn_b, &btn_b);
    var obs_react: uia_chrome.RequestObservation = .{};
    defer obs_react.deinit();
    var reply: Reply = .{};
    const tok_a: [32]u8 = @splat('a');
    const vid_a: uia_core.Video = "ZigTest0001".*;
    try testReact(
        &worker,
        t.allocator,
        &window,
        vid_a,
        null,
        .{ .document = &doc_a.element, .token = tok_a },
        &obs_react,
        &reply,
    );
    try t.expectEqual(framing.State.changed, reply.state);
    try t.expectEqual(@as(usize, 0), provider.state.candidate_reads);

    // 2. focusedInputObserved uses cached_input fast path when focused == cached_input and writes obs.focused_document.
    provider.resetCounts();
    provider.setFocusObservations(&chat_a, &chat_a);
    var obs_chat: uia_chrome.RequestObservation = .{};
    defer obs_chat.deinit();
    switch (try uia_input.focusedInputObserved(&worker.client, &window, null, .{ .element = &chat_a.element, .kind = .chat }, &doc_a.element, &obs_chat, .{}, t.allocator, null)) {
        .matched => |found| {
            var owned = found;
            defer owned.deinit();
            try t.expectEqual(domain.youtube.InputKind.chat, owned.kind);
            try t.expectEqual(&chat_a.element, owned.element.get().?);
        },
        else => return error.ExpectedChatMatch,
    }
    try t.expectEqual(uia_chrome.RequestObservation.FocusedDocState.in_document, obs_chat.focusedDocState());
    try t.expectEqual(&doc_a.element, obs_chat.focusedDocument().?);

    // 3. Navigating to a non-YouTube URL (readVideo == null) clears stale worker.focus.
    var addr: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &root, .value = provider.text("https://example.com/") };
    const win_ref = putTestWindow(&worker.client, window);
    win_ref.address = .{
        .element = win.ComPtr(win.Element).initRetained(&addr.element),
        .check_descendant_focus = false,
    };
    worker.sessions.setFocus(.{
        .hwnd = provider.hwnd,
        .element = win.ComPtr(win.Element).initRetained(&chat_a.element),
        .token = @splat('f'),
        .video = vid_a,
    });
    var nav_reply: Reply = .{};
    try worker.execute(t.allocator, .{ .hwnd = provider.hwnd, .op = .browser_context }, &nav_reply);
    try t.expect(worker.sessions.focus == null);
    win_ref.address.?.deinit();
    win_ref.address = null;
    worker.client.windows.clear();
    obs_react.deinit();
    obs_chat.deinit();

    for ([_]*Node{ &root, &doc_a, &doc_b, &chat_box, &chat_a, &btn_b, &addr }) |node| {
        try node.expectReleased();
    }
}

test "V38 22B regressions: findAddressInChrome BFS path, transient focus cache reset, and reaction_send inactive-tab fast reject" {
    const t = std.testing;
    const provider = @import("uia_test_provider.zig");
    const uia_doc = @import("uia_chrome.zig");
    const sdk = win.sdk;
    const Node = provider.Node;

    // 1. findAddressInChrome primary BFS path runs via TreeScope_Children without touching Document or falling back to Descendants.
    var addr_bar: Node = .{
        .kind = sdk.UIA_EditControlTypeId,
        .name = provider.text("Address and search bar"),
        .editable = true,
        .focused = false,
        .value = provider.text("https://www.youtube.com/watch?v=ZigTest0001"),
    };
    var offscreen_addr: Node = .{
        .kind = sdk.UIA_EditControlTypeId,
        .name = provider.text("Address and search bar"),
        .editable = true,
        .focused = false,
        .value = provider.text("https://www.youtube.com/watch?v=WrongOff001"),
    };
    var offscreen_bar: Node = .{ .kind = sdk.UIA_PaneControlTypeId, .offscreen = true };
    var toolbar: Node = .{ .kind = sdk.UIA_GroupControlTypeId };
    var doc_node: Node = .{ .kind = sdk.UIA_DocumentControlTypeId };
    var root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };

    addr_bar.parent = &toolbar;
    offscreen_addr.parent = &offscreen_bar;
    offscreen_bar.parent = &root;
    toolbar.parent = &root;
    doc_node.parent = &root;

    const toolbar_children = [_]*Node{&addr_bar};
    const offscreen_children = [_]*Node{&offscreen_addr};
    const root_children = [_]*Node{ &offscreen_bar, &doc_node, &toolbar };
    toolbar.children = &toolbar_children;
    offscreen_bar.children = &offscreen_children;
    root.children = &root_children;

    provider.setCandidates(&root, &.{});
    provider.resetCounts();
    var client = provider.client();
    var window = provider.windowWithDocumentWalker();
    window.test_foreground = true;
    defer window.deinit();

    const ctx = (try uia_chrome.readVideoContext(&client, &window, null, t.allocator)) orelse return error.TestUnexpectedResult;
    try t.expectEqualStrings("ZigTest0001", &ctx.id);
    try t.expect(provider.state.children_find_calls >= 2);
    try t.expectEqual(@as(usize, 0), provider.state.descendants_find_calls);

    // 2. Transient Pane focus during resolveForegroundDocument resets focused_state to .unqueried so
    //    subsequent tryObservedFocusedChat re-probes and discovers the focused chat input.
    var pane: Node = .{ .kind = sdk.UIA_PaneControlTypeId, .parent = &root, .focused = true };
    var chat_box: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &doc_node, .class = provider.text("yt-live-chat-text-input-field-renderer") };
    var chat_input: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &chat_box, .id = provider.text("input"), .editable = true, .focused = true };
    provider.setCandidates(&root, &.{&doc_node});
    provider.setFocusObservations(&pane, &chat_input);
    defer provider.setFocusObservations(null, null);

    var obs: uia_chrome.RequestObservation = .{ .prefer_full_focused = true };
    defer obs.deinit();
    const resolved = try uia_doc.resolveForegroundDocument(&client, &window, &obs, .{});
    switch (resolved) {
        .document => |owned_doc| {
            var doc = owned_doc;
            doc.deinit();
        },
        else => return error.TestUnexpectedResult,
    }
    try t.expect(!obs.isFocusQueried());
    var chat_obs = try uia_input.focusedInputObserved(&client, &window, null, null, &doc_node.element, &obs, .{}, t.allocator, null);
    defer if (chat_obs == .matched) chat_obs.matched.deinit();
    try t.expect(chat_obs == .matched and chat_obs.matched.kind == .chat);

    // 3. reaction_send on an inactive tab fails immediately with `.changed` without running Registry.find DOM scan.
    var doc_other: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var worker: Worker = .{ .client = provider.client() };
    defer worker.deinit();
    const reg_entries = [_]reactions_mod.Registration{.{
        .browser = "brave",
        .tokens = .{
            .{ .name = "Heart", .id = "", .class = "", .type = 50000 },
            .{ .name = "Laugh", .id = "", .class = "", .type = 50000 },
            .{ .name = "Clap", .id = "", .class = "", .type = 50000 },
            .{ .name = "Wow", .id = "", .class = "", .type = 50000 },
            .{ .name = "Fire", .id = "", .class = "", .type = 50000 },
        },
    }};
    try worker.registry.configureDirect(&reg_entries);
    var react_window = provider.windowWithDocumentWalker();
    defer react_window.deinit();
    react_window.test_foreground = true;
    _ = react_window.storeBrowser(1, "brave");
    provider.setCandidates(&root, &.{&doc_other});
    provider.setFocusObservations(&doc_other, &doc_other);
    provider.resetCounts();

    var obs_react: uia_chrome.RequestObservation = .{};
    defer obs_react.deinit();
    var react_reply: Reply = .{};
    const tok: [32]u8 = @splat('b');
    try testReact(&worker, t.allocator, &react_window, "ZigTest0001".*, 1, .{ .document = &doc_node.element, .token = tok }, &obs_react, &react_reply);
    try t.expectEqual(framing.State.changed, react_reply.state);
    try t.expectEqual(@as(usize, 0), provider.state.descendants_find_calls);
}

test "V40 24B regressions: matched_expected host check, switchWalkerOnce, address_gen ABA/RTT, captureWithResources fatal/transient, promoteUnboundInput eviction, focus stale mark" {
    const t = std.testing;
    const sdk = win.sdk;
    const provider = @import("uia_test_provider.zig");
    const Node = provider.Node;

    var root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
    var addr: Node = .{
        .kind = sdk.UIA_EditControlTypeId,
        .parent = &root,
        .name = provider.text("Address and search bar"),
        .value = provider.text("https://www.youtube.com/watch?v=V40Test0001"),
        .editable = true,
        .focused = false,
    };
    var doc: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var chat_box: Node = .{
        .kind = sdk.UIA_GroupControlTypeId,
        .parent = &doc,
        .class = provider.text("yt-live-chat-text-input-field-renderer"),
    };
    var chat_host: Node = .{
        .kind = sdk.UIA_EditControlTypeId,
        .parent = &chat_box,
        .id = provider.text("input"),
        .editable = true,
        .focused = true,
    };
    var mid_span: Node = .{
        .kind = sdk.UIA_TextControlTypeId,
        .parent = &chat_host,
        .editable = false,
        .focused = true,
    };
    var leaf_span: Node = .{
        .kind = sdk.UIA_TextControlTypeId,
        .parent = &mid_span,
        .editable = false,
        .focused = true,
    };
    var other_cached: Node = .{
        .kind = sdk.UIA_EditControlTypeId,
        .parent = &chat_box,
        .id = provider.text("input"),
        .editable = true,
        .focused = false,
    };
    const root_children = [_]*Node{ &addr, &doc };
    root.children = &root_children;

    // 1. `matched_expected_el`: if `mid_span` matched `expected` during ascent (not `cached`),
    //    falling through to `inspectInput` which resolves `host_el = chat_host` MUST NOT falsely accept `mid_span == chat_host`!
    {
        provider.resetCounts();
        defer provider.resetCounts();
        var client = provider.client();
        var window = provider.windowWithDocumentWalker();
        window.test_foreground = true;
        defer window.deinit();
        provider.setFocusObservations(&leaf_span, &leaf_span);
        defer provider.setFocusObservations(null, null);
        var obs: uia_chrome.RequestObservation = .{ .prefer_full_focused = true };
        defer obs.deinit();
        const res = try uia_input.focusedInputObserved(
            &client,
            &window,
            &mid_span.element,
            .{ .element = &other_cached.element, .kind = .chat },
            &doc.element,
            &obs,
            .{},
            t.allocator,
            null,
        );
        try t.expectEqual(uia_input.FocusedInputResult.wrong_input, res);
        // Falling through to DOM inspection also marks cached focus stale for side-effect commit.
        try t.expect(!obs.isFocusFreshForCommit());
    }

    // 2. `AncestorWalker.switchWalkerOnce` switches at most once so pathological trees cannot infinitely reset depth.
    {
        var client = provider.client();
        var window = provider.windowWithDocumentWalker();
        defer window.deinit();
        var walk = uia_core.AncestorWalker.init(client.raw.get().?, try client.cacheFor(.ancestor), &leaf_span.element, 4, .{});
        defer walk.deinit();
        try walk.advance();
        try t.expectEqual(@as(usize, 1), walk.depth);
        try t.expect(walk.switchWalkerOnce(window.document_walker.get().?, try client.cacheFor(.nav)));
        try t.expectEqual(@as(usize, 0), walk.depth);
        try walk.advance();
        try t.expectEqual(@as(usize, 1), walk.depth);
        try t.expect(!walk.switchWalkerOnce(window.document_walker.get().?, try client.cacheFor(.nav)));
        try t.expectEqual(@as(usize, 1), walk.depth);
    }

    // 3. `Window.address_gen` prevents ABA on address replacement and `recheck(.fresh = true)` skips `NormalizeElement` RTT.
    {
        provider.resetCounts();
        defer provider.resetCounts();
        provider.setCandidates(&root, &.{&addr});
        var client = provider.client();
        var window = provider.windowWithDocumentWalker();
        window.test_foreground = true;
        defer window.deinit();
        var obs: uia_chrome.RequestObservation = .{};
        defer obs.deinit();

        const first_vid = (try uia_chrome.readVideoObserved(&client, &window, &obs, t.allocator)) orelse return error.MissingVideo;
        try t.expectEqualStrings("V40Test0001", &first_vid);
        obs.recordVideo(first_vid);
        const gen1 = window.address_gen;
        try t.expect(gen1 != 0);
        try t.expect(obs.isAddressVerified(gen1));

        // Fresh recheck re-reads live URL WITHOUT calling `NormalizeElement` (`window.belongs`) again!
        const norm_before = provider.state.normalize_calls;
        var reply: session.Reply = .{};
        const ctx: session.RequestContext = .{
            .window = &window,
            .video = first_vid,
            .obs = &obs,
        };
        try t.expect(try ctx.recheck(&client, .{ .video = true, .fresh = true }, &reply));
        try t.expectEqual(norm_before, provider.state.normalize_calls);

        // Re-setting the exact same COM pointer still advances `address_gen`, preventing ABA false hit.
        const gen2 = window.setAddress(&addr.element, false);
        try t.expect(gen2 != gen1);
        try t.expect(!obs.isAddressVerified(gen2));
    }

    // 4. `reactions.captureWithResources`: fatal `get_CachedControlType` error propagates fail-closed;
    //    transient `ElementNotAvailable` stops ascent cleanly at the boundary.
    {
        provider.resetCounts();
        defer provider.resetCounts();
        var client = provider.client();
        var window = provider.windowWithDocumentWalker();
        window.test_foreground = true;
        defer window.deinit();
        var point_node: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &doc };
        provider.setCandidates(&root, &.{});
        provider.state.element_from_point_node = &point_node;
        defer provider.state.element_from_point_node = null;
        const cond = try client.conditionFor(.control_view);
        const cache = try client.cacheFor(.reaction);

        // Fatal RPC_E_DISCONNECTED propagates instead of being swallowed by `catch 0`.
        point_node.control_type_hr = sdk.RPC_E_DISCONNECTED;
        point_node.control_type_skip = 1; // skip `inDocumentCached` initial check
        try t.expectError(
            error.AutomationDisconnected,
            reactions_mod.captureWithResources(t.allocator, &client, cond, cache, &window, .{ .x = 1, .y = 1 }, &doc.element, .{}),
        );

        // Transient UIA_E_ELEMENTNOTAVAILABLE stops ascent cleanly without failing the capture call.
        point_node.control_type_hr = sdk.UIA_E_ELEMENTNOTAVAILABLE;
        point_node.control_type_skip = 1;
        const transient_cap = try reactions_mod.captureWithResources(t.allocator, &client, cond, cache, &window, .{ .x = 1, .y = 1 }, &doc.element, .{});
        try t.expect(transient_cap == null);
        try point_node.expectReleased();
    }

    // 5. V41 25B regressions: unified 8-slot PageSession atomic eviction (doc + inputs + reactions + focus),
    //    StableLru Window address stability, SessionSharedPage cancel_epoch cooperative cancellation,
    //    and 1-RTT cold `reaction_send(bind)`.
    {
        provider.resetCounts();
        defer provider.resetCounts();
        var shared: framing.SharedState = .{};
        const epoch0 = shared.cancelEpoch();

        // WaitBudget aborts immediately via atomic cancel_epoch bump.
        var budget = framing.WaitBudget.fromToken(.{
            .shared = &shared,
            .cancel_epoch = epoch0,
        }, 5000, 500);
        try t.expectEqual(framing.WaitBudget.SleepStatus.continued, budget.checkBeforeStep());
        _ = shared.bumpCancelEpoch();
        try t.expectEqual(framing.WaitBudget.SleepStatus.cancelled, budget.checkBeforeStep());
        try t.expectEqual(framing.WaitBudget.SleepStatus.cancelled, budget.sleepNext());

        // StableLru keeps existing Window pointer stable across MRU promotions & sibling insertions.
        var worker: Worker = .{ .client = provider.client(), .registry = .{ .allocator = t.allocator } };
        defer {
            worker.sessions.deinit();
            worker.registry.deinit();
            worker.client.windows.clear();
        }
        const w1_ptr = putTestWindow(&worker.client, provider.windowWithDocumentWalker());
        w1_ptr.test_foreground = true;
        _ = w1_ptr.storeBrowser(1, "brave");
        var w2 = provider.windowWithDocumentWalker();
        w2.hwnd = provider.hwnd + 1;
        const w2_ptr = putTestWindow(&worker.client, w2);
        try t.expect(w1_ptr != w2_ptr);
        const looked_up_w1 = try uia_chrome.windowForTracked(&worker.client, provider.hwnd, null);
        try t.expectEqual(w1_ptr, looked_up_w1);

        // Prime cached address bar element before setting reaction button candidates on `doc`.
        provider.setCandidates(&root, &.{&addr});
        _ = try uia_chrome.readVideoObserved(&worker.client, w1_ptr, null, std.heap.c_allocator);

        // 1-RTT cold `reaction_send(bind)` finds document, invokes button, and binds PageSession + reaction group in 1 request.
        const reg_entries = [_]reactions_mod.Registration{.{
            .browser = "brave",
            .tokens = .{
                .{ .name = "Heart", .id = "", .class = "", .type = 50000 },
                .{ .name = "Smile", .id = "", .class = "", .type = 50000 },
                .{ .name = "Party", .id = "", .class = "", .type = 50000 },
                .{ .name = "Surprise", .id = "", .class = "", .type = 50000 },
                .{ .name = "100 points", .id = "", .class = "", .type = 50000 },
            },
        }};
        try worker.registry.configureDirect(&reg_entries);
        const names = [_][]const u16{
            provider.text("Heart"),
            provider.text("Smile"),
            provider.text("Party"),
            provider.text("Surprise"),
            provider.text("100 points"),
        };
        var btns: [5]Node = undefined;
        var btn_ptrs: [5]*Node = undefined;
        for (0..5) |idx| {
            btns[idx] = .{ .kind = sdk.UIA_ButtonControlTypeId, .parent = &doc, .name = names[idx], .invokable = true };
            btn_ptrs[idx] = &btns[idx];
        }
        provider.setCandidates(&doc, &btn_ptrs);
        provider.setFocusObservations(&doc, &doc);
        defer provider.setFocusObservations(null, null);

        // Bind PageSession first, then cold `reaction_send(.token)` invokes button and populates reaction cache.
        const vid: uia_core.Video = "V40Test0001".*;
        const page_tok = worker.sessions.insertPageSession(provider.hwnd, &doc.element, vid);
        var send_reply: Reply = .{};
        try worker.execute(t.allocator, .{
            .hwnd = provider.hwnd,
            .video = vid,
            .page = .{ .token = page_tok },
            .op = .{ .reaction_send = .{ .reaction = 1 } },
        }, &send_reply);
        try t.expectEqual(framing.State.operated, send_reply.state);
        try t.expect(send_reply.page != null);
        try t.expectEqual(@as(usize, 1), btns[0].invoke_calls);
        try t.expect(worker.sessions.findReactions(provider.hwnd, send_reply.page.?, vid, "brave") != null);

        // Atomic eviction of PageSession releases document, reaction group, and matching FocusProof cleanly.
        worker.sessions.evictPage(provider.hwnd, send_reply.page.?);
        try t.expectEqual(@as(usize, 0), worker.sessions.len());
        if (w1_ptr.address) |*cached| {
            cached.deinit();
            w1_ptr.address = null;
        }
        for (0..5) |idx| try btns[idx].expectReleased();
        _ = reactions_mod;
    }

    for ([_]*Node{ &root, &addr, &doc, &chat_box, &chat_host, &mid_span, &leaf_span, &other_cached }) |node|
        try node.expectReleased();
}
