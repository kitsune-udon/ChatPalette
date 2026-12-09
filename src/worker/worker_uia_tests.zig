//! Worker UIA chrome, address bar, document, and focus-retry tests.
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

test "address lookup checks document ownership, editing focus, and cached navigation" {
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;
    const Node = provider.Node;
    var root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
    var document: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var child: Node = .{ .kind = sdk.UIA_EditControlTypeId, .focused = false };
    var address: Node = .{
        .kind = sdk.UIA_ComboBoxControlTypeId,
        .id = provider.text("urlbar-input"),
        .value = provider.text("https://www.youtube.com/watch?v=ZigTest0001"),
        .parent = &root,
        .editable = true,
        .focused = false,
        .focus_child = &child,
    };
    var decoy = address;
    decoy.parent = &document;
    decoy.value = provider.text("https://www.youtube.com/watch?v=ZigTest0003");
    var replacement: Node = .{
        .kind = sdk.UIA_EditControlTypeId,
        .id = provider.text("addressEditBox"),
        .value = provider.text("https://www.youtube.com/watch?v=ZigTest0004"),
        .parent = &root,
        .editable = true,
        .focused = false,
    };

    var client = provider.client();
    var window = provider.window();
    const candidates = [_]*Node{ &decoy, &address, &replacement };
    provider.setCandidates(&root, &candidates);
    const first = (try uia_chrome.readVideoContext(&client, &window, null, std.testing.allocator)).?;
    try std.testing.expectEqualStrings("ZigTest0001", &first.id);
    try std.testing.expect(first.page == .watch);
    try std.testing.expectEqual(@as(usize, 0), decoy.value_reads);
    try std.testing.expectEqual(@as(usize, 2), provider.state.candidate_reads);

    child.focused = true;
    try std.testing.expect(try uia_chrome.readVideoContext(&client, &window, null, std.testing.allocator) == null);
    try std.testing.expectEqual(@as(usize, 1), address.value_reads);
    child.focused = false;
    address.focused = true;
    try std.testing.expect(try uia_chrome.readVideoContext(&client, &window, null, std.testing.allocator) == null);
    try std.testing.expectEqual(@as(usize, 1), address.value_reads);
    address.focused = false;
    address.value = provider.text("https://www.youtube.com/live_chat?v=ZigTest0002&is_popout=1");
    const navigated = (try uia_chrome.readVideoContext(&client, &window, null, std.testing.allocator)).?;
    try std.testing.expectEqualStrings("ZigTest0002", &navigated.id);
    try std.testing.expect(navigated.page == .popout);
    address.value = provider.text("https://example.test/");
    try std.testing.expect(try uia_chrome.readVideoContext(&client, &window, null, std.testing.allocator) == null);
    try std.testing.expectEqual(@as(usize, 2), provider.state.candidate_reads);
    try std.testing.expectEqual(@as(usize, 0), replacement.value_reads);

    address.foreign = true;
    provider.setCandidates(&root, candidates[2..]);
    const recovered = (try uia_chrome.readVideoContext(&client, &window, null, std.testing.allocator)).?;
    try std.testing.expectEqualStrings("ZigTest0004", &recovered.id);
    try std.testing.expectEqual(@as(usize, 3), address.value_reads);
    replacement.offscreen = true;
    provider.setCandidates(&root, &.{});
    try std.testing.expect(try uia_chrome.readVideoContext(&client, &window, null, std.testing.allocator) == null);
    try std.testing.expectEqual(@as(usize, 1), replacement.value_reads);
    for ([_]*Node{ &root, &document, &child, &address, &decoy, &replacement }) |node|
        try node.expectReleased();
}

test "V33 17B: hover stale-obs fix, acquireChatFocus cache purity, uniqueVisibleDocument iframe tolerance, resolveDocToken dead-tab eviction, and E_INVALIDARG split" {
    const provider = @import("uia_test_provider.zig");
    const uia_doc = @import("uia_chrome.zig");
    const sdk = win.sdk;
    const t = std.testing;
    const Node = provider.Node;

    var root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
    var addr: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &root, .id = provider.text("addressEditBox"), .value = provider.text("https://www.youtube.com/watch?v=ZigTest0001"), .editable = true, .focused = false };
    var doc_a: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var doc_b: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var outside_root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd + 16 };
    var outside_iframe: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &outside_root };
    var chat_box: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &doc_a, .class = provider.text("yt-live-chat-text-input-field-renderer") };
    var chat_input: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &chat_box, .id = provider.text("input"), .editable = true, .focused = false };
    var fail_focus_chat: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &chat_box, .id = provider.text("input"), .editable = true, .focused = false, .set_focus_hr = sdk.S_OK };
    provider.setCandidates(&root, &.{ &addr, &doc_a, &outside_iframe });

    var worker: Worker = .{ .client = provider.client() };
    const win_ref = putTestWindow(&worker.client, provider.windowWithDocumentWalker());
    win_ref.test_foreground = true;
    const vid: uia_core.Video = "ZigTest0001".*;
    provider.setCandidates(&root, &.{&addr});
    _ = try uia_chrome.readVideoObserved(&worker.client, win_ref, null, std.heap.c_allocator);
    provider.setCandidates(&root, &.{ &addr, &doc_a, &outside_iframe });
    defer {
        provider.state.compare_hr = sdk.S_OK;
        provider.setFocusObservations(null, null);
        worker.sessions.deinit();
        if (win_ref.address) |*cached| cached.deinit();
    }

    // 1. `uniqueVisibleDocumentDetailed` ignores `.outside_window` iframe while still rejecting two in-window documents as `.ambiguous`.
    {
        var obs: uia_chrome.RequestObservation = .{};
        defer obs.deinit();
        provider.setFocusObservations(null, null);
        var res = try uia_doc.resolveForegroundDocument(&worker.client, win_ref, &obs, .{});
        defer if (res == .document) res.document.deinit();
        try t.expect(res == .document);
        try t.expectEqual(&doc_a.element, res.document.get().?);

        provider.setCandidates(&root, &.{ &addr, &doc_a, &doc_b });
        var obs2: uia_chrome.RequestObservation = .{};
        defer obs2.deinit();
        var res2 = try uia_doc.resolveForegroundDocument(&worker.client, win_ref, &obs2, .{});
        defer if (res2 == .document) res2.document.deinit();
        try t.expect(res2 == .changed);
        provider.setCandidates(&root, &.{ &addr, &doc_a });
    }

    // 2. `reaction_ops.hover`: after `findLauncherIn` fails on `doc_a`, a tab switch to `doc_b` MUST return `.changed`
    //    (fresh recheck), never `.unsupported` from a stale `obs` cached before `findLauncherIn`.
    {
        var obs: uia_chrome.RequestObservation = .{};
        defer obs.deinit();
        obs.setFocusedDoc(.{ .in_document = win.ComPtr(win.Element).initRetained(&doc_a.element) });
        obs.recordExpectedMatch(&doc_a.element, &doc_a.element);
        provider.setCandidates(&doc_a, &.{});
        provider.setFocusObservations(&doc_b, &doc_b);
        var reply: Reply = .{};
        try testHover(&worker, win_ref, vid, &doc_a.element, &obs, &reply);
        try t.expectEqual(framing.State.changed, reply.state);
    }

    // 3. `acquireChatFocus` does NOT pollute `chat_input` when focus does not settle (`focus_failed`).
    {
        const tok = worker.sessions.insertPageSession(win_ref.hwnd, &doc_a.element, vid);
        provider.setCandidates(&root, &.{&fail_focus_chat});
        provider.setFocusObservations(null, null);
        var reply: Reply = .{};
        var obs: uia_chrome.RequestObservation = .{};
        defer obs.deinit();
        try testMoveFocus(&worker, t.allocator, win_ref, vid, &doc_a.element, tok, &obs, &reply);
        try t.expectEqual(framing.State.focus_failed, reply.state);
        try t.expect(worker.sessions.cachedChat(provider.hwnd, tok, vid) == null);
        provider.setCandidates(&root, &.{ &addr, &doc_a });
    }

    // 4. `resolveDocToken` evicts closed-tab `PageSession` returning `ElementNotAvailable` and propagates `AutomationDisconnected`.
    {
        var dead_doc: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
        const dead_tok = worker.sessions.insertPageSession(win_ref.hwnd, &dead_doc.element, vid);
        worker.sessions.storeInput(provider.hwnd, dead_tok, vid, &chat_input.element, .chat);
        provider.state.compare_hr = sdk.UIA_E_ELEMENTNOTAVAILABLE;
        try t.expect((try worker.sessions.resolveDocToken(&worker.client, provider.hwnd, &doc_b.element, vid)) == null);
        try t.expectEqual(@as(usize, 0), worker.sessions.len());
        try t.expect(worker.sessions.cachedChat(provider.hwnd, dead_tok, vid) == null);

        _ = worker.sessions.insertPageSession(win_ref.hwnd, &doc_a.element, vid);
        provider.state.compare_hr = sdk.RPC_E_DISCONNECTED;
        try t.expectError(error.AutomationDisconnected, worker.sessions.resolveDocToken(&worker.client, provider.hwnd, &doc_b.element, vid));
        provider.state.compare_hr = sdk.S_OK;
    }

    // 5. `win.checkCached(E_INVALIDARG)` returns dedicated `error.CachePropertyNotRequested`,
    //    while `win.check(E_INVALIDARG)` maps non-cache argument errors to `error.InvalidAutomationArg`.
    try t.expectError(error.CachePropertyNotRequested, win.checkCached(sdk.E_INVALIDARG));
    try t.expectError(error.InvalidAutomationArg, win.check(sdk.E_INVALIDARG));
    try t.expectError(error.AutomationUnavailable, win.check(sdk.E_FAIL));
}

test "V39 23B regressions: stale input_cache eviction, transient focus retry, WaitBudget pipe disconnect, encodeReply page preservation, reactions zero COM retention, deep launcher, fullscreen no-fallback, editable child cache hit" {
    const t = std.testing;
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;
    const Node = provider.Node;

    var root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
    var addr: Node = .{
        .kind = sdk.UIA_EditControlTypeId,
        .parent = &root,
        .name = provider.text("Address and search bar"),
        .editable = true,
        .focused = false,
        .value = provider.text("https://www.youtube.com/watch?v=ZigTest0001"),
    };
    var doc: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var chat_box: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &doc, .class = provider.text("yt-live-chat-text-input-field-renderer") };
    var stale_chat: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &chat_box, .id = provider.text("input"), .editable = true, .focused = true };
    var fresh_chat: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &chat_box, .id = provider.text("input"), .editable = true, .focused = true };
    var child_span: Node = .{ .kind = sdk.UIA_TextControlTypeId, .parent = &fresh_chat, .editable = false, .focused = true };
    const vid: uia_core.Video = "ZigTest0001".*;

    // 1. Stale cached input element returns `.stale` from `sameOrStale`, evicts cache, falls back to `inspectInput`,
    //    succeeds in the same request, and replaces `input_cache` with `fresh_chat`.
    {
        provider.resetCounts();
        defer provider.resetCounts();
        var worker: Worker = .{ .client = provider.client() };
        defer worker.deinit();
        var win_val = provider.windowWithDocumentWalker();
        win_val.test_foreground = true;
        win_val.address = .{ .element = win.ComPtr(win.Element).initRetained(&addr.element), .check_descendant_focus = false };
        defer win_val.deinit();

        const page_tok = worker.sessions.insertPageSession(win_val.hwnd, &doc.element, vid);
        worker.sessions.storeInput(provider.hwnd, page_tok, vid, &stale_chat.element, .chat);
        provider.state.compare_stale_element = &stale_chat.element;
        provider.setFocusObservations(&fresh_chat, &fresh_chat);
        defer provider.setFocusObservations(null, null);

        var obs: uia_chrome.RequestObservation = .{ .prefer_full_focused = true };
        defer obs.deinit();
        var reply: Reply = .{};
        const ctx: Worker.RequestContext = .{
            .window = &win_val,
            .video = vid,
            .page = .{ .document = &doc.element, .token = page_tok, .token_resolved = true, .saved_video = vid },
            .fg_loss_state = .wrong_input,
            .obs = &obs,
            .scratch = t.allocator,
        };
        const kind = try input_ops.verifyContext(.{
            .client = &worker.client,
            .sessions = &worker.sessions,
        }, ctx, null, true, null, &reply);
        try t.expectEqual(@as(?domain.youtube.InputKind, .chat), kind);
        try t.expectEqual(framing.State.ok, reply.state);
        try t.expectEqual(&fresh_chat.element, worker.sessions.cachedChat(provider.hwnd, page_tok, vid).?);
        try t.expectEqual(@as(usize, 0), stale_chat.refs);

        // 2. Contenteditable child span inside `fresh_chat` hits the fast parent-ascent cache path
        //    and returns normalized `fresh_chat` without full 45-level walk.
        provider.state.compare_stale_element = null;
        provider.setFocusObservations(&child_span, &child_span);
        var child_obs: uia_chrome.RequestObservation = .{ .prefer_full_focused = true };
        defer child_obs.deinit();
        const cached = worker.sessions.cachedInput(provider.hwnd, page_tok, vid, .chat);
        var child_res = try uia_input.focusedInputObserved(&worker.client, &win_val, null, cached, &doc.element, &child_obs, .{}, t.allocator, null);
        switch (child_res) {
            .matched => |*found| {
                defer found.deinit();
                try t.expectEqual(domain.youtube.InputKind.chat, found.kind);
                try t.expectEqual(&fresh_chat.element, found.element.get().?);
            },
            else => return error.TestUnexpectedResult,
        }
    }

    // 3. resolveForegroundDocumentDetailed absorbs transient ElementNotAvailable and retries within budget.
    {
        provider.resetCounts();
        defer provider.resetCounts();
        var client = provider.client();
        var window = provider.windowWithDocumentWalker();
        window.test_foreground = true;
        defer window.deinit();
        provider.setCandidates(&root, &.{&doc});
        provider.setFocusObservations(&fresh_chat, &fresh_chat);
        defer provider.setFocusObservations(null, null);
        provider.state.focus_first_hr = sdk.UIA_E_ELEMENTNOTAVAILABLE;
        var obs: uia_chrome.RequestObservation = .{ .prefer_full_focused = true };
        defer obs.deinit();
        var res = try uia_chrome.findDocumentObservedBudgeted(&client, &window, .focused_only, &obs, .{ .max_wait_ms = 80, .poll_ms = 2 });
        try t.expect(res.polled);
        switch (res.result) {
            .document => |*owned_doc| {
                defer owned_doc.deinit();
                try t.expectEqual(&doc.element, owned_doc.get().?);
            },
            else => return error.TestUnexpectedResult,
        }
    }

    // 4. reactions.captureWithResources with 500 candidates releases ALL 500 COM proxies on failure.
    {
        provider.resetCounts();
        defer provider.resetCounts();
        var client = provider.client();
        var window = provider.windowWithDocumentWalker();
        window.test_foreground = true;
        defer window.deinit();
        const cap_nodes = try t.allocator.alloc(Node, 500);
        defer t.allocator.free(cap_nodes);
        const cap_ptrs = try t.allocator.alloc(*Node, 500);
        defer t.allocator.free(cap_ptrs);
        for (cap_nodes, 0..) |*node, i| {
            node.* = .{
                .kind = sdk.UIA_ButtonControlTypeId,
                .parent = &doc,
                .name = if (i == 498) provider.text("Heart") else if (i == 499) provider.text("Smile") else provider.text("Other"),
                .bounds = .{ .left = 10, .top = @intCast(i * 10), .right = 40, .bottom = @intCast(i * 10 + 10) },
            };
            cap_ptrs[i] = node;
        }
        provider.state.element_from_point_node = &doc;
        provider.setCandidates(&doc, cap_ptrs);
        const cap_cond = try client.conditionFor(.reaction_capture);
        const cap_cache = try client.cacheFor(.reaction);
        const cap = try reactions_mod.captureWithResources(t.allocator, &client, cap_cond, cap_cache, &window, .{ .x = 20, .y = 20 }, &doc.element, .{});
        try t.expect(cap == null);
        for (cap_nodes) |node| try node.expectReleased();
    }

    // 7. launcherWithCache on >44-depth DOM succeeds after switchWalker resets depth = 0.
    {
        provider.resetCounts();
        defer provider.resetCounts();
        var client = provider.client();
        var window = provider.windowWithDocumentWalker();
        window.test_foreground = true;
        defer window.deinit();
        var chain: [48]Node = undefined;
        for (&chain, 0..) |*node, i| {
            node.* = .{
                .kind = sdk.UIA_GroupControlTypeId,
                .parent = if (i == 0) &doc else &chain[i - 1],
                .class = if (i == 40) provider.text("yt-live-chat-renderer") else &.{},
            };
        }
        var deep_btn: Node = .{
            .kind = sdk.UIA_ButtonControlTypeId,
            .parent = &chain[47],
            .name = provider.text("リアクションを表示"),
        };
        provider.setCandidates(&root, &.{&deep_btn});
        var found_launcher = try reactions_mod.findLauncherInAllocWithToken(&client, &window, null, .{}, t.allocator);
        try t.expectEqual(&deep_btn.element, found_launcher.get().?);
        found_launcher.deinit();
        try deep_btn.expectReleased();
    }

    // 8. Fullscreen browser window with no address bar exhausts chrome BFS and skips TreeScope_Descendants fallback.
    {
        provider.resetCounts();
        defer provider.resetCounts();
        var fs_root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
        var fs_doc: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &fs_root };
        var fs_toolbar: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &fs_root };
        var fs_btn: Node = .{ .kind = sdk.UIA_ButtonControlTypeId, .parent = &fs_toolbar };
        const tb_children = [_]*Node{&fs_btn};
        const fs_children = [_]*Node{ &fs_toolbar, &fs_doc };
        fs_toolbar.children = &tb_children;
        fs_root.children = &fs_children;
        provider.setCandidates(&fs_root, &.{&addr});
        var client = provider.client();
        var window = provider.windowWithDocumentWalker();
        window.test_foreground = true;
        defer window.deinit();
        const vid_ctx = try uia_chrome.readVideoContext(&client, &window, null, t.allocator);
        try t.expect(vid_ctx == null);
        try t.expect(provider.state.children_find_calls >= 2);
        try t.expectEqual(@as(usize, 0), provider.state.descendants_find_calls);
    }

    for ([_]*Node{ &root, &addr, &doc, &chat_box, &stale_chat, &fresh_chat, &child_span }) |node|
        try node.expectReleased();
}

test "documentOfDetailed uses document_walker to skip intermediate nodes and distinguish window membership" {
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;
    const Node = provider.Node;
    var root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
    var outer_doc: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var dom_a: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &outer_doc };
    var dom_b: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &dom_a };
    var inner_doc: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &dom_b };
    var chat_a: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &inner_doc };
    var chat_b: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &chat_a };
    var leaf_button: Node = .{ .kind = sdk.UIA_ButtonControlTypeId, .parent = &chat_b };
    var toolbar_group: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &root };
    var toolbar_button: Node = .{ .kind = sdk.UIA_ButtonControlTypeId, .parent = &toolbar_group };
    var foreign_root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd + 1 };
    var foreign_doc: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &foreign_root };
    var foreign_leaf: Node = .{ .kind = sdk.UIA_ButtonControlTypeId, .parent = &foreign_doc };

    var client = provider.client();
    var window = provider.windowWithDocumentWalker();

    const nested = try uia_chrome.documentOfDetailed(&client, &window, &leaf_button.element, .{});
    switch (nested) {
        .document => |doc| {
            var owned = doc;
            defer owned.deinit();
            try std.testing.expectEqual(&outer_doc.element, owned.get().?);
        },
        else => return error.ExpectedOuterDocument,
    }
    try std.testing.expectEqual(@as(usize, 3), provider.state.document_walker_steps);

    provider.state.document_walker_steps = 0;
    try std.testing.expectEqual(uia_chrome.DocumentLookupResult.in_window_no_document, try uia_chrome.documentOfDetailed(&client, &window, &toolbar_button.element, .{}));
    try std.testing.expectEqual(@as(usize, 1), provider.state.document_walker_steps);

    provider.state.document_walker_steps = 0;
    try std.testing.expectEqual(uia_chrome.DocumentLookupResult.outside_window, try uia_chrome.documentOfDetailed(&client, &window, &foreign_leaf.element, .{}));

    for ([_]*Node{
        &root,          &outer_doc,     &dom_a,         &dom_b,
        &inner_doc,     &chat_a,        &chat_b,        &leaf_button,
        &toolbar_group, &toolbar_button, &foreign_root, &foreign_doc,
        &foreign_leaf,
    }) |node| try node.expectReleased();
}

test "focusedInputObserved uses document_walker for direct and ancestor-classified inputs" {
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;
    const Node = provider.Node;
    var root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
    var outer_doc: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var dom_a: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &outer_doc };
    var dom_b: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &dom_a };
    var inner_doc: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &dom_b };
    var chat_wrap_a: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &inner_doc };
    var chat_wrap_b: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &chat_wrap_a };
    var chat_group: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &chat_wrap_b, .class = provider.text("yt-live-chat-text-input-field-renderer") };
    var direct_input: Node = .{
        .kind = sdk.UIA_EditControlTypeId,
        .parent = &chat_group,
        .name = provider.text("チャット…"),
        .editable = true,
    };
    var ancestor_input: Node = .{
        .kind = sdk.UIA_EditControlTypeId,
        .parent = &chat_group,
        .id = provider.text("input"),
        .editable = true,
    };

    var client = provider.client();
    var window = provider.windowWithDocumentWalker();

    {
        provider.setFocusObservations(&direct_input, &direct_input);
        provider.state.document_walker_steps = 0;
        var direct = try uia_input.focusedInputObserved(&client, &window, null, null, &outer_doc.element, null, .{}, std.testing.allocator, null);
        defer switch (direct) {
            .matched => |*m| m.deinit(),
            else => {},
        };
        try std.testing.expect(direct == .matched);
        try std.testing.expectEqual(domain.youtube.InputKind.chat, direct.matched.kind);
        try std.testing.expectEqual(@as(usize, 3), provider.state.document_walker_steps);

        provider.setFocusObservations(&ancestor_input, &ancestor_input);
        provider.state.document_walker_steps = 0;
        var ancestor = try uia_input.focusedInputObserved(&client, &window, null, null, &outer_doc.element, null, .{}, std.testing.allocator, null);
        defer switch (ancestor) {
            .matched => |*m| m.deinit(),
            else => {},
        };
        try std.testing.expect(ancestor == .matched);
        try std.testing.expectEqual(domain.youtube.InputKind.chat, ancestor.matched.kind);
        try std.testing.expectEqual(@as(usize, 3), provider.state.document_walker_steps);

        // Document focused at depth 0 stops immediately without ascending into browser chrome.
        var doc_walk = try uia_core.AncestorWalker.initHostBounded(&client, &window, .input, &outer_doc.element, 4, .{});
        defer doc_walk.deinit();
        try std.testing.expectEqual(&outer_doc.element, doc_walk.node().?);
        try doc_walk.advance();
        try std.testing.expectEqual(@as(?*win.Element, null), doc_walk.node());

        // Rejected search field nested under a cached chat host fails closed immediately.
        var nested_search: Node = .{
            .kind = sdk.UIA_EditControlTypeId,
            .parent = &direct_input,
            .id = provider.text("search"),
            .editable = true,
        };
        provider.setFocusObservations(&nested_search, &nested_search);
        var rejected_res = try uia_input.focusedInputObserved(
            &client,
            &window,
            null,
            .{ .element = &direct_input.element, .kind = .chat },
            &outer_doc.element,
            null,
            .{},
            std.testing.allocator,
            null,
        );
        defer switch (rejected_res) {
            .matched => |*m| m.deinit(),
            else => {},
        };
        try std.testing.expectEqual(uia_input.FocusedInputResult.wrong_input, rejected_res);
        try nested_search.expectReleased();
    }
    for ([_]*Node{ &root, &outer_doc, &dom_a, &dom_b, &inner_doc, &chat_wrap_a, &chat_wrap_b, &chat_group, &direct_input, &ancestor_input }) |node|
        try node.expectReleased();
}
