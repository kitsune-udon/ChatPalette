//! Worker session, page proof, resolve, and LRU eviction tests.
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

test "a fresh worker rejects old page proofs" {
    const proof: framing.PageToken = "0123456789abcdef0123456789abcdef".*;
    const subsequent: framing.TypedRequest = .{ .hwnd = 1234, .video = "ZigTest0001".*, .page = .{ .token = proof }, .op = .{ .verify_and_enter = .{} } };
    var fresh: Worker = .{ .client = undefined };
    var refused: Reply = .{};
    try fresh.execute(std.testing.allocator, subsequent, &refused);
    try std.testing.expectEqual(framing.State.changed, refused.state);
    try std.testing.expectEqual(@as(?[32]u8, null), refused.page);
}

test "only a new browser context proof can inspect a background document" {
    const bind: framing.TypedRequest = .{ .hwnd = 1234, .page = .bind, .op = .browser_context };
    try std.testing.expectEqual(@as(?uia_chrome.DocumentLookup, .browser_context), main.documentBinding(bind));
    const resolve: framing.TypedRequest = .{ .hwnd = 1234, .page = .bind, .op = .resolve };
    try std.testing.expectEqual(@as(?uia_chrome.DocumentLookup, .foreground), main.documentBinding(resolve));
    const legacy: framing.TypedRequest = .{ .hwnd = 1234, .op = .browser_context };
    try std.testing.expect(main.documentBinding(legacy) == null);
    const saved: framing.TypedRequest = .{ .hwnd = 1234, .page = .{ .token = "0123456789abcdef0123456789abcdef".* }, .op = .browser_context };
    try std.testing.expect(main.documentBinding(saved) == null);
    for ([_]framing.TypedRequest{
        .{ .hwnd = 1234, .page = .bind, .op = .resolve },
        .{ .hwnd = 1234, .page = .bind, .op = .chat_focus },
        .{ .hwnd = 1234, .page = .bind, .op = .reactions_show },
        .{ .hwnd = 1234, .page = .bind, .op = .chat_focus_and_clear },
    }) |req| {
        try std.testing.expectEqual(@as(?uia_chrome.DocumentLookup, .foreground), main.documentBinding(req));
    }
    for ([_]framing.TypedRequest{
        .{ .hwnd = 1234, .page = .bind, .op = .{ .verify_and_insert = .{ .text = "x" } } },
        .{ .hwnd = 1234, .page = .bind, .op = .{ .verify_and_enter = .{} } },
    }) |req| {
        try std.testing.expectEqual(@as(?uia_chrome.DocumentLookup, .focused_only), main.documentBinding(req));
    }
    for ([_]framing.TypedRequest{
        .{ .hwnd = 1234, .video = "ZigTest0001".*, .page = .bind, .op = .{ .reaction_capture = .{ .x = 0, .y = 0 } } },
        .{ .hwnd = 1234, .video = "ZigTest0001".*, .page = .bind, .op = .reaction_check },
        .{ .hwnd = 1234, .video = "ZigTest0001".*, .page = .bind, .op = .{ .reaction_send = .{ .reaction = 1 } } },
    }) |req| {
        try std.testing.expect(main.documentBinding(req) == null);
    }
}

test "pure-UIA resolve returns current video and rejects changed video on confirmation" {
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;
    const t = std.testing;
    const first_video = "ZigTest0001";
    const second_video = "ZigTest0002";
    const first_url = "https://www.youtube.com/watch?v=" ++ first_video;
    const second_url = "https://www.youtube.com/watch?v=" ++ second_video;
    var root: provider.Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
    var address: provider.Node = .{
        .kind = sdk.UIA_EditControlTypeId,
        .id = provider.text("addressEditBox"),
        .value = provider.text(first_url),
        .parent = &root,
        .editable = true,
        .focused = false,
    };
    provider.setCandidates(&root, &.{&address});
    var worker: Worker = .{ .client = provider.client() };
    const win_ref = putTestWindow(&worker.client, provider.window());
    defer if (win_ref.address) |*cached| cached.deinit();

    // 1. Initial resolve reads video ID from UIA address bar.
    var initial: Reply = .{};
    try worker.executeWithContext(t.allocator, .{
        .hwnd = provider.hwnd,
        .op = .resolve,
    }, .{ .deadline = framing.deadlineAfter(framing.resolve_total_ms) }, &initial);
    try t.expectEqual(framing.State.ok, initial.state);
    try t.expectEqualStrings(first_video, initial.video());

    // 2. If browser navigates during Desktop HTTP fetch, post-fetch confirmation returns `.changed`.
    address.value = provider.text(second_url);
    var confirm_stale: Reply = .{};
    try worker.executeWithContext(t.allocator, .{
        .hwnd = provider.hwnd,
        .video = first_video.*,
        .op = .resolve,
    }, .{ .deadline = framing.deadlineAfter(framing.resolve_total_ms) }, &confirm_stale);
    try t.expectEqual(framing.State.changed, confirm_stale.state);

    // 3. Confirmation matching current video returns `.ok`.
    var confirm_ok: Reply = .{};
    try worker.executeWithContext(t.allocator, .{
        .hwnd = provider.hwnd,
        .video = second_video.*,
        .op = .resolve,
    }, .{ .deadline = framing.deadlineAfter(framing.resolve_total_ms) }, &confirm_ok);
    try t.expectEqual(framing.State.ok, confirm_ok.state);
    try t.expectEqualStrings(second_video, confirm_ok.video());

    // 4. Expired work_deadline fails closed via single deadline SSOT even for .resolve.
    var expired = try worker.handle(t.allocator, t.allocator, .{
        .hwnd = provider.hwnd,
        .op = .resolve,
    }, 1, null, null);
    defer expired.deinit();
    try t.expectEqual(framing.State.unavailable, expired.state);
    try t.expectEqual(@as(?framing.ResolveFailureKind, .deadline), expired.resolveFailureKind());
}

test "V26-10B regressions: focused_doc vs active_doc separation, fatal COM propagation, and cross-tab promote guard" {
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;
    const t = std.testing;
    const Node = provider.Node;

    var root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
    var doc_a: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var doc_b: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    // Browser chrome edit (parent is root, NOT doc_a) styled like a chat input.
    var chrome_edit: Node = .{
        .kind = sdk.UIA_EditControlTypeId,
        .parent = &root,
        .name = provider.text("チャット…"),
        .editable = true,
        .focused = true,
    };
    var chat_group_a: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &doc_a, .class = provider.text("yt-live-chat-text-input-field-renderer") };
    var chat_a: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &chat_group_a, .id = provider.text("input"), .editable = true };

    var client = provider.client();
    var window = provider.windowWithDocumentWalker();
    window.test_foreground = true;

    // [B1]: Resolving foreground document while focus is on browser chrome falls back to unique visible doc_a
    // in `active_document`, leaving `focused_doc_state == .no_document` so `focusedInputObserved` fails closed.
    provider.resetCounts();
    provider.setCandidates(&root, &.{&doc_a});
    provider.setFocusObservations(&chrome_edit, &chrome_edit);
    var obs: uia_chrome.RequestObservation = .{};
    defer obs.deinit();
    const state = try uia_chrome.documentActiveStateObserved(&client, &window, &doc_a.element, &obs, .{});
    try t.expectEqual(uia_chrome.DocumentActiveState.active, state);
    try t.expect(obs.hasActiveDocument());
    try t.expectEqual(@as(uia_chrome.RequestObservation.FocusedDocState, .no_document), obs.focusedDocState());
    try t.expect(obs.focusedDocument() == null);
    try t.expectEqual(uia_input.FocusedInputResult.wrong_input, try uia_input.focusedInputObserved(&client, &window, null, null, &doc_a.element, &obs, .{}, t.allocator, null));
    var observed_chrome = try uia_input.focusedInputObserved(&client, &window, null, .{ .element = &chrome_edit.element, .kind = .chat }, &doc_a.element, &obs, .{}, t.allocator, null);
    defer if (observed_chrome == .matched) observed_chrome.matched.deinit();
    try t.expectEqual(uia_input.FocusedInputResult.wrong_input, observed_chrome);

    // [B2]: Fatal COM errors (RPC_E_DISCONNECTED) propagate from findChat instead of being swallowed as missing.
    var disconnected = chat_a;
    disconnected.parent_hr = @bitCast(@as(u32, 0x80010108));
    provider.setCandidates(&doc_a, &.{&disconnected});
    try t.expectError(error.AutomationDisconnected, input_ops.findChatInCachedWithToken(&client, &window, &doc_a.element, null, .{}, t.allocator));

    // [B6] (V41 25B-2): Unified PageSession isolates chat input strictly per bound page token (no unbound cross-page leaks).
    var cache: session.PageSessionCache = .{};
    defer cache.deinit();
    const video: uia_core.Video = "ZigTest0001".*;
    const tok_a: [32]u8 = @splat('1');
    const tok_b: [32]u8 = @splat('2');
    seedTestSession(&cache, provider.hwnd, &doc_a.element, tok_a, video);
    seedTestSession(&cache, provider.hwnd, &doc_b.element, tok_b, video);
    cache.storeInput(provider.hwnd, null, video, &chat_a.element, .chat);
    try t.expect(cache.cachedChat(provider.hwnd, null, video) == null);
    try t.expect(cache.cachedChat(provider.hwnd, tok_b, video) == null);
    cache.storeInput(provider.hwnd, tok_a, video, &chat_a.element, .chat);
    try t.expectEqual(&chat_a.element, cache.cachedChat(provider.hwnd, tok_a, video).?);
    try t.expect(cache.cachedChat(provider.hwnd, tok_b, video) == null);

    obs.deinit();
    cache.deinit();
    for ([_]*Node{ &root, &doc_a, &doc_b, &chrome_edit, &chat_group_a, &chat_a, &disconnected }) |node|
        try node.expectReleased();
}

test "V28-12B regressions: ResolveError SSOT, multi-tab reaction LRU, and observation invalidation" {
    const t = std.testing;
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;

    // 1. State.bindsPageProof & ResolveFailureKind.fromError cover all 5 previously unmapped errors.
    try t.expect(framing.State.ok.bindsPageProof(.browser_context));
    try t.expect(framing.State.inserted.bindsPageProof(.verify_and_insert));
    try t.expect(!framing.State.inserted.bindsPageProof(.chat_focus_and_clear));
    try t.expect(!framing.State.changed.bindsPageProof(.browser_context));
    try t.expectEqual(@as(?framing.ResolveFailureKind, .metadata), framing.ResolveFailureKind.fromError(error.InvalidMetadata));
    try t.expectEqual(@as(?framing.ResolveFailureKind, .automation), framing.ResolveFailureKind.fromError(error.ElementNotAvailable));
    try t.expectEqual(@as(?framing.ResolveFailureKind, .automation), framing.ResolveFailureKind.fromError(error.AutomationTimeout));
    try t.expectEqual(@as(?framing.ResolveFailureKind, .automation), framing.ResolveFailureKind.fromError(error.AccessDenied));
    try t.expectEqual(@as(?framing.ResolveFailureKind, .automation), framing.ResolveFailureKind.fromError(error.AutomationDisconnected));

    // 2. Registry.findWithToken preserves multi-tab reaction caches on the same HWND instead of evicting sibling tabs.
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
    var registry: reactions_mod.Registry = .{ .allocator = t.allocator };
    defer registry.deinit();
    try registry.configureDirect(&reg_entries);
    const profile = registry.registration("brave").?;

    var root: provider.Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
    var doc_a: provider.Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var doc_b: provider.Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    const names = [_][]const u16{
        provider.text("Heart"),
        provider.text("Smile"),
        provider.text("Party"),
        provider.text("Surprise"),
        provider.text("100 points"),
    };
    var btns_a: [5]provider.Node = undefined;
    var btns_b: [5]provider.Node = undefined;
    var ptrs_a: [5]*provider.Node = undefined;
    var ptrs_b: [5]*provider.Node = undefined;
    for (0..5) |idx| {
        btns_a[idx] = .{ .kind = sdk.UIA_ButtonControlTypeId, .parent = &doc_a, .name = names[idx], .invokable = true };
        btns_b[idx] = .{ .kind = sdk.UIA_ButtonControlTypeId, .parent = &doc_b, .name = names[idx], .invokable = true };
        ptrs_a[idx] = &btns_a[idx];
        ptrs_b[idx] = &btns_b[idx];
    }
    var client = provider.client();
    var window = provider.window();
    const tok_a: [32]u8 = @splat('a');
    const tok_b: [32]u8 = @splat('b');
    const vid_a: uia_core.Video = "ZigTest000A".*;
    const vid_b: uia_core.Video = "ZigTest000B".*;

    var sessions: session.PageSessionCache = .{};
    defer sessions.deinit();
    seedTestSession(&sessions, window.hwnd, &doc_a.element, tok_a, vid_a);
    seedTestSession(&sessions, window.hwnd, &doc_b.element, tok_b, vid_b);

    provider.setCandidates(&doc_a, &ptrs_a);
    var first_a = try registry.findWithToken(t.allocator, &client, &sessions, &window, vid_a, profile, &doc_a.element, tok_a, 0, .{});
    defer first_a.deinit();
    try t.expect(first_a.target_element.get() != null and first_a.group == null and !first_a.cached);

    provider.setCandidates(&doc_b, &ptrs_b);
    var first_b = try registry.findWithToken(t.allocator, &client, &sessions, &window, vid_b, profile, &doc_b.element, tok_b, 0, .{});
    defer first_b.deinit();
    try t.expect(first_b.target_element.get() != null and first_b.group == null and !first_b.cached);
    try t.expectEqual(@as(usize, 2), sessions.len());

    // Switching back to tab A on the same HWND hits cache inside unified PageSession without re-scanning UIA!
    provider.setCandidates(&doc_a, &.{});
    var hit_a = try registry.findWithToken(t.allocator, &client, &sessions, &window, vid_a, profile, &doc_a.element, tok_a, 0, .{});
    defer hit_a.deinit();
    try t.expect(hit_a.target_element.get() != null and hit_a.group == null and hit_a.cached);
    first_a.deinit();
    first_b.deinit();
    hit_a.deinit();
    sessions.deinit();
    registry.deinit();
    for (0..5) |idx| {
        try btns_a[idx].expectReleased();
        try btns_b[idx].expectReleased();
    }

    // 4. RequestObservation.reset clears cached focus and active document state.
    var obs: uia_chrome.RequestObservation = .{};
    defer obs.deinit();
    var retained = win.ComPtr(win.Element).initRetained(&doc_a.element);
    obs.setSampledFocus(retained.take(), true);
    obs.setFocusedDoc(.{ .in_document = win.ComPtr(win.Element).initRetained(&doc_a.element) });
    obs.recordActiveDocument(&doc_a.element);
    obs.reset();
    try t.expect(!obs.isFocusQueried());
    try t.expectEqual(uia_chrome.RequestObservation.FocusedDocState.unknown, obs.focusedDocState());
    try t.expect(!obs.hasActiveDocument());
    try t.expect(obs.focusedDocument() == null);
    try doc_a.expectReleased();
}

test "V31 15B: dead HWND windowFor eviction, SPA PageProof eviction, and verify_input bind chat_cache pre-resolve" {
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;
    const t = std.testing;
    const Node = provider.Node;

    var root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
    var doc_a: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var address: Node = .{
        .kind = sdk.UIA_EditControlTypeId,
        .id = provider.text("addressEditBox"),
        .value = provider.text("https://www.youtube.com/watch?v=ZigTest0002"),
        .parent = &root,
        .editable = true,
        .focused = false,
    };
    var chat_box: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &doc_a, .class = provider.text("yt-live-chat-text-input-field-renderer") };
    var chat_input: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &chat_box, .id = provider.text("input"), .editable = true, .focused = true };

    var worker: Worker = .{ .client = provider.client() };
    const win_ref = putTestWindow(&worker.client, provider.windowWithDocumentWalker());
    win_ref.test_foreground = true;
    provider.setCandidates(&root, &.{&address});
    _ = try uia_chrome.readVideoObserved(&worker.client, win_ref, null, std.heap.c_allocator);
    defer {
        worker.sessions.deinit();
        if (win_ref.address) |*cached| cached.deinit();
    }

    // 1. Video mismatch in validateResolvedPage returns .changed WITHOUT evicting saved Tab A session
    //    (preserving Tab A across tab switches); true same-document SPA eviction happens via resolveDocToken.
    const vid_a: uia_core.Video = "ZigTest0001".*;
    const vid_b: uia_core.Video = "ZigTest0002".*;
    const stale_tok: [32]u8 = @splat('a');
    seedTestSession(&worker.sessions, provider.hwnd, &doc_a.element, stale_tok, vid_a);
    worker.sessions.storeInput(provider.hwnd, stale_tok, vid_a, &chat_input.element, .chat);

    var tab_switch_reply: Reply = .{};
    defer provider.setFocusObservations(null, null);
    provider.setFocusObservations(&chat_input, &chat_input);
    try worker.execute(t.allocator, .{
        .hwnd = provider.hwnd,
        .video = vid_b,
        .page = .{ .token = stale_tok },
        .op = .{ .verify_and_enter = .{} },
    }, &tab_switch_reply);
    try t.expectEqual(framing.State.changed, tab_switch_reply.state);
    try t.expectEqual(@as(usize, 1), worker.sessions.len());
    try t.expectEqual(&chat_input.element, worker.sessions.cachedChat(provider.hwnd, stale_tok, vid_a).?);

    // True SPA navigation: PageToken=bind via chat_focus on the SAME doc_a with vid_b evicts stale_tok via resolveDocToken
    // and binds verified_input directly to the newly minted token without an extra inDocumentCached walk.
    var bind_arena = std.heap.ArenaAllocator.init(t.allocator);
    defer bind_arena.deinit();
    provider.resetCounts();
    provider.setCandidates(&root, &.{&doc_a});
    provider.setFocusObservations(&chat_input, &chat_input);
    var spa_bind_reply: Reply = .{};
    try worker.execute(bind_arena.allocator(), .{
        .hwnd = provider.hwnd,
        .video = vid_b,
        .page = .bind,
        .op = .chat_focus,
    }, &spa_bind_reply);
    try t.expectEqual(framing.State.focused, spa_bind_reply.state);
    try t.expect(spa_bind_reply.page != null);
    try t.expect(!std.mem.eql(u8, &stale_tok, &spa_bind_reply.page.?));
    try t.expectEqual(@as(usize, 1), worker.sessions.len());
    try t.expectEqual(&chat_input.element, worker.sessions.cachedChat(provider.hwnd, spa_bind_reply.page.?, vid_b).?);
    // Only 2 document_walker steps (single documentOfWithCache walk: chat_input -> doc_a -> root);
    // zero post-bind promoteUnboundInput/inDocumentCached walk (which would add 2 more steps).
    try t.expectEqual(@as(usize, 2), provider.state.document_walker_steps);

    // 2. chat_focus (PageToken=bind) pre-resolves existing doc token and hits bound chat_input inside unified PageSession.
    var req_arena = std.heap.ArenaAllocator.init(t.allocator);
    defer req_arena.deinit();
    const live_tok = spa_bind_reply.page.?;
    provider.setFocusObservations(&chat_input, &chat_input);
    var focus_reply: Reply = .{};
    try worker.execute(req_arena.allocator(), .{
        .hwnd = provider.hwnd,
        .video = vid_b,
        .page = .bind,
        .op = .chat_focus,
    }, &focus_reply);
    try t.expectEqual(framing.State.focused, focus_reply.state);
    try t.expectEqualSlices(u8, &live_tok, &focus_reply.page.?);
    try t.expectEqual(@as(usize, 1), worker.sessions.len());

    // 2b. Non-matching editable focus inside doc_a preserves discovered Document in obs without a second ancestor walk,
    //     and `.ancestor`-cached `focused_document` exposes `get_CachedIsOffscreen` cleanly under strict cache enforcement.
    var non_chat_input: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &doc_a, .id = provider.text("input"), .editable = true, .focused = true };
    provider.setFocusObservations(&non_chat_input, &non_chat_input);
    var obs_non_chat: uia_chrome.RequestObservation = .{};
    defer obs_non_chat.deinit();
    try t.expectEqual(
        uia_input.FocusedInputResult.wrong_input,
        try uia_input.focusedInputObserved(&worker.client, win_ref, null, null, &doc_a.element, &obs_non_chat, .{}, t.allocator, null),
    );
    try t.expectEqual(uia_chrome.RequestObservation.FocusedDocState.in_document, obs_non_chat.focusedDocState());
    const cached_doc = obs_non_chat.focusedDocument().?;
    try t.expectEqual(&doc_a.element, cached_doc);
    var offscreen: sdk.BOOL = sdk.TRUE;
    try t.expectEqual(sdk.S_OK, win.call("get_CachedIsOffscreen", cached_doc, .{&offscreen}));
    try t.expectEqual(sdk.FALSE, offscreen);
    // Unrequested property on `.ancestor` cache (e.g., HasKeyboardFocus) must fail with E_INVALIDARG.
    var uncached_focus: sdk.BOOL = sdk.FALSE;
    try t.expectEqual(sdk.E_INVALIDARG, win.call("get_CachedHasKeyboardFocus", cached_doc, .{&uncached_focus}));
    obs_non_chat.deinit();

    // 3. Dead HWND in windowForTracked is evicted and returns error.WindowUnavailable instead of hitting stale Window.
    const DeadHook = struct {
        fn alive(_: usize) bool {
            return false;
        }
    };
    const prev_alive = worker.client.window_alive_fn;
    worker.client.window_alive_fn = DeadHook.alive;
    defer worker.client.window_alive_fn = prev_alive;
    try t.expectError(error.WindowUnavailable, uia_chrome.windowForTracked(&worker.client, provider.hwnd, null));
    try t.expectEqual(@as(usize, 0), worker.client.windows.len);
}

test "V36 20B: input_cache separates chat/comment per page, FocusProof cascades on page eviction, and win.check maps UIA errors" {
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;
    const t = std.testing;
    const Node = provider.Node;

    var root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
    var doc: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var chat_el: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &doc, .editable = true };
    var comment_el: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &doc, .editable = true };

    var worker: Worker = .{ .client = provider.client() };
    const win_ref = putTestWindow(&worker.client, provider.windowWithDocumentWalker());
    win_ref.test_foreground = true;
    defer {
        worker.sessions.deinit();
    }

    const vid: uia_core.Video = "ZigTest0001".*;
    const tok = worker.sessions.insertPageSession(win_ref.hwnd, &doc.element, vid);

    // 1. Storing `.chat` and `.comment` on the same `(hwnd, page)` retains both entries independently inside the unified PageSession.
    worker.sessions.storeInput(provider.hwnd, tok, vid, &chat_el.element, .chat);
    worker.sessions.storeInput(provider.hwnd, tok, vid, &comment_el.element, .comment);
    try t.expectEqual(@as(usize, 1), worker.sessions.len());
    try t.expectEqual(&chat_el.element, worker.sessions.cachedChat(provider.hwnd, tok, vid).?);
    try t.expectEqual(&comment_el.element, worker.sessions.cachedInput(provider.hwnd, tok, vid, .comment).?.element);

    // 2. Evicting the page session atomically releases both inputs and `FocusProof` bound to that `page_token`.
    worker.sessions.setFocus(.{
        .hwnd = provider.hwnd,
        .element = win.ComPtr(win.Element).initRetained(&chat_el.element),
        .token = @splat('f'),
        .video = vid,
        .page_token = tok,
    });
    worker.sessions.evictPage(provider.hwnd, tok);
    try t.expectEqual(@as(usize, 0), worker.sessions.len());
    try t.expect(worker.sessions.cachedChat(provider.hwnd, tok, vid) == null);
    try t.expect(worker.sessions.focus == null);

    // 3. `win.check` distinguishes UIA_E_ELEMENTNOTENABLED and UIA_E_INVALIDOPERATION.
    try t.expectError(error.ElementNotEnabled, win.check(sdk.UIA_E_ELEMENTNOTENABLED));
    try t.expectError(error.InvalidAutomationOperation, win.check(sdk.UIA_E_INVALIDOPERATION));
}

test "V37 21B: InputKind eviction isolation, light->full doc reset, and document_changed preservation" {
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;
    const t = std.testing;
    const Node = provider.Node;

    var root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
    var doc_a: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var doc_b: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var chat_box_a: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &doc_a, .class = provider.text("yt-live-chat-text-input-field-renderer") };
    var chat_a: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &chat_box_a, .id = provider.text("input"), .editable = true, .focused = true };
    var comment_box_a: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &doc_a, .class = provider.text("ytd-commentbox") };
    var comment_a: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &comment_box_a, .id = provider.text("contenteditable-root"), .editable = true, .focused = true };
    var chat_box_b: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &doc_b, .class = provider.text("yt-live-chat-text-input-field-renderer") };
    var chat_b: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &chat_box_b, .id = provider.text("input"), .editable = true, .focused = true };

    var client = provider.client();
    var window = provider.windowWithDocumentWalker();
    window.test_foreground = true;
    var sessions: session.PageSessionCache = .{};
    defer sessions.deinit();

    const vid: uia_core.Video = "ZigTest0001".*;
    const tok_a = sessions.insertPageSession(provider.hwnd, &doc_a.element, vid);

    // 1. Unified PageSession holds both `.chat` and `.comment` cleanly per page token.
    sessions.storeInput(provider.hwnd, tok_a, vid, &chat_a.element, .chat);
    sessions.storeInput(provider.hwnd, tok_a, vid, &comment_a.element, .comment);
    try t.expectEqual(@as(usize, 1), sessions.len());
    try t.expectEqual(&chat_a.element, sessions.cachedChat(provider.hwnd, tok_a, vid).?);
    try t.expectEqual(&comment_a.element, sessions.cachedInput(provider.hwnd, tok_a, vid, .comment).?.element);

    // 2. evictChat removes ONLY `.chat` and preserves `.comment` on the same `(hwnd, page)`.
    sessions.evictChat(provider.hwnd, tok_a);
    try t.expect(sessions.cachedChat(provider.hwnd, tok_a, vid) == null);
    try t.expectEqual(&comment_a.element, sessions.cachedInput(provider.hwnd, tok_a, vid, .comment).?.element);

    // 3. Light -> full focus upgrade structurally clears stale focusedDocument and active_document.
    provider.setFocusObservations(&chat_a, &chat_b);
    defer provider.setFocusObservations(null, null);
    var obs: uia_chrome.RequestObservation = .{};
    defer obs.deinit();
    var light = try uia_chrome.observeFocused(&client, &obs);
    defer light.deinit();
    obs.setFocusedDoc(.{ .in_document = win.ComPtr(win.Element).initRetained(&doc_a.element) });
    obs.recordActiveDocument(&doc_a.element);
    try t.expectEqual(&doc_a.element, obs.focusedDocument().?);
    var full = try uia_chrome.observeFocusedInput(&client, &obs);
    defer full.deinit();
    // Upgrading light->full MUST clear stale doc_a before inspecting chat_b!
    try t.expectEqual(uia_chrome.RequestObservation.FocusedDocState.unknown, obs.focusedDocState());
    try t.expect(obs.focusedDocument() == null);
    try t.expect(!obs.hasActiveDocument());

    // 4. focusedInputObserved preserves `.document_changed` when focused chat belongs to doc_b instead of doc_a.
    provider.setFocusObservations(&chat_b, &chat_b);
    obs.reset();
    var observed = try uia_input.focusedInputObserved(&client, &window, null, null, &doc_a.element, &obs, .{}, t.allocator, null);
    defer if (observed == .matched) observed.matched.deinit();
    try t.expectEqual(uia_input.FocusedInputResult.document_changed, observed);

    // 5. V40 24B-1: `focusedInputObserved` DOM scan already marked focus stale; a freshly sampled focus starts fresh
    //    until `markFocusStaleForCommit()` marks it non-fresh.
    try t.expect(!obs.isFocusFreshForCommit());
    obs.reset();
    var fresh_sample = try uia_chrome.observeFocusedInput(&client, &obs);
    defer fresh_sample.deinit();
    try t.expect(obs.isFocusFreshForCommit());
    obs.markFocusStaleForCommit();
    try t.expect(!obs.isFocusFreshForCommit());
}

test "V44 28B: wake_event wakes WaitBudget on bumpCancelEpoch, reactions.lookup abort leaks 0 COM refs, and stale window PID evicts PageSessionCache" {
    const t = std.testing;
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;

    // 1. SharedState.bumpCancelEpoch wakes WaitBudget.sleepNext in << poll_ms,
    //    and a prior bumpCancelEpoch() NEVER causes a 0 ms skip for a subsequent request's epoch.
    var shared: framing.SharedState = .{};
    _ = shared.bumpCancelEpoch();
    const fresh_epoch = shared.cancelEpoch();
    var settle_timer = try std.time.Timer.start();
    try t.expect(!shared.waitForAbort(fresh_epoch, 40));
    try t.expect((settle_timer.read() / std.time.ns_per_ms) >= 15);

    var budget = framing.WaitBudget.fromToken(.{
        .shared = &shared,
        .cancel_epoch = shared.cancelEpoch(),
    }, 3000, 2000);
    try budget.start();

    const Canceller = struct {
        shared: *framing.SharedState,
        fn run(ctx: *@This()) void {
            std.Thread.sleep(25 * std.time.ns_per_ms);
            _ = ctx.shared.bumpCancelEpoch();
        }
    };
    var c: Canceller = .{ .shared = &shared };
    const th = try std.Thread.spawn(.{}, Canceller.run, .{&c});
    defer th.join();

    var timer = try std.time.Timer.start();
    try t.expect(budget.sleepNext() == .cancelled);
    const elapsed_ms = timer.read() / std.time.ns_per_ms;
    try t.expect(elapsed_ms < 1500);

    // 2. P0 COM ref leak regression: aborting inside `reactions.lookup` loop releases `owned_el` with 0 leaks.
    {
        var root: provider.Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
        var doc: provider.Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
        var btn: provider.Node = .{ .kind = sdk.UIA_ButtonControlTypeId, .parent = &doc, .name = provider.text("Heart"), .invokable = true };
        provider.setCandidates(&doc, &.{&btn});
        defer provider.setCandidates(&doc, &.{});

        var client = provider.client();
        const win_ref = putTestWindow(&client, provider.windowWithDocumentWalker());
        defer client.windows.clear();
        _ = win_ref.storeBrowser(1, "brave");

        var registry: reactions_mod.Registry = .{ .allocator = t.allocator };
        defer registry.deinit();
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
        try registry.configureDirect(&reg_entries);
        var sessions: session.PageSessionCache = .{};
        defer sessions.deinit();
        const profile = registry.registration("brave").?;
        const aborted_tok: framing.ExecutionToken = .{
            .shared = &shared,
            .cancel_epoch = 0, // already bumped above -> immediately aborted
        };
        try t.expectError(
            error.WorkerRequestCancelled,
            registry.findWithToken(t.allocator, &client, &sessions, win_ref, "V44Abort001".*, profile, &doc.element, @splat('c'), null, aborted_tok),
        );
        try btn.expectReleased();
        try doc.expectReleased();
    }

    // 3. Dead/reused HWND in WindowLru triggers `evicted_stale = true` -> Worker evicts stale PageSessionCache entries.
    {
        var root: provider.Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
        var doc: provider.Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
        var worker: Worker = .{ .client = provider.client() };
        defer {
            worker.sessions.deinit();
            worker.client.windows.clear();
        }
        const DeadHook = struct {
            fn isAlive(_: usize) bool {
                return false;
            }
        };
        worker.client.window_alive_fn = DeadHook.isAlive;

        var stale_win = provider.windowWithDocumentWalker();
        stale_win.hwnd = provider.hwnd;
        stale_win.window_pid = 999_999;
        _ = putTestWindow(&worker.client, stale_win);
        const tok: [32]u8 = @splat('e');
        seedTestSession(&worker.sessions, provider.hwnd, &doc.element, tok, "V44PidEv001".*);
        try t.expectEqual(@as(usize, 1), worker.sessions.len());
        var evicted = false;
        try t.expectError(error.WindowUnavailable, uia_chrome.windowForTracked(&worker.client, provider.hwnd, &evicted));
        try t.expect(evicted);
        worker.sessions.evictWindow(provider.hwnd);
        try t.expectEqual(@as(usize, 0), worker.sessions.len());
        try doc.expectReleased();
    }
}

test "V53 M4: single-atomic Futex cancel, 1-RTT expected_channel verify_and_insert, and cancelled > timed_out" {
    const t = std.testing;
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;
    const Node = provider.Node;
    // 1. Single-atomic `cancel_epoch` wakes blocked `waitForAbort` immediately via Futex.
    {
        var shared: framing.SharedState = .{};
        const initial = shared.cancelEpoch();
        try t.expect(!shared.isAborted(initial));
        const Waker = struct {
            fn run(s: *framing.SharedState) void {
                std.Thread.sleep(15 * std.time.ns_per_ms);
                _ = s.bumpCancelEpoch();
            }
        };
        const thread = try std.Thread.spawn(.{}, Waker.run, .{&shared});
        defer thread.join();
        const woken = shared.waitForAbort(initial, 1000);
        try t.expect(woken);
        try t.expect(shared.isAborted(initial));
    }

    // 2. 1-RTT `verify_and_insert` with `expected_channel`: mismatch aborts with `.changed` + detected channel
    //    before touching input, and cancel returns `.cancelled`.
    {
        var root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
        var doc: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
        var address: Node = .{
            .kind = sdk.UIA_EditControlTypeId,
            .id = provider.text("addressEditBox"),
            .value = provider.text("https://www.youtube.com/watch?v=V53OneRtt01"),
            .parent = &root,
            .editable = true,
            .focused = false,
        };
        var worker: Worker = .{ .client = provider.client() };
        const win_ref = putTestWindow(&worker.client, provider.windowWithDocumentWalker());
        win_ref.test_foreground = true;
        provider.setCandidates(&root, &.{&address});
        _ = try uia_chrome.readVideoObserved(&worker.client, win_ref, null, t.allocator);
        defer {
            worker.sessions.deinit();
            if (win_ref.address) |*cached| cached.deinit();
        }
        const vid: uia_core.Video = "V53OneRtt01".*;
        const tok: [32]u8 = @splat('v');
        seedTestSession(&worker.sessions, provider.hwnd, &doc.element, tok, vid);

        const Fetcher = struct {
            mode: enum { mismatched, cancelled },
            called: bool = false,
            fn fetch(raw: ?*anyopaque, alloc: std.mem.Allocator, _: uia_core.Video, _: framing.ExecutionToken) anyerror!main.oembed.Metadata {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                self.called = true;
                return switch (self.mode) {
                    .mismatched => .{
                        .author = try alloc.dupe(u8, "ActualAuthor"),
                        .channel = try alloc.dupe(u8, "UC_ACTUAL_CHANNEL"),
                    },
                    .cancelled => error.WorkerRequestCancelled,
                };
            }
        };

        var mismatch_ctx: Fetcher = .{ .mode = .mismatched };
        worker.metadata_fetch_fn = Fetcher.fetch;
        worker.metadata_fetch_ctx = &mismatch_ctx;
        var mismatch_reply = try worker.handle(t.allocator, t.allocator, .{
            .hwnd = provider.hwnd,
            .video = vid,
            .page = .{ .token = tok },
            .op = .{ .verify_and_insert = .{ .text = "hello", .expected_channel = "UC_EXPECTED_CHANNEL" } },
        }, null, null, null);
        defer mismatch_reply.deinit();
        try t.expect(mismatch_ctx.called);
        try t.expectEqual(framing.State.changed, mismatch_reply.state);
        try t.expectEqualStrings("UC_ACTUAL_CHANNEL", mismatch_reply.channel());

        var cancel_ctx: Fetcher = .{ .mode = .cancelled };
        worker.metadata_fetch_ctx = &cancel_ctx;
        var cancel_reply = try worker.handle(t.allocator, t.allocator, .{
            .hwnd = provider.hwnd,
            .video = vid,
            .page = .{ .token = tok },
            .op = .{ .verify_and_insert = .{ .text = "hello", .expected_channel = "UC_EXPECTED_CHANNEL" } },
        }, null, null, null);
        defer cancel_reply.deinit();
        try t.expect(cancel_ctx.called);
        try t.expectEqual(framing.State.cancelled, cancel_reply.state);
        try t.expectEqual(@as(usize, 0), cancel_reply.channel().len);
        worker.metadata_fetch_fn = null;
        worker.metadata_fetch_ctx = null;
    }

    // 3. `.cancelled` takes priority over an already-expired deadline on `.resolve`.
    {
        var shared: framing.SharedState = .{};
        const stale_epoch = shared.cancelEpoch();
        _ = shared.bumpCancelEpoch();
        var worker: Worker = .{ .client = provider.client() };
        defer worker.sessions.deinit();
        var reply = try worker.handle(t.allocator, t.allocator, .{
            .hwnd = provider.hwnd,
            .op = .resolve,
        }, 1, &shared, stale_epoch);
        defer reply.deinit();
        try t.expectEqual(framing.State.cancelled, reply.state);
        try t.expect(reply.resolveFailureKind() == null);
    }
}

test "V54 M1: SharedMetadataCache returns caller-owned clones safe across eviction and Worker.resetComApartment releases conditions cleanly" {
    const t = std.testing;
    const provider = @import("uia_test_provider.zig");

    // 1. SharedMetadataCache.lookupClone returns an independent clone that stays valid after eviction.
    {
        var cache = main.oembed.SharedMetadataCache.init(t.allocator);
        defer cache.deinit();
        const vid0: uia_core.Video = "V54Cache000".*;
        var a0 = "Caster0".*;
        var c0 = "UC_CH_0".*;
        cache.storeClone(vid0, .{ .author = &a0, .channel = &c0 });
        const owned = try (cache.lookupClone(t.allocator, vid0) orelse return error.TestUnexpectedResult);
        defer owned.deinit(t.allocator);
        // Evict all 32 slots with fresh entries; `owned` must remain valid and leak-free.
        var a_other = "Other".*;
        var c_other = "UC_OTHER".*;
        for (1..40) |idx| {
            var v: uia_core.Video = undefined;
            _ = std.fmt.bufPrint(&v, "V54Evict{d:0>3}", .{idx}) catch unreachable;
            cache.storeClone(v, .{ .author = &a_other, .channel = &c_other });
        }
        try t.expectEqualStrings("Caster0", owned.author);
        try t.expectEqualStrings("UC_CH_0", owned.channel);
    }

    // 2. Worker.resetComApartment marks needs_reinit, clears sessions/conditions without breaking snapshot length,
    //    and prevents null-dereference when client is uninitialized.
    {
        var worker: Worker = .{ .client = provider.client() };
        defer worker.deinit();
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
        try t.expectEqual(@as(usize, 1), worker.registry.conditions.len);
        worker.resetComApartment();
        try t.expect(worker.needs_reinit);
        try t.expect(!worker.client.isReady());
        try t.expectEqual(@as(usize, 1), worker.registry.conditions.len);
        try t.expect(worker.registry.conditions[0].get() == null);
    }
}

test "V55 M1: oEmbed ResolveDeadlineExceeded is never negative-cached and Mode.deadlineMsFor centralizes auto-mode budget" {
    const t = std.testing;
    const oembed = @import("oembed.zig");
    const sc = @import("spec_constants");
    var cache = oembed.SharedMetadataCache.init(t.allocator);
    defer cache.deinit();
    const vid = "dQw4w9WgXcQ".*;
    cache.storeClone(vid, error.ResolveDeadlineExceeded);
    try t.expect(cache.lookupClone(t.allocator, vid) == null);

    try t.expectEqual(sc.worker_input_deadline_ms, framing.Mode.deadlineMsFor(.{
        .hwnd = 1,
        .op = .{ .verify_and_insert = .{ .text = "hi", .expected_channel = "" } },
    }));
    try t.expectEqual(sc.worker_default_deadline_ms, framing.Mode.deadlineMsFor(.{
        .hwnd = 1,
        .op = .{ .verify_and_insert = .{ .text = "hi", .expected_channel = "/@chan" } },
    }));
}
