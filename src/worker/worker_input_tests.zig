//! Worker chat focus, input discovery, and verify_and_insert tests.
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

test "chat discovery skips invalid UIA candidates and stops after two valid targets" {
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;
    const Node = provider.Node;
    var root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
    var document: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var chat: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &document, .class = provider.text("yt-live-chat-text-input-field-renderer") };
    var comment: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &document, .class = provider.text("ytd-comment-simplebox-renderer") };
    var valid: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &chat, .editable = true, .id = provider.text("input") };
    var duplicate = valid;
    var broken = valid;
    broken.parent_fails = true;
    var hidden = valid;
    hidden.offscreen = true;
    var disabled = valid;
    disabled.enabled = false;
    var read_only = valid;
    read_only.read_only = true;
    var foreign = valid;
    foreign.foreign = true;
    var outside_document = valid;
    outside_document.parent = &root;
    var comment_field = valid;
    comment_field.parent = &comment;
    comment_field.id = provider.text("contenteditable-root");

    var worker: Worker = .{ .client = provider.client() };
    var window = provider.window();
    window.test_foreground = true;
    const rejected = [_]*Node{ &broken, &hidden, &disabled, &read_only, &foreign, &outside_document, &comment_field };
    provider.setCandidates(&root, &rejected);
    var reply: Reply = .{};
    var obs: uia_chrome.RequestObservation = .{};
    defer obs.deinit();
    try testMoveFocus(&worker, std.testing.allocator, &window, "ZigTest0001".*, null, null, &obs, &reply);
    try std.testing.expectEqual(framing.State.chat_missing, reply.state);
    for (rejected) |invalid| {
        for ([_][2]*Node{ .{ invalid, &valid }, .{ &valid, invalid } }) |order| {
            provider.setCandidates(&root, &order);
            var found = try input_ops.findChatInCachedWithToken(&worker.client, &window, null, null, .{}, std.testing.allocator);
            try std.testing.expect(found == .target);
            defer found.target.deinit();
            try std.testing.expectEqual(&valid.element, found.target.get().?);
            try std.testing.expectEqual(@as(usize, 2), provider.state.candidate_reads);
        }
        try std.testing.expectEqual(@as(usize, 0), invalid.focus_calls);
        try invalid.expectReleased();
    }
    const ambiguous = [_]*Node{ &valid, &broken, &duplicate, &comment_field };
    provider.setCandidates(&root, &ambiguous);
    var obs2: uia_chrome.RequestObservation = .{};
    defer obs2.deinit();
    try testMoveFocus(&worker, std.testing.allocator, &window, "ZigTest0001".*, null, null, &obs2, &reply);
    try std.testing.expectEqual(framing.State.chat_ambiguous, reply.state);
    try std.testing.expectEqual(@as(usize, 3), provider.state.candidate_reads);
    try std.testing.expect(worker.sessions.focus == null);
    for ([_]*Node{ &valid, &duplicate, &broken, &chat, &comment, &document, &root }) |node| {
        try std.testing.expectEqual(@as(usize, 0), node.focus_calls);
        try node.expectReleased();
    }
}

test "focused input publishes only the verified element and rejects failed ancestry" {
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;
    const Node = provider.Node;
    var root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
    var document: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var chat: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &document, .class = provider.text("yt-live-chat-text-input-field-renderer") };
    var field: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &chat, .editable = true, .id = provider.text("input") };
    var comment: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &document, .editable = true, .name = provider.text("Add a reply…") };
    var outside = field;
    outside.foreign = true;
    var unfocused = field;
    unfocused.focused = false;
    var search = field;
    search.id = provider.text("search");
    var detached = field;
    detached.parent_fails = true;

    var client = provider.client();
    var window = provider.window();
    const verifyFocused = struct {
        fn run(c: *uia_core.UiaCore, w: *uia_core.Window) !?uia_input.FocusedInput {
            return switch (try uia_input.focusedInputObserved(c, w, null, null, null, null, .{}, std.heap.c_allocator, null)) {
                .matched => |found| blk: {
                    var owned = found;
                    if (try uia_input.stillFocused(c, w, owned.element.get().?, .{})) break :blk owned;
                    owned.deinit();
                    break :blk null;
                },
                else => null,
            };
        }
    }.run;
    for ([_]struct { target: *Node, kind: domain.youtube.InputKind }{ .{ .target = &field, .kind = .chat }, .{ .target = &comment, .kind = .comment } }) |example| {
        provider.setFocusObservations(example.target, example.target);
        var observed = (try verifyFocused(&client, &window)) orelse return error.ExpectedInput;
        defer observed.deinit();
        try std.testing.expectEqual(&example.target.element, observed.element.get().?);
        try std.testing.expectEqual(example.kind, observed.kind);
    }
    for ([_][2]?*Node{ .{ null, null }, .{ &field, &comment }, .{ &field, null }, .{ &outside, &outside }, .{ &search, &search }, .{ &unfocused, &unfocused } }) |example| {
        provider.setFocusObservations(example[0], example[1]);
        try std.testing.expect(try verifyFocused(&client, &window) == null);
    }
    provider.setFocusObservations(&detached, &detached);
    try std.testing.expectError(error.ElementNotAvailable, verifyFocused(&client, &window));
    for ([_]*Node{ &field, &comment, &chat, &document, &outside, &search, &unfocused, &detached }) |node|
        try node.expectReleased();
}

test "scoped chat_focus validation stays within single cached focus COM round-trip and supports transient null fallback" {
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;
    const Node = provider.Node;
    var root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
    var outer_doc: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var chat_input: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &outer_doc, .editable = true };

    var worker: Worker = .{ .client = provider.client() };
    var window = provider.windowWithDocumentWalker();
    window.test_foreground = true;
    const video: uia_core.Video = "ZigTest0001".*;
    const token: [32]u8 = @splat('a');
    var saved: PageSession = .{ .hwnd = provider.hwnd, .video = video, .token = token, .element = win.ComPtr(win.Element).initRetained(&outer_doc.element) };
    defer saved.deinit();

    provider.resetCounts();
    provider.setCandidates(&root, &.{&outer_doc});
    provider.setFocusObservations(&chat_input, &chat_input);
    var reply: Reply = .{};
    var obs1: uia_chrome.RequestObservation = .{};
    defer obs1.deinit();
    const ctx: Worker.RequestContext = .{
        .window = &window,
        .video = video,
        .page = .{ .document = &outer_doc.element, .token = saved.token, .token_resolved = true, .saved_video = saved.video },
        .fg_loss_state = .wrong_window,
        .obs = &obs1,
        .scratch = std.testing.allocator,
    };
    const chat_opts: main.OpSpec = .{
        .fg_loss_state = .wrong_window,
        .reconfirm_new_video = false,
    };
    try std.testing.expect(try worker.validateResolvedPage(ctx, video, chat_opts, &reply));
    try std.testing.expectEqual(@as(usize, 0), provider.state.get_focused_calls);
    try std.testing.expectEqual(@as(usize, 1), provider.state.get_focused_cached_calls);
    try std.testing.expectEqual(@as(usize, 0), provider.state.compare_calls);

    // Transient null focus falls back to uniqueVisibleDocument without extra uncached GetFocusedElement calls.
    provider.resetCounts();
    provider.setCandidates(&root, &.{&outer_doc});
    provider.setFocusObservations(null, null);
    var fallback_reply: Reply = .{};
    var obs2: uia_chrome.RequestObservation = .{};
    defer obs2.deinit();
    var fallback_ctx = ctx;
    fallback_ctx.obs = &obs2;
    try std.testing.expect(try worker.validateResolvedPage(fallback_ctx, video, chat_opts, &fallback_reply));
    try std.testing.expectEqual(@as(usize, 0), provider.state.get_focused_calls);
    try std.testing.expectEqual(@as(usize, 1), provider.state.get_focused_cached_calls);
    try std.testing.expectEqual(@as(usize, 0), provider.state.compare_calls);
    try std.testing.expect(obs2.hasActiveDocument());
    try std.testing.expectEqual(&outer_doc.element, obs2.active_document.get().?);
    // Transient null focus with visible fallback keeps `focusedDocState` `.unknown` (not poisoned to `.no_document`)
    // so subsequent focus probes can observe settled focus, while keeping `focusedDocument` strictly null.
    try std.testing.expectEqual(@as(uia_chrome.RequestObservation.FocusedDocState, .unknown), obs2.focusedDocState());
    try std.testing.expect(obs2.focusedDocument() == null);

    obs1.deinit();
    obs2.deinit();
    saved.deinit();
    for ([_]*Node{ &root, &outer_doc, &chat_input }) |node| try node.expectReleased();
}

test "composite verify_and_insert and verify_and_enter fail closed on search box, tab change, cancel, and stay within COM bounds" {
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;
    const t = std.testing;
    const Node = provider.Node;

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
    var search: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &page_a, .editable = true, .id = provider.text("search") };
    var comment: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &page_a, .editable = true, .name = provider.text("Add a comment…") };
    var chat_group: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &page_b, .class = provider.text("yt-live-chat-text-input-field-renderer") };
    var other_tab_chat: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &chat_group, .editable = true, .id = provider.text("input") };

    var shared: framing.SharedState = .{};
    var worker: Worker = .{ .client = provider.client() };
    const win_ref = putTestWindow(&worker.client, provider.windowWithDocumentWalker());
    win_ref.test_foreground = true;
    const video: uia_core.Video = "ZigTest0001".*;
    const token: [32]u8 = @splat('b');
    seedTestSession(&worker.sessions, provider.hwnd, &page_a.element, token, video);
    defer {
        worker.sessions.deinit();
        if (win_ref.address) |*cached| cached.deinit();
    }

    // 1. Missing/stale page proof is rejected with .changed before any UIA call.
    provider.resetCounts();
    var stale_reply: Reply = .{};
    try worker.executeWithContext(t.allocator, .{
        .hwnd = provider.hwnd,
        .video = video,
        .page = .{ .token = "cccccccccccccccccccccccccccccccc".* },
        .op = .{ .verify_and_enter = .{} },
    }, .{ .shared = &shared, .cancel_epoch = shared.cancelEpoch() }, &stale_reply);
    try t.expectEqual(framing.State.changed, stale_reply.state);
    try t.expectEqual(@as(usize, 0), provider.state.get_focused_cached_calls);

    // 2. Bumped cancel_epoch aborts immediately with .cancelled before UIA verify.
    const stale_epoch = shared.cancelEpoch();
    _ = shared.bumpCancelEpoch();
    provider.resetCounts();
    provider.setCandidates(&root, &.{&address});
    var cancel_reply: Reply = .{};
    try worker.executeWithContext(t.allocator, .{
        .hwnd = provider.hwnd,
        .video = video,
        .page = .{ .token = token },
        .op = .{ .verify_and_enter = .{} },
    }, .{ .shared = &shared, .cancel_epoch = stale_epoch }, &cancel_reply);
    try t.expectEqual(framing.State.cancelled, cancel_reply.state);
    try t.expectEqual(@as(usize, 0), provider.state.get_focused_cached_calls);

    // 3. Search box is rejected on verify_and_insert with .wrong_input and bounded COM calls.
    const live_epoch = shared.cancelEpoch();
    provider.resetCounts();
    provider.setCandidates(&root, &.{&address});
    provider.setFocusObservations(&search, &search);
    var search_reply: Reply = .{};
    try worker.executeWithContext(t.allocator, .{
        .hwnd = provider.hwnd,
        .video = video,
        .page = .{ .token = token },
        .op = .{ .verify_and_insert = .{ .text = "hello" } },
    }, .{ .shared = &shared, .cancel_epoch = live_epoch }, &search_reply);
    try t.expectEqual(framing.State.wrong_input, search_reply.state);
    try t.expectEqual(@as(usize, 0), provider.state.get_focused_calls);
    try t.expect(provider.state.get_focused_cached_calls <= 2);

    // 4. Comment box is rejected on verify_and_enter (chat-only).
    provider.resetCounts();
    provider.setCandidates(&root, &.{&address});
    provider.setFocusObservations(&comment, &comment);
    var comment_reply: Reply = .{};
    try worker.executeWithContext(t.allocator, .{
        .hwnd = provider.hwnd,
        .video = video,
        .page = .{ .token = token },
        .op = .{ .verify_and_enter = .{} },
    }, .{ .shared = &shared, .cancel_epoch = live_epoch }, &comment_reply);
    try t.expectEqual(framing.State.wrong_input, comment_reply.state);
    try t.expectEqual(@as(usize, 0), provider.state.get_focused_calls);
    try t.expect(provider.state.get_focused_cached_calls <= 2);

    // 5. Same-video replacement tab (page_b != page_a) is rejected with .changed.
    provider.resetCounts();
    provider.setCandidates(&root, &.{&address});
    provider.setFocusObservations(&other_tab_chat, &other_tab_chat);
    var tab_reply: Reply = .{};
    try worker.executeWithContext(t.allocator, .{
        .hwnd = provider.hwnd,
        .video = video,
        .page = .{ .token = token },
        .op = .{ .verify_and_enter = .{} },
    }, .{ .shared = &shared, .cancel_epoch = live_epoch }, &tab_reply);
    try t.expectEqual(framing.State.changed, tab_reply.state);
    try t.expectEqual(@as(usize, 0), provider.state.get_focused_calls);
    try t.expect(provider.state.get_focused_cached_calls <= 2);
}

test "already-focused chat skips DOM scan and SetFocus, and chat_focus_and_clear stays within COM bounds" {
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
    var chat_group: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &document, .class = provider.text("yt-live-chat-text-input-field-renderer") };
    var chat_input: Node = .{
        .kind = sdk.UIA_EditControlTypeId,
        .parent = &chat_group,
        .id = provider.text("input"),
        .editable = true,
        .focused = true,
    };
    var comment_input: Node = .{
        .kind = sdk.UIA_EditControlTypeId,
        .parent = &document,
        .name = provider.text("Add a comment…"),
        .editable = true,
        .focused = true,
    };

    var worker: Worker = .{ .client = provider.client() };
    const win_ref = putTestWindow(&worker.client, provider.windowWithDocumentWalker());
    win_ref.test_foreground = true;
    const video: uia_core.Video = "ZigTest0001".*;
    const token: [32]u8 = @splat('d');
    seedTestSession(&worker.sessions, provider.hwnd, &document.element, token, video);
    // Prime address bar once so readVideo uses cached address element.
    provider.setCandidates(&root, &.{&address});
    _ = try uia_chrome.readVideoObserved(&worker.client, win_ref, null, std.heap.c_allocator);
    defer {
        worker.sessions.deinit();
        if (win_ref.address) |*cached| cached.deinit();
    }

    var req_arena = std.heap.ArenaAllocator.init(t.allocator);
    defer req_arena.deinit();
    const req_alloc = req_arena.allocator();

    // 1. Already-focused chat_focus skips DOM FindAllBuildCache and SetFocus entirely.
    provider.resetCounts();
    provider.setCandidates(&root, &.{});
    provider.setFocusObservations(&chat_input, &chat_input);
    var focus_reply: Reply = .{};
    var obs_a: uia_chrome.RequestObservation = .{};
    defer obs_a.deinit();
    try testMoveFocus(&worker, req_alloc, win_ref, video, &document.element, token, &obs_a, &focus_reply);
    try t.expectEqual(framing.State.focused, focus_reply.state);
    try t.expectEqual(@as(usize, 0), chat_input.focus_calls);
    try t.expectEqual(@as(usize, 0), provider.state.candidate_reads);
    try t.expectEqual(@as(usize, 0), provider.state.get_focused_calls);
    try t.expect(provider.state.get_focused_cached_calls <= 2);

    // 2. Second already-focused chat_focus hits chat_cache with zero ancestor walk.
    worker.sessions.clearFocus();
    provider.resetCounts();
    provider.setFocusObservations(&chat_input, &chat_input);
    var cached_focus_reply: Reply = .{};
    var obs_b: uia_chrome.RequestObservation = .{};
    defer obs_b.deinit();
    try testMoveFocus(&worker, req_alloc, win_ref, video, &document.element, token, &obs_b, &cached_focus_reply);
    try t.expectEqual(framing.State.focused, cached_focus_reply.state);
    try t.expectEqual(@as(usize, 0), chat_input.focus_calls);
    try t.expectEqual(@as(usize, 0), provider.state.candidate_reads);
    try t.expect(provider.state.get_focused_cached_calls <= 2);

    // 2b. PageToken=bind chat_focus shares RequestObservation (0 uncached focus, <=2 cached focus) and binds chat_cache to the returned page token.
    worker.sessions.deinit();
    worker.sessions = .{};
    provider.resetCounts();
    provider.setFocusObservations(&chat_input, &chat_input);
    var bind_focus_reply: Reply = .{};
    try worker.execute(req_alloc, .{
        .hwnd = provider.hwnd,
        .page = .bind,
        .op = .chat_focus,
    }, &bind_focus_reply);
    try t.expectEqual(framing.State.focused, bind_focus_reply.state);
    try t.expect(bind_focus_reply.page != null);
    try t.expectEqual(@as(usize, 0), provider.state.get_focused_calls);
    try t.expect(provider.state.get_focused_cached_calls <= 2);
    // The chat element cached during PageToken=bind must now be discoverable under the returned page token.
    try t.expectEqual(&chat_input.element, worker.sessions.cachedChat(provider.hwnd, bind_focus_reply.page, video).?);

    // Restore fixture token for cases 3 & 4.
    worker.sessions.deinit();
    worker.sessions = .{};
    seedTestSession(&worker.sessions, provider.hwnd, &document.element, token, video);

    // 3. chat_focus_and_clear with missing chat fails closed as .chat_missing without touching focus or sending keys.
    var shared: framing.SharedState = .{};
    const live_epoch = shared.cancelEpoch();
    provider.resetCounts();
    provider.setCandidates(&root, &.{&comment_input});
    provider.setFocusObservations(&comment_input, &comment_input);
    var missing_reply: Reply = .{};
    try worker.executeWithContext(t.allocator, .{
        .hwnd = provider.hwnd,
        .video = video,
        .page = .{ .token = token },
        .op = .chat_focus_and_clear,
    }, .{ .shared = &shared, .cancel_epoch = live_epoch }, &missing_reply);
    try t.expectEqual(framing.State.chat_missing, missing_reply.state);
    try t.expectEqual(@as(usize, 0), comment_input.focus_calls);
    try t.expectEqual(@as(usize, 0), provider.state.get_focused_calls);
    try t.expect(provider.state.get_focused_cached_calls <= 3);

    // 4. chat_focus_and_clear with bumped cancel_epoch aborts immediately before any UIA focus/scan calls.
    _ = shared.bumpCancelEpoch();
    provider.resetCounts();
    var cancel_reply: Reply = .{};
    try worker.executeWithContext(t.allocator, .{
        .hwnd = provider.hwnd,
        .video = video,
        .page = .{ .token = token },
        .op = .chat_focus_and_clear,
    }, .{ .shared = &shared, .cancel_epoch = live_epoch }, &cancel_reply);
    try t.expectEqual(framing.State.cancelled, cancel_reply.state);
    try t.expectEqual(@as(usize, 0), provider.state.candidate_reads);
    try t.expectEqual(@as(usize, 0), provider.state.get_focused_cached_calls);
}

test "V30-14B regressions: focusedInputObserved expected_document enforcement, focused_only chrome short-circuit, and PageProof-evict registry sync" {
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;
    const t = std.testing;
    const Node = provider.Node;

    var root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
    var doc_a: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var doc_b: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var chat_box_a: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &doc_a, .class = provider.text("yt-live-chat-text-input-field-renderer") };
    var chat_a: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &chat_box_a, .id = provider.text("input"), .editable = true, .focused = true };
    var chrome_edit: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &root, .editable = true, .focused = true };

    var client = provider.client();
    var window = provider.windowWithDocumentWalker();
    window.test_foreground = true;

    // 1. focusedInputObserved enforces expected_document even on the inspectInput path (cached_chat == null).
    provider.resetCounts();
    provider.setFocusObservations(&chat_a, &chat_a);
    var obs_mismatch: uia_chrome.RequestObservation = .{};
    defer obs_mismatch.deinit();
    try t.expectEqual(
        uia_input.FocusedInputResult.document_changed,
        try uia_input.focusedInputObserved(&client, &window, null, null, &doc_b.element, &obs_mismatch, .{}, t.allocator, null),
    );
    obs_mismatch.deinit();

    // 2. DocumentLookup.focused_only returns .no_focused_document immediately when focus is on browser chrome
    //    without triggering uniqueVisibleDocumentDetailed DOM scan.
    provider.resetCounts();
    provider.setCandidates(&root, &.{&doc_a});
    provider.setFocusObservations(&chrome_edit, &chrome_edit);
    var obs_chrome: uia_chrome.RequestObservation = .{};
    defer obs_chrome.deinit();
    const doc_result = try uia_chrome.findDocumentObservedBudgeted(&client, &window, .focused_only, &obs_chrome, .{
        .max_wait_ms = 500,
        .poll_ms = 25,
    });
    try t.expectEqual(std.meta.Tag(@TypeOf(doc_result.result)).no_focused_document, std.meta.activeTag(doc_result.result));
    try t.expect(!doc_result.polled);
    try t.expectEqual(@as(usize, 0), provider.state.candidate_reads);
    obs_chrome.deinit();

    // 3. Unified PageSession atomically evicts document, chat input, reactions, and matching FocusProof on SPA navigation.
    var sessions: session.PageSessionCache = .{};
    defer sessions.deinit();
    const vid_a: uia_core.Video = "ZigTest0001".*;
    const vid_b: uia_core.Video = "ZigTest0002".*;
    const tok_a = sessions.insertPageSession(window.hwnd, &doc_a.element, vid_a);
    sessions.storeInput(provider.hwnd, tok_a, vid_a, &chat_a.element, .chat);
    sessions.setFocus(.{
        .hwnd = provider.hwnd,
        .element = win.ComPtr(win.Element).initRetained(&chat_a.element),
        .token = @splat('f'),
        .video = vid_a,
        .page_token = tok_a,
    });
    // SPA navigation to vid_b on the same doc_a atomically evicts tok_a, its cached chat input, and matching focus proof.
    try t.expect((try sessions.resolveDocToken(&client, provider.hwnd, &doc_a.element, vid_b)) == null);
    try t.expectEqual(@as(usize, 0), sessions.len());
    try t.expect(sessions.cachedChat(provider.hwnd, tok_a, vid_a) == null);
    try t.expect(sessions.focus == null);
    sessions.deinit();

    for ([_]*Node{ &root, &doc_a, &doc_b, &chat_box_a, &chat_a, &chrome_edit }) |node| {
        try node.expectReleased();
    }
}

test "V34 18B: comment input_cache O(1) hit, reaction_send_cached LegacyIAccessible cache, and chrome leaf pruning" {
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;
    const t = std.testing;
    const Node = provider.Node;

    var root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
    var addr: Node = .{
        .kind = sdk.UIA_EditControlTypeId,
        .parent = &root,
        .id = provider.text("addressEditBox"),
        .value = provider.text("https://www.youtube.com/watch?v=ZigTest0001"),
        .editable = true,
        .focused = false,
    };
    var doc: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var comment_box: Node = .{
        .kind = sdk.UIA_GroupControlTypeId,
        .parent = &doc,
        .class = provider.text("ytd-comment-simplebox-renderer"),
    };
    var comment_input: Node = .{
        .kind = sdk.UIA_EditControlTypeId,
        .parent = &comment_box,
        .id = provider.text("contenteditable-root"),
        .editable = true,
        .focused = true,
    };

    var worker: Worker = .{ .client = provider.client() };
    const win_ref = putTestWindow(&worker.client, provider.windowWithDocumentWalker());
    win_ref.test_foreground = true;
    const vid: uia_core.Video = "ZigTest0001".*;
    provider.setCandidates(&root, &.{&addr});
    _ = try uia_chrome.readVideoObserved(&worker.client, win_ref, null, std.heap.c_allocator);
    defer {
        provider.setFocusObservations(null, null);
        worker.sessions.deinit();
        if (win_ref.address) |*cached| cached.deinit();
    }

    // 1. First verifyContext on a YouTube comment box populates unified PageSession `.comment`,
    //    and `cachedChat` returns null so chat operations never confuse comment for chat.
    const tok = worker.sessions.insertPageSession(win_ref.hwnd, &doc.element, vid);
    provider.setFocusObservations(&comment_input, &comment_input);
    var first_obs: uia_chrome.RequestObservation = .{ .prefer_full_focused = true };
    defer first_obs.deinit();
    var first_reply: Reply = .{};
    const first_ctx: Worker.RequestContext = .{
        .window = win_ref,
        .video = vid,
        .page = .{ .document = &doc.element, .token = tok, .token_resolved = true, .saved_video = vid },
        .fg_loss_state = .wrong_input,
        .obs = &first_obs,
        .scratch = t.allocator,
    };
    const first_kind = try input_ops.verifyContext(.{
        .client = &worker.client,
        .sessions = &worker.sessions,
    }, first_ctx, null, false, null, &first_reply);
    try t.expectEqual(framing.State.ok, first_reply.state);
    try t.expectEqual(@as(?domain.youtube.InputKind, .comment), first_kind);
    const cached = worker.sessions.cachedInput(provider.hwnd, tok, vid, null) orelse return error.ExpectedCachedComment;
    try t.expectEqual(domain.youtube.InputKind.comment, cached.kind);
    try t.expectEqual(&comment_input.element, cached.element);
    try t.expect(worker.sessions.cachedChat(provider.hwnd, tok, vid) == null);

    // 2. Second verifyContext hits `input_cache` directly: even if the parent chain were broken,
    //    `focusedInputObserved` returns `.comment` without walking ancestors.
    comment_input.parent = &doc; // Bypass comment_box ancestor; cache hit still resolves `.comment` via cached.kind.
    var second_obs: uia_chrome.RequestObservation = .{ .prefer_full_focused = true };
    defer second_obs.deinit();
    var second_reply: Reply = .{};
    const second_ctx: Worker.RequestContext = .{
        .window = win_ref,
        .video = vid,
        .page = .{ .document = &doc.element, .token = tok, .token_resolved = true, .saved_video = vid },
        .fg_loss_state = .wrong_input,
        .obs = &second_obs,
        .scratch = t.allocator,
    };
    const second_kind = try input_ops.verifyContext(.{
        .client = &worker.client,
        .sessions = &worker.sessions,
    }, second_ctx, null, false, null, &second_reply);
    try t.expectEqual(framing.State.ok, second_reply.state);
    try t.expectEqual(@as(?domain.youtube.InputKind, .comment), second_kind);

    // 3. `isChromeBaseLeafRole` prunes all expanded non-container leaf roles while keeping generic containers.
    for ([_]i32{
        sdk.UIA_MenuItemControlTypeId,
        sdk.UIA_ScrollBarControlTypeId,
        sdk.UIA_SeparatorControlTypeId,
        sdk.UIA_HyperlinkControlTypeId,
        sdk.UIA_ListItemControlTypeId,
        sdk.UIA_CheckBoxControlTypeId,
        sdk.UIA_RadioButtonControlTypeId,
        sdk.UIA_ToolTipControlTypeId,
        sdk.UIA_StatusBarControlTypeId,
        sdk.UIA_TitleBarControlTypeId,
        sdk.UIA_ThumbControlTypeId,
    }) |leaf_role| {
        try t.expect(uia_core.isChromeBaseLeafRole(leaf_role));
    }
    try t.expect(!uia_core.isChromeBaseLeafRole(sdk.UIA_GroupControlTypeId));
    try t.expect(!uia_core.isChromeBaseLeafRole(sdk.UIA_EditControlTypeId));
}

test "V35 19C: focused_only waits on transient top-level focus and inspectInput ascends contenteditable children safely" {
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;
    const t = std.testing;
    const Node = provider.Node;

    var root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
    var doc: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var chrome_edit: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &root, .id = provider.text("addressEditBox"), .editable = true, .focused = true };
    var chat_box: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &doc, .class = provider.text("yt-live-chat-text-input-field-renderer") };
    var chat_input: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &chat_box, .id = provider.text("input"), .editable = true, .focused = true };
    var span_child: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &chat_input, .editable = false, .focused = true };
    var search_input: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &doc, .id = provider.text("search"), .editable = true, .focused = true };
    var search_child: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &search_input, .editable = false, .focused = true };
    var d1: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &chat_input, .editable = false, .focused = false };
    var d2: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &d1, .editable = false, .focused = false };
    var d3: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &d2, .editable = false, .focused = false };
    var d4: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &d3, .editable = false, .focused = false };
    var d5_too_deep: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &d4, .editable = false, .focused = true };

    var client = provider.client();
    var window = provider.windowWithDocumentWalker();
    window.test_foreground = true;
    defer provider.setFocusObservations(null, null);

    // 1. Transient top-level Window focus on `.focused_only` retries without DOM scan and resolves once document focus arrives.
    provider.resetCounts();
    provider.setCandidates(&root, &.{&doc});
    provider.setFocusObservations(&root, &chat_input);
    var obs_transient: uia_chrome.RequestObservation = .{};
    defer obs_transient.deinit();
    var res_transient = try uia_chrome.findDocumentObservedBudgeted(&client, &window, .focused_only, &obs_transient, .{
        .max_wait_ms = 200,
        .poll_ms = 5,
    });
    defer if (res_transient.result == .document) res_transient.result.document.deinit();
    try t.expect(res_transient.result == .document);
    try t.expect(res_transient.polled);
    try t.expectEqual(&doc.element, res_transient.result.document.get().?);
    try t.expectEqual(@as(usize, 0), provider.state.candidate_reads);

    // 2. Real browser chrome control (`Edit`) still fails fast with `.no_focused_document` and 0 DOM scans.
    provider.resetCounts();
    provider.setFocusObservations(&chrome_edit, &chat_input);
    var obs_chrome: uia_chrome.RequestObservation = .{};
    defer obs_chrome.deinit();
    const res_chrome = try uia_chrome.findDocumentObservedBudgeted(&client, &window, .focused_only, &obs_chrome, .{
        .max_wait_ms = 200,
        .poll_ms = 5,
    });
    try t.expect(res_chrome.result == .no_focused_document);
    try t.expect(!res_chrome.polled);
    try t.expectEqual(@as(usize, 0), provider.state.candidate_reads);

    // 3. Contenteditable child inside `#input` resolves `.chat` via bounded parent ascent,
    //    normalizes the returned element to the editable host (`#input`), matches `expected = #input`,
    //    and passes `stillFocused(&window, &#input.element)`.
    provider.setFocusObservations(&span_child, &span_child);
    var obs_child: uia_chrome.RequestObservation = .{};
    defer obs_child.deinit();
    var child_res = try uia_input.focusedInputObserved(&client, &window, &chat_input.element, null, &doc.element, &obs_child, .{}, t.allocator, null);
    try t.expect(child_res == .matched);
    defer if (child_res == .matched) child_res.matched.deinit();
    try t.expectEqual(domain.youtube.InputKind.chat, child_res.matched.kind);
    try t.expectEqual(&chat_input.element, child_res.matched.element.get().?);
    try t.expect(try uia_input.stillFocused(&client, &window, &chat_input.element, .{}));

    // If the editable `#input` host becomes read-only, `stillFocused` fails closed for the child too.
    chat_input.editable = false;
    try t.expect(!try uia_input.stillFocused(&client, &window, &chat_input.element, .{}));
    chat_input.editable = true;

    // 4. Child inside a rejected `#search` box is fail-closed.
    provider.setFocusObservations(&search_child, &search_child);
    var obs_search: uia_chrome.RequestObservation = .{};
    defer obs_search.deinit();
    const search_res = try uia_input.focusedInputObserved(&client, &window, null, null, &doc.element, &obs_search, .{}, t.allocator, null);
    try t.expect(search_res == .wrong_input);

    // 5. Child nested deeper than `max_editable_host_ascent` (5 levels below `#input`) is rejected.
    provider.setFocusObservations(&d5_too_deep, &d5_too_deep);
    var obs_deep: uia_chrome.RequestObservation = .{};
    defer obs_deep.deinit();
    const deep_res = try uia_input.focusedInputObserved(&client, &window, null, null, &doc.element, &obs_deep, .{}, t.allocator, null);
    try t.expect(deep_res == .wrong_input);

    // 6. V36 20B-1: Child HWND `Pane` (`Chrome_RenderWidgetHostHWND`) is treated as transient focus host
    //    under `.focused_only`, retrying without DOM scan until document focus settles.
    var child_hwnd_pane: Node = .{ .kind = sdk.UIA_PaneControlTypeId, .parent = &root, .handle = provider.hwnd + 1, .focused = true };
    provider.resetCounts();
    provider.setCandidates(&root, &.{&doc});
    provider.setFocusObservations(&child_hwnd_pane, &chat_input);
    var obs_child_pane: uia_chrome.RequestObservation = .{};
    defer obs_child_pane.deinit();
    var res_child_pane = try uia_chrome.findDocumentObservedBudgeted(&client, &window, .focused_only, &obs_child_pane, .{
        .max_wait_ms = 200,
        .poll_ms = 5,
    });
    defer if (res_child_pane.result == .document) res_child_pane.result.document.deinit();
    try t.expect(res_child_pane.result == .document);
    try t.expectEqual(&doc.element, res_child_pane.result.document.get().?);
    try t.expectEqual(@as(usize, 0), provider.state.candidate_reads);
}
