//! Unit and mock-UIA integration tests for the Worker layer.
const std = @import("std");
const domain = @import("domain");
const framing = @import("worker_frame");
const resolution = @import("resolve_deadline");
const ipc = @import("input_channel");
const main = @import("main.zig");
const metadata = @import("metadata.zig");
const pages = @import("pages.zig");
const session = @import("session.zig");
const uia = @import("uia.zig");
const win = @import("windows.zig");

const Worker = main.Worker;
const Mode = main.Mode;
const Request = main.Request;
const Reply = main.Reply;
const PageProof = session.PageProof;
const Handle = win.sdk.HANDLE;

test "production frames preserve identifiers and the expected video" {
    try std.testing.expect(main.validPipeName("youtube-helper-{A8CEE5B6-7D53-47B6-A981-1A8844CC2489}"));
    try std.testing.expect(!main.validPipeName("other\\pipe"));
    var req_buf: framing.Buffer = undefined;
    const raw = try (framing.TypedRequest{ .verify_input = .{ .hwnd = 1234, .video = "Abc-def_012" } }).format(&req_buf, 2);
    const req = try main.parseRequest(raw[framing.header_bytes..]);
    try std.testing.expectEqual(@as(usize, 1234), req.hwnd);
    try std.testing.expectEqual(@as(u64, 2), req.seq_num);
    try std.testing.expectEqual(Mode.verify_input, req.mode);
    try std.testing.expectEqualStrings("Abc-def_012", req.video);
    try std.testing.expectEqualStrings("", req.page);
    try std.testing.expectError(error.InvalidWorkerFrame, main.parseRequest("Seq=1\nWindow=+12\n"));
}

test "page proofs appear only in opted-in frames and a fresh worker rejects old proofs" {
    const proof = "0123456789abcdef0123456789abcdef";
    var req_buf: framing.Buffer = undefined;
    const bind_raw = try (framing.TypedRequest{ .browser_context = .{ .hwnd = 1234, .page = "bind" } }).format(&req_buf, 1);
    const bind = try main.parseRequest(bind_raw[framing.header_bytes..]);
    try std.testing.expectEqualStrings("bind", bind.page);
    var buffer: framing.Buffer = undefined;
    const framed = try main.serializeReply(&buffer, bind, &.{ .state = .ok, .video = "ZigTest0001".*, .page = proof.* });
    const parsed_reply = try framing.ParsedReply.parseStrict(framed[framing.header_bytes..]);
    try std.testing.expectEqualStrings(proof, parsed_reply.page_token);
    const sub_raw = try (framing.TypedRequest{ .verify_input = .{ .hwnd = 1234, .video = "ZigTest0001", .page = proof } }).format(&req_buf, 2);
    const subsequent = try main.parseRequest(sub_raw[framing.header_bytes..]);
    try std.testing.expectEqualStrings(proof, subsequent.page);
    var fresh: Worker = .{ .client = undefined };
    var refused: Reply = .{};
    try fresh.execute(std.testing.allocator, subsequent, &refused);
    try std.testing.expectEqual(framing.State.changed, refused.state);
    try std.testing.expectEqual(@as(?[32]u8, null), refused.page);
}

test "only a new browser context proof can inspect a background document" {
    var req_buf: framing.Buffer = undefined;
    const bind_raw = try (framing.TypedRequest{ .browser_context = .{ .hwnd = 1234, .page = "bind" } }).format(&req_buf, 1);
    const bind = try main.parseRequest(bind_raw[framing.header_bytes..]);
    try std.testing.expectEqual(@as(?uia.DocumentLookup, .browser_context), main.documentBinding(bind));
    const res_raw = try (framing.TypedRequest{ .resolve = .{ .hwnd = 1234, .page = "bind", .deadline = 12345 } }).format(&req_buf, 1);
    const resolve = try main.parseRequest(res_raw[framing.header_bytes..]);
    try std.testing.expectEqual(@as(?u64, 12345), resolve.resolve_deadline);
    try std.testing.expectEqual(@as(?uia.DocumentLookup, .foreground), main.documentBinding(resolve));
    const legacy: Request = .{ .mode = .browser_context, .hwnd = 1234 };
    try std.testing.expect(main.documentBinding(legacy) == null);
    const saved: Request = .{ .mode = .browser_context, .hwnd = 1234, .page = "0123456789abcdef0123456789abcdef" };
    try std.testing.expect(main.documentBinding(saved) == null);
    for ([_]Mode{ .resolve, .chat_focus, .reactions_show, .chat_focus_and_clear }) |mode| {
        const req: Request = .{ .mode = mode, .hwnd = 1234, .page = "bind" };
        try std.testing.expectEqual(@as(?uia.DocumentLookup, .foreground), main.documentBinding(req));
    }
    for ([_]Mode{ .verify_and_insert, .verify_and_enter }) |mode| {
        const req: Request = .{ .mode = mode, .hwnd = 1234, .page = "bind" };
        try std.testing.expectEqual(@as(?uia.DocumentLookup, .focused_only), main.documentBinding(req));
    }
    for ([_]Mode{ .reaction_capture, .reaction_check, .reaction_send, .verify_input, .verify_chat, .chat_enter, .chat_clear, .input_insert }) |mode| {
        const req: Request = .{ .mode = mode, .hwnd = 1234, .page = "bind" };
        try std.testing.expect(main.documentBinding(req) == null);
    }
}

test "all scoped reaction modes reject missing page proof before accessibility lookup" {
    var fresh: Worker = .{ .client = undefined };
    for ([_]Mode{ .reaction_capture, .reaction_check, .reaction_send }) |mode| {
        for ([_][]const u8{ "bind", "0123456789abcdef0123456789abcdef" }) |token| {
            var refused: Reply = .{};
            try fresh.execute(std.testing.allocator, .{ .mode = mode, .hwnd = 1234, .video = "ZigTest0001", .page = token }, &refused);
            try std.testing.expectEqual(framing.State.changed, refused.state);
            try std.testing.expectEqual(@as(?[32]u8, null), refused.page);
        }
    }
}

test "action request fields and framed replies cannot insert another field" {
    var req_buf: framing.Buffer = undefined;
    const raw = try (framing.TypedRequest{ .reaction_capture = .{
        .hwnd = 4294967400,
        .video = "ZigTest0001",
        .page = "0123456789abcdef0123456789abcdef",
        .x = -12,
        .y = 25,
    } }).format(&req_buf, 98);
    const request = try main.parseRequest(raw[framing.header_bytes..]);
    try std.testing.expectEqual(Mode.reaction_capture, request.mode);
    try std.testing.expectEqual(@as(usize, 4294967400), request.hwnd);
    try std.testing.expectEqual(@as(?i32, -12), request.x_num);
    try std.testing.expectEqual(@as(?i32, 25), request.y_num);
    var buffer: framing.Buffer = undefined;
    const framed = try main.serializeReply(&buffer, request, &.{
        .state = .unknown,
        .video = "ZigTest0001".*,
        .detail = "一回の呼出\r\nState=operated",
    });
    const body = framed[framing.header_bytes..];
    try std.testing.expectEqual(body.len, try main.frameSize(buffer[0..4]));
    const parsed = try framing.ParsedReply.parseStrict(body);
    try std.testing.expectEqual(@as(u64, 98), parsed.seq_num);
    try std.testing.expectEqual(@as(usize, 4294967400), parsed.window_num);
    try std.testing.expectEqual(framing.State.unknown, parsed.stateEnum());
    try std.testing.expectEqualStrings("一回の呼出  State=operated", parsed.detail);
    const zero = [4]u8{ 0, 0, 0, 0 };
    const oversized = [4]u8{ 1, 0x80, 0, 0 };
    const limit = [4]u8{ 0, 0x80, 0, 0 };
    try std.testing.expectError(error.InvalidFrame, main.frameSize(&zero));
    try std.testing.expectError(error.InvalidFrame, main.frameSize(&oversized));
    try std.testing.expectEqual(@as(usize, framing.max_body_bytes), try main.frameSize(&limit));
}

test "oversized worker replies keep an issued operation outcome" {
    const large = [_]u8{'x'} ** framing.max_body_bytes;
    var buffer: framing.Buffer = undefined;
    var req_buf: framing.Buffer = undefined;
    const bin_frame = try (framing.TypedRequest{ .reaction_send = .{
        .hwnd = 42,
        .video = "ZigTest0001",
        .page = "0123456789abcdef0123456789abcdef",
        .reaction = 3,
    } }).format(&req_buf, 7);
    const bin_req = try main.parseRequest(bin_frame[framing.header_bytes..]);
    const bin_bytes = try main.encodeReply(&buffer, bin_req, .{
        .state = .operated,
        .video = "ZigTest0001".*,
        .author = &large,
    });
    try std.testing.expectEqual(bin_bytes.len - framing.header_bytes, try main.frameSize(buffer[0..framing.header_bytes]));
    const parsed_bin = try framing.ParsedReply.parseStrict(bin_bytes[framing.header_bytes..]);
    try std.testing.expectEqual(@as(u64, 7), parsed_bin.seq_num);
    try std.testing.expectEqual(@as(usize, 42), parsed_bin.window_num);
    try std.testing.expectEqual(framing.State.operated, parsed_bin.stateEnum());
    try std.testing.expectEqualStrings("ReplyTooLarge", parsed_bin.detail);
}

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
    var obs: uia.RequestObservation = .{};
    defer obs.deinit();
    try worker.moveFocus(std.testing.allocator, &window, "ZigTest0001".*, null, null, &obs, &reply);
    try std.testing.expectEqual(framing.State.chat_missing, reply.state);
    for (rejected) |invalid| {
        for ([_][2]*Node{ .{ invalid, &valid }, .{ &valid, invalid } }) |order| {
            provider.setCandidates(&root, &order);
            var found = try pages.findChat(&worker.client, &window);
            try std.testing.expect(found == .target);
            defer found.target.deinit();
            try std.testing.expectEqual(&valid.element, found.target.get().?);
            try std.testing.expectEqual(@as(usize, 2), provider.candidate_reads);
        }
        try std.testing.expectEqual(@as(usize, 0), invalid.focus_calls);
        try invalid.expectReleased();
    }
    const ambiguous = [_]*Node{ &valid, &broken, &duplicate, &comment_field };
    provider.setCandidates(&root, &ambiguous);
    var obs2: uia.RequestObservation = .{};
    defer obs2.deinit();
    try worker.moveFocus(std.testing.allocator, &window, "ZigTest0001".*, null, null, &obs2, &reply);
    try std.testing.expectEqual(framing.State.chat_ambiguous, reply.state);
    try std.testing.expectEqual(@as(usize, 3), provider.candidate_reads);
    try std.testing.expect(worker.focus == null);
    for ([_]*Node{ &valid, &duplicate, &broken, &chat, &comment, &document, &root }) |node| {
        try std.testing.expectEqual(@as(usize, 0), node.focus_calls);
        try node.expectReleased();
    }
}

test "focused input publishes only the verified element and rejects failed ancestry" {
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;
    const Node = provider.Node;
    var document: Node = .{ .kind = sdk.UIA_DocumentControlTypeId };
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
        fn run(c: *uia.Client, w: *uia.Window) !?uia.Client.FocusedInput {
            return switch (try c.focusedInputScoped(w, null, null)) {
                .matched => |found| blk: {
                    var owned = found;
                    if (try c.stillFocused(w, owned.element.get().?)) break :blk owned;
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

test "resolve drops the old channel when the video changes during metadata fetch" {
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;
    const t = std.testing;
    const Fixture = struct {
        threadlocal var address: *provider.Node = undefined;
        threadlocal var first_requests: usize = 0;
        const first_video = "ZigTest0001";
        const second_video = "ZigTest0002";
        const first_url = "https://www.youtube.com/watch?v=" ++ first_video;
        const second_url = "https://www.youtube.com/watch?v=" ++ second_video;

        fn fetch(allocator: std.mem.Allocator, video: uia.Video, _: u64) !metadata.Metadata {
            const first = std.mem.eql(u8, &video, first_video);
            if (!first and !std.mem.eql(u8, &video, second_video)) return error.UnexpectedVideo;
            if (first) {
                first_requests += 1;
                if (first_requests == 1) address.value = provider.text(second_url);
            }
            const author = try allocator.dupe(u8, if (first) "First" else "Second");
            errdefer allocator.free(author);
            return .{
                .author = author,
                .channel = try allocator.dupe(u8, if (first) "/@first" else "/@second"),
            };
        }
    };
    var root: provider.Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
    var address: provider.Node = .{
        .kind = sdk.UIA_EditControlTypeId,
        .id = provider.text("addressEditBox"),
        .value = provider.text(Fixture.first_url),
        .parent = &root,
        .editable = true,
        .focused = false,
    };
    Fixture.first_requests = 0;
    Fixture.address = &address;
    provider.setCandidates(&root, &.{&address});
    var worker: Worker = .{ .client = provider.client(), .cache = .{ .allocator = t.allocator, .fetch = Fixture.fetch } };
    worker.client.windows.items[0] = provider.window();
    worker.client.windows.len = 1;
    defer worker.cache.deinit();
    defer if (worker.client.windows.items[0].address) |*cached| cached.deinit();

    const req: Request = .{
        .mode = .resolve,
        .hwnd = provider.hwnd,
        .resolve_deadline = resolution.now() + resolution.total_ms,
    };
    var obsolete: Reply = .{};
    try worker.execute(t.allocator, req, &obsolete);
    try t.expectEqual(framing.State.changed, obsolete.state);
    try t.expectEqualStrings("", obsolete.author);
    try t.expectEqualStrings("", obsolete.channel);
    try t.expectEqual(@as(usize, 0), worker.cache.entries.count());

    var current: Reply = .{};
    try worker.execute(t.allocator, req, &current);
    try t.expectEqual(framing.State.ok, current.state);
    try t.expectEqualStrings(Fixture.second_video, &current.video.?);
    try t.expectEqualStrings("/@second", current.channel);

    address.value = provider.text(Fixture.first_url);
    var retried: Reply = .{};
    try worker.execute(t.allocator, req, &retried);
    try t.expectEqual(framing.State.ok, retried.state);
    try t.expectEqualStrings("/@first", retried.channel);
    try t.expectEqual(@as(usize, 2), Fixture.first_requests);
}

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
    const first = (try client.readVideoContext(&window)).?;
    try std.testing.expectEqualStrings("ZigTest0001", &first.id);
    try std.testing.expect(first.page == .watch);
    try std.testing.expectEqual(@as(usize, 0), decoy.value_reads);
    try std.testing.expectEqual(@as(usize, 2), provider.candidate_reads);

    child.focused = true;
    try std.testing.expect(try client.readVideoContext(&window) == null);
    try std.testing.expectEqual(@as(usize, 1), address.value_reads);
    child.focused = false;
    address.focused = true;
    try std.testing.expect(try client.readVideoContext(&window) == null);
    try std.testing.expectEqual(@as(usize, 1), address.value_reads);
    address.focused = false;
    address.value = provider.text("https://www.youtube.com/live_chat?v=ZigTest0002&is_popout=1");
    const navigated = (try client.readVideoContext(&window)).?;
    try std.testing.expectEqualStrings("ZigTest0002", &navigated.id);
    try std.testing.expect(navigated.page == .popout);
    address.value = provider.text("https://example.test/");
    try std.testing.expect(try client.readVideoContext(&window) == null);
    try std.testing.expectEqual(@as(usize, 2), provider.candidate_reads);
    try std.testing.expectEqual(@as(usize, 0), replacement.value_reads);

    address.foreign = true;
    provider.setCandidates(&root, candidates[2..]);
    const recovered = (try client.readVideoContext(&window)).?;
    try std.testing.expectEqualStrings("ZigTest0004", &recovered.id);
    try std.testing.expectEqual(@as(usize, 3), address.value_reads);
    replacement.offscreen = true;
    provider.setCandidates(&root, &.{});
    try std.testing.expect(try client.readVideoContext(&window) == null);
    try std.testing.expectEqual(@as(usize, 1), replacement.value_reads);
    for ([_]*Node{ &root, &document, &child, &address, &decoy, &replacement }) |node|
        try node.expectReleased();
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
        var target = try pages.findLauncher(&worker.client, &window);
        defer target.deinit();
        try std.testing.expectEqual(&example.expected.element, target.get() orelse return error.ExpectedLauncher);
    }
    for ([_][]const *Node{ &.{&broken}, &.{ &collapsed, &other_collapsed, &panel, &labelled }, &.{ &panel, &other_panel, &labelled } }) |order| {
        provider.setCandidates(&root, order);
        var reply: Reply = .{};
        var obs: uia.RequestObservation = .{};
        defer obs.deinit();
        try worker.hover(&window, "ZigTest0001".*, null, &obs, &reply);
        try std.testing.expectEqual(framing.State.unsupported, reply.state);
    }
    // Non-foreground window during missing launcher reports .wrong_window rather than .unsupported.
    window.test_foreground = false;
    provider.setCandidates(&root, &.{&broken});
    var bg_reply: Reply = .{};
    var bg_obs: uia.RequestObservation = .{};
    defer bg_obs.deinit();
    try worker.hover(&window, "ZigTest0001".*, null, &bg_obs, &bg_reply);
    try std.testing.expectEqual(framing.State.wrong_window, bg_reply.state);
    // A chat-looking subtree under browser chrome still needs a document.
    chat.parent = &root;
    provider.setCandidates(&root, &.{&labelled});
    var none = try pages.findLauncher(&worker.client, &window);
    defer none.deinit();
    try std.testing.expect(none.get() == null);
    for ([_]*Node{ &collapsed_parent, &chat, &document, &root }) |ancestor|
        try std.testing.expectEqual(@as(usize, 0), ancestor.leaf_reads);
    for ([_]*Node{ &labelled, &panel, &collapsed, &other_collapsed, &other_panel, &broken, &collapsed_parent, &chat, &document, &root }) |node| {
        try std.testing.expectEqual(@as(usize, 0), node.geometry_reads);
        try node.expectReleased();
    }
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
    const video: uia.Video = "ZigTest0001".*;
    const token: [32]u8 = @splat('a');
    var saved: PageProof = .{ .hwnd = provider.hwnd, .video = video, .token = token, .element = win.ComPtr(win.Element).initRetained(&outer_doc.element) };
    defer saved.deinit();

    provider.resetCounts();
    provider.setCandidates(&root, &.{&outer_doc});
    provider.setFocusObservations(&chat_input, &chat_input);
    var reply: Reply = .{};
    var obs1: uia.RequestObservation = .{};
    defer obs1.deinit();
    const ctx: Worker.RequestContext = .{
        .mode = .chat_focus,
        .req = .{ .mode = .chat_focus, .hwnd = provider.hwnd, .video = &video, .page = &token },
        .window = &window,
        .video = video,
        .binding = null,
        .existing = &saved,
        .page = &outer_doc.element,
        .page_token = token,
        .proof = null,
        .prepared_input = null,
        .committed_state = null,
        .obs = &obs1,
    };
    try std.testing.expect(try worker.validatePageContext(ctx, &reply));
    try std.testing.expectEqual(@as(usize, 0), provider.get_focused_calls);
    try std.testing.expectEqual(@as(usize, 1), provider.get_focused_cached_calls);
    try std.testing.expectEqual(@as(usize, 0), provider.compare_calls);

    // Transient null focus falls back to uniqueVisibleDocument without extra uncached GetFocusedElement calls.
    provider.resetCounts();
    provider.setCandidates(&root, &.{&outer_doc});
    provider.setFocusObservations(null, null);
    var fallback_reply: Reply = .{};
    var obs2: uia.RequestObservation = .{};
    defer obs2.deinit();
    var fallback_ctx = ctx;
    fallback_ctx.obs = &obs2;
    try std.testing.expect(try worker.validatePageContext(fallback_ctx, &fallback_reply));
    try std.testing.expectEqual(@as(usize, 0), provider.get_focused_calls);
    try std.testing.expectEqual(@as(usize, 1), provider.get_focused_cached_calls);
    try std.testing.expectEqual(@as(usize, 0), provider.compare_calls);
    try std.testing.expect(obs2.active_document_known);
    try std.testing.expectEqual(&outer_doc.element, obs2.active_document.get().?);
    try std.testing.expectEqual(@as(uia.RequestObservation.FocusedDocState, .no_document), obs2.focused_doc_state);
    try std.testing.expect(obs2.focused_document.get() == null);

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

    var read_pipe: Handle = null;
    var write_pipe: Handle = null;
    try t.expect(win.sdk.CreatePipe(&read_pipe, &write_pipe, null, 0) != 0);
    defer {
        _ = win.sdk.CloseHandle(read_pipe);
        _ = win.sdk.CloseHandle(write_pipe);
    }

    var worker: Worker = .{ .client = provider.client(), .input_pipe = read_pipe };
    worker.client.windows.items[0] = provider.windowWithDocumentWalker();
    worker.client.windows.items[0].test_foreground = true;
    worker.client.windows.len = 1;
    const video: uia.Video = "ZigTest0001".*;
    const token: [32]u8 = @splat('b');
    worker.sessions.page_proofs.items[0] = .{ .hwnd = provider.hwnd, .element = win.ComPtr(win.Element).initRetained(&page_a.element), .token = token, .video = video };
    worker.sessions.page_proofs.len = 1;
    defer {
        worker.sessions.deinit();
        if (worker.client.windows.items[0].address) |*cached| cached.deinit();
    }

    // 1. Missing/stale page proof is rejected with .changed before any UIA call.
    provider.resetCounts();
    var stale_reply: Reply = .{};
    try worker.execute(t.allocator, .{
        .mode = .verify_and_enter,
        .hwnd = provider.hwnd,
        .video = &video,
        .page = "cccccccccccccccccccccccccccccccc",
    }, &stale_reply);
    try t.expectEqual(framing.State.changed, stale_reply.state);
    try t.expectEqual(@as(usize, 0), provider.get_focused_cached_calls);

    // 2. Cancelled token aborts immediately with .cancelled before UIA verify.
    var cancelled = try ipc.Cancellation.create();
    defer cancelled.close();
    cancelled.cancel();
    provider.resetCounts();
    provider.setCandidates(&root, &.{&address});
    var cancel_reply: Reply = .{};
    try worker.execute(t.allocator, .{
        .mode = .verify_and_enter,
        .hwnd = provider.hwnd,
        .video = &video,
        .page = &token,
        .cancel_token = &cancelled.token,
    }, &cancel_reply);
    try t.expectEqual(framing.State.cancelled, cancel_reply.state);
    try t.expectEqual(@as(usize, 0), provider.get_focused_cached_calls);

    // 3. Search box is rejected on verify_and_insert with .wrong_input and bounded COM calls.
    var live_cancel = try ipc.Cancellation.create();
    defer live_cancel.close();
    var payload = try ipc.Payload.create(&live_cancel.token, "hello");
    defer payload.close();
    provider.resetCounts();
    provider.setCandidates(&root, &.{&address});
    provider.setFocusObservations(&search, &search);
    var search_reply: Reply = .{};
    try worker.execute(t.allocator, .{
        .mode = .verify_and_insert,
        .hwnd = provider.hwnd,
        .video = &video,
        .page = &token,
        .cancel_token = &live_cancel.token,
        .payload_bytes_num = 5,
    }, &search_reply);
    try t.expectEqual(framing.State.wrong_input, search_reply.state);
    try t.expectEqual(@as(usize, 0), provider.get_focused_calls);
    try t.expect(provider.get_focused_cached_calls <= 2);

    // 4. Comment box is rejected on verify_and_enter (chat-only).
    provider.resetCounts();
    provider.setCandidates(&root, &.{&address});
    provider.setFocusObservations(&comment, &comment);
    var comment_reply: Reply = .{};
    try worker.execute(t.allocator, .{
        .mode = .verify_and_enter,
        .hwnd = provider.hwnd,
        .video = &video,
        .page = &token,
        .cancel_token = &live_cancel.token,
    }, &comment_reply);
    try t.expectEqual(framing.State.wrong_input, comment_reply.state);
    try t.expectEqual(@as(usize, 0), provider.get_focused_calls);
    try t.expect(provider.get_focused_cached_calls <= 2);

    // 5. Same-video replacement tab (page_b != page_a) is rejected with .changed.
    provider.resetCounts();
    provider.setCandidates(&root, &.{&address});
    provider.setFocusObservations(&other_tab_chat, &other_tab_chat);
    var tab_reply: Reply = .{};
    try worker.execute(t.allocator, .{
        .mode = .verify_and_enter,
        .hwnd = provider.hwnd,
        .video = &video,
        .page = &token,
        .cancel_token = &live_cancel.token,
    }, &tab_reply);
    try t.expectEqual(framing.State.changed, tab_reply.state);
    try t.expectEqual(@as(usize, 0), provider.get_focused_calls);
    try t.expect(provider.get_focused_cached_calls <= 2);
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

    var read_pipe: Handle = null;
    var write_pipe: Handle = null;
    try t.expect(win.sdk.CreatePipe(&read_pipe, &write_pipe, null, 0) != 0);
    defer {
        _ = win.sdk.CloseHandle(read_pipe);
        _ = win.sdk.CloseHandle(write_pipe);
    }

    var worker: Worker = .{ .client = provider.client(), .input_pipe = read_pipe };
    worker.client.windows.items[0] = provider.windowWithDocumentWalker();
    worker.client.windows.items[0].test_foreground = true;
    worker.client.windows.len = 1;
    const video: uia.Video = "ZigTest0001".*;
    const token: [32]u8 = @splat('d');
    worker.sessions.page_proofs.items[0] = .{ .hwnd = provider.hwnd, .element = win.ComPtr(win.Element).initRetained(&document.element), .token = token, .video = video };
    worker.sessions.page_proofs.len = 1;
    // Prime address bar once so readVideo uses cached address element.
    provider.setCandidates(&root, &.{&address});
    _ = try worker.client.readVideo(&worker.client.windows.items[0]);
    defer {
        if (worker.focus) |*f| f.deinit();
        worker.sessions.deinit();
        if (worker.client.windows.items[0].address) |*cached| cached.deinit();
    }

    var req_arena = std.heap.ArenaAllocator.init(t.allocator);
    defer req_arena.deinit();
    const req_alloc = req_arena.allocator();

    // 1. Already-focused chat_focus skips DOM FindAllBuildCache and SetFocus entirely.
    provider.resetCounts();
    provider.setCandidates(&root, &.{});
    provider.setFocusObservations(&chat_input, &chat_input);
    var focus_reply: Reply = .{};
    var obs_a: uia.RequestObservation = .{};
    defer obs_a.deinit();
    try worker.moveFocus(req_alloc, &worker.client.windows.items[0], video, &document.element, token, &obs_a, &focus_reply);
    try t.expectEqual(framing.State.focused, focus_reply.state);
    try t.expectEqual(@as(usize, 0), chat_input.focus_calls);
    try t.expectEqual(@as(usize, 0), provider.candidate_reads);
    try t.expectEqual(@as(usize, 0), provider.get_focused_calls);
    try t.expect(provider.get_focused_cached_calls <= 2);

    // 2. Second already-focused chat_focus hits chat_cache with zero ancestor walk.
    if (worker.focus) |*f| {
        f.deinit();
        worker.focus = null;
    }
    provider.resetCounts();
    provider.setFocusObservations(&chat_input, &chat_input);
    var cached_focus_reply: Reply = .{};
    var obs_b: uia.RequestObservation = .{};
    defer obs_b.deinit();
    try worker.moveFocus(req_alloc, &worker.client.windows.items[0], video, &document.element, token, &obs_b, &cached_focus_reply);
    try t.expectEqual(framing.State.focused, cached_focus_reply.state);
    try t.expectEqual(@as(usize, 0), chat_input.focus_calls);
    try t.expectEqual(@as(usize, 0), provider.candidate_reads);
    try t.expect(provider.get_focused_cached_calls <= 2);

    // 2b. PageToken=bind chat_focus shares RequestObservation (0 uncached focus, <=2 cached focus) and binds chat_cache to the returned page token.
    worker.sessions.deinit();
    worker.sessions = .{};
    if (worker.focus) |*f| {
        f.deinit();
        worker.focus = null;
    }
    provider.resetCounts();
    provider.setFocusObservations(&chat_input, &chat_input);
    var bind_focus_reply: Reply = .{};
    try worker.execute(req_alloc, .{
        .mode = .chat_focus,
        .hwnd = provider.hwnd,
        .page = "bind",
    }, &bind_focus_reply);
    try t.expectEqual(framing.State.focused, bind_focus_reply.state);
    try t.expect(bind_focus_reply.page != null);
    try t.expectEqual(@as(usize, 0), provider.get_focused_calls);
    try t.expect(provider.get_focused_cached_calls <= 2);
    // The chat element cached during PageToken=bind must now be discoverable under the returned page token.
    try t.expectEqual(&chat_input.element, worker.sessions.cachedChat(provider.hwnd, bind_focus_reply.page, video).?);

    // Restore fixture token for cases 3 & 4.
    worker.sessions.deinit();
    worker.sessions = .{};
    worker.sessions.page_proofs.items[0] = .{ .hwnd = provider.hwnd, .element = win.ComPtr(win.Element).initRetained(&document.element), .token = token, .video = video };
    worker.sessions.page_proofs.len = 1;

    // 3. chat_focus_and_clear with missing chat fails closed as .chat_missing without touching focus or sending keys.
    var live_cancel = try ipc.Cancellation.create();
    defer live_cancel.close();
    provider.resetCounts();
    provider.setCandidates(&root, &.{&comment_input});
    provider.setFocusObservations(&comment_input, &comment_input);
    var missing_reply: Reply = .{};
    try worker.execute(t.allocator, .{
        .mode = .chat_focus_and_clear,
        .hwnd = provider.hwnd,
        .video = &video,
        .page = &token,
        .cancel_token = &live_cancel.token,
    }, &missing_reply);
    try t.expectEqual(framing.State.chat_missing, missing_reply.state);
    try t.expectEqual(@as(usize, 0), comment_input.focus_calls);
    try t.expectEqual(@as(usize, 0), provider.get_focused_calls);
    try t.expect(provider.get_focused_cached_calls <= 3);

    // 4. chat_focus_and_clear with cancelled token aborts immediately before any UIA focus/scan calls.
    var cancelled = try ipc.Cancellation.create();
    defer cancelled.close();
    cancelled.cancel();
    provider.resetCounts();
    var cancel_reply: Reply = .{};
    try worker.execute(t.allocator, .{
        .mode = .chat_focus_and_clear,
        .hwnd = provider.hwnd,
        .video = &video,
        .page = &token,
        .cancel_token = &cancelled.token,
    }, &cancel_reply);
    try t.expectEqual(framing.State.cancelled, cancel_reply.state);
    try t.expectEqual(@as(usize, 0), provider.candidate_reads);
    try t.expectEqual(@as(usize, 0), provider.get_focused_cached_calls);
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
    try worker.registry.configure(
        \\{"version":1,"profiles":[{"browser":"brave","tokens":[
        \\{"name":"Heart","id":"","class":"btn","type":50000},
        \\{"name":"Smile","id":"","class":"btn","type":50000},
        \\{"name":"Party","id":"","class":"btn","type":50000},
        \\{"name":"Wow","id":"","class":"btn","type":50000},
        \\{"name":"100","id":"","class":"btn","type":50000}]}]}
    );
    var window = provider.windowWithDocumentWalker();
    window.test_foreground = true;
    _ = window.storeBrowser(1, "brave");
    const video: uia.Video = "ZigTest0001".*;
    const token: [32]u8 = @splat('e');

    // Prime the address element so we can count address value_reads.
    provider.setCandidates(&root, &.{&address});
    _ = try worker.client.readVideo(&window);
    defer if (window.address) |*cached| cached.deinit();
    const before_reads = address.value_reads;

    // Seed registry cache with a valid group for (hwnd, token, video, "brave").
    var group: [5]win.ComPtr(win.Element) = undefined;
    for (&buttons, &group) |*btn, *slot| {
        slot.* = win.ComPtr(win.Element).initRetained(&btn.element);
    }
    worker.registry.cache.items[0] = .{
        .hwnd = window.hwnd,
        .page = token,
        .video = video,
        .browser_len = 5,
        .browser_buf = blk: {
            var b: [64]u8 = undefined;
            @memcpy(b[0..5], "brave");
            break :blk b;
        },
        .group = group,
    };
    worker.registry.cache.len = 1;

    provider.resetCounts();
    provider.setFocusObservations(&buttons[0], &buttons[0]);
    var reply: Reply = .{};
    var obs_check: uia.RequestObservation = .{};
    defer obs_check.deinit();
    // reaction_check (read-only) cache hit skips redundant address-bar sameVideo COM round-trip.
    try worker.react(t.allocator, &window, video, .{
        .mode = .reaction_check,
        .hwnd = provider.hwnd,
        .video = &video,
        .page = &token,
    }, .{ .document = &document.element, .token = token }, &obs_check, &reply);
    try t.expectEqual(before_reads, address.value_reads);
    try t.expectEqual(@as(usize, 0), provider.candidate_reads);
    try t.expectEqual(@as(usize, 0), provider.get_focused_calls);

    // V26-10B [B5]: reaction_send ALWAYS re-verifies video right before invoking, even on cache hit.
    address.value = provider.text("https://www.youtube.com/watch?v=ZigTest9999");
    var send_reply: Reply = .{};
    var obs_send: uia.RequestObservation = .{};
    defer obs_send.deinit();
    try worker.react(t.allocator, &window, video, .{
        .mode = .reaction_send,
        .hwnd = provider.hwnd,
        .video = &video,
        .page = &token,
        .reaction_num = 1,
    }, .{ .document = &document.element, .token = token }, &obs_send, &send_reply);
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
    for ([_]Mode{ .reaction_capture, .reaction_check, .reaction_send }) |mode| {
        var refused: Reply = .{};
        try fresh.execute(t.allocator, .{ .mode = mode, .hwnd = provider.hwnd, .video = "ZigTest0001", .page = "" }, &refused);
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

    var read_pipe: Handle = null;
    var write_pipe: Handle = null;
    try t.expect(win.sdk.CreatePipe(&read_pipe, &write_pipe, null, 0) != 0);
    defer {
        _ = win.sdk.CloseHandle(read_pipe);
        _ = win.sdk.CloseHandle(write_pipe);
    }

    var worker: Worker = .{ .client = provider.client(), .input_pipe = read_pipe };
    worker.client.windows.items[0] = provider.windowWithDocumentWalker();
    worker.client.windows.items[0].test_foreground = true;
    worker.client.windows.len = 1;
    const video: uia.Video = "ZigTest0001".*;
    const token: [32]u8 = @splat('f');
    worker.sessions.page_proofs.items[0] = .{ .hwnd = provider.hwnd, .element = win.ComPtr(win.Element).initRetained(&page_a.element), .token = token, .video = video };
    worker.sessions.page_proofs.len = 1;
    provider.setCandidates(&root, &.{&address});
    _ = try worker.client.readVideo(&worker.client.windows.items[0]);
    defer {
        worker.sessions.deinit();
        if (worker.client.windows.items[0].address) |*cached| cached.deinit();
    }

    var live_cancel = try ipc.Cancellation.create();
    defer live_cancel.close();
    provider.resetCounts();
    provider.setCandidates(&page_a, &.{&chat_a});
    provider.setFocusObservations(&page_b_input, &page_b_input);
    var tab_switch_reply: Reply = .{};
    try worker.execute(t.allocator, .{
        .mode = .chat_focus_and_clear,
        .hwnd = provider.hwnd,
        .video = &video,
        .page = &token,
        .cancel_token = &live_cancel.token,
    }, &tab_switch_reply);
    try t.expectEqual(framing.State.changed, tab_switch_reply.state);
    try t.expectEqual(@as(usize, 0), chat_a.focus_calls);
    try t.expectEqual(@as(usize, 0), provider.candidate_reads);

    // P0-4b: foreground loss after binding on changes_page modes reports .wrong_window (not .changed).
    worker.client.windows.items[0].test_foreground = false;
    var obs: uia.RequestObservation = .{};
    defer obs.deinit();
    var fg_loss_reply: Reply = .{};
    const fg_ctx: Worker.RequestContext = .{
        .mode = .chat_focus,
        .req = .{ .mode = .chat_focus, .hwnd = provider.hwnd, .video = &video, .page = "bind" },
        .window = &worker.client.windows.items[0],
        .video = video,
        .binding = .foreground,
        .existing = null,
        .page = &page_a.element,
        .page_token = null,
        .proof = null,
        .prepared_input = null,
        .committed_state = null,
        .obs = &obs,
    };
    try t.expect(!try worker.validatePageContext(fg_ctx, &fg_loss_reply));
    try t.expectEqual(framing.State.wrong_window, fg_loss_reply.state);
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
    var obs: uia.RequestObservation = .{};
    defer obs.deinit();
    const state = try client.documentActiveStateObserved(&window, &doc_a.element, &obs);
    try t.expectEqual(uia.Client.DocumentActiveState.active, state);
    try t.expect(obs.active_document_known);
    try t.expectEqual(@as(uia.RequestObservation.FocusedDocState, .no_document), obs.focused_doc_state);
    try t.expect(obs.focused_document.get() == null);
    try t.expectEqual(uia.Client.FocusedInputResult.wrong_input, try client.focusedInputObserved(&window, null, null, &doc_a.element, &obs));
    var observed_chrome = try client.tryObservedFocusedChat(&window, &chrome_edit.element, &doc_a.element, &obs);
    defer observed_chrome.deinit();
    try t.expect(observed_chrome.get() == null);

    // [B2]: Fatal COM errors (RPC_E_DISCONNECTED) propagate from findChat instead of being swallowed as missing.
    var disconnected = chat_a;
    disconnected.parent_hr = @bitCast(@as(u32, 0x80010108));
    provider.setCandidates(&doc_a, &.{&disconnected});
    try t.expectError(error.AutomationDisconnected, pages.findChatIn(&client, &window, &doc_a.element));

    // [B6]: promoteUnboundChat refuses to bind doc_a's chat element to doc_b's page token.
    var cache: session.PageSessionCache = .{};
    defer cache.deinit();
    const video: uia.Video = "ZigTest0001".*;
    const tok_b: [32]u8 = @splat('2');
    cache.storeChat(provider.hwnd, null, video, &chat_a.element);
    cache.promoteUnboundChat(&client, &window, &doc_b.element, video, tok_b);
    try t.expect(cache.cachedChat(provider.hwnd, tok_b, video) == null);
    try t.expectEqual(&chat_a.element, cache.cachedChat(provider.hwnd, null, video).?);
    const tok_a: [32]u8 = @splat('1');
    cache.promoteUnboundChat(&client, &window, &doc_a.element, video, tok_a);
    try t.expectEqual(&chat_a.element, cache.cachedChat(provider.hwnd, tok_a, video).?);

    obs.deinit();
    cache.deinit();
    for ([_]*Node{ &root, &doc_a, &doc_b, &chrome_edit, &chat_group_a, &chat_a, &disconnected }) |node|
        try node.expectReleased();
}

test "V27-11B regressions: resolve video guard, reaction foreground guard, storeChat ordering, SetFocus unknown, cancel permit, and cross-tab non-input" {
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;
    const t = std.testing;
    const Node = provider.Node;

    const FetchSpy = struct {
        threadlocal var calls: usize = 0;
        fn fetch(allocator: std.mem.Allocator, _: uia.Video, _: u64) !metadata.Metadata {
            calls += 1;
            return .{
                .author = try allocator.dupe(u8, "Spy"),
                .channel = try allocator.dupe(u8, "/@spy"),
            };
        }
    };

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

    var read_pipe: Handle = null;
    var write_pipe: Handle = null;
    try t.expect(win.sdk.CreatePipe(&read_pipe, &write_pipe, null, 0) != 0);
    defer {
        _ = win.sdk.CloseHandle(read_pipe);
        _ = win.sdk.CloseHandle(write_pipe);
    }

    var worker: Worker = .{
        .client = provider.client(),
        .input_pipe = read_pipe,
        .cache = .{ .allocator = t.allocator, .fetch = FetchSpy.fetch },
        .registry = .{ .allocator = t.allocator },
    };
    defer worker.cache.deinit();
    defer worker.registry.deinit();
    worker.client.windows.items[0] = provider.windowWithDocumentWalker();
    worker.client.windows.items[0].test_foreground = true;
    worker.client.windows.len = 1;
    const video_1: uia.Video = "ZigTest0001".*;
    const video_2: uia.Video = "ZigTest0002".*;
    const token: [32]u8 = @splat('9');
    worker.sessions.page_proofs.items[0] = .{ .hwnd = provider.hwnd, .element = win.ComPtr(win.Element).initRetained(&doc_a.element), .token = token, .video = video_2 };
    worker.sessions.page_proofs.len = 1;
    provider.setCandidates(&root, &.{&address});
    _ = try worker.client.readVideo(&worker.client.windows.items[0]);
    defer {
        if (worker.focus) |*f| f.deinit();
        worker.sessions.deinit();
        if (worker.client.windows.items[0].address) |*cached| cached.deinit();
    }

    // 1. P0-1: `.resolve` with non-empty expected `req.video` mismatches current video -> `.changed` with 0 fetch calls and no page bind.
    defer provider.setFocusObservations(null, null);
    provider.setFocusObservations(&doc_a, &doc_a);
    FetchSpy.calls = 0;
    var resolve_reply: Reply = .{};
    try worker.execute(t.allocator, .{
        .mode = .resolve,
        .hwnd = provider.hwnd,
        .video = &video_1,
        .page = "bind",
        .resolve_deadline = resolution.now() + resolution.total_ms,
    }, &resolve_reply);
    try t.expectEqual(framing.State.changed, resolve_reply.state);
    try t.expectEqual(@as(usize, 0), FetchSpy.calls);
    try t.expect(resolve_reply.page == null);

    // 2. P0-2: reaction_capture / reaction_check / reaction_send fail closed with `.wrong_window` before UIA lookup when backgrounded.
    worker.client.windows.items[0].test_foreground = false;
    const addr_reads_before = address.value_reads;
    for ([_]Mode{ .reaction_capture, .reaction_check, .reaction_send }) |mode| {
        var bg_reply: Reply = .{};
        try worker.execute(t.allocator, .{
            .mode = mode,
            .hwnd = provider.hwnd,
            .video = &video_2,
            .page = &token,
            .reaction_num = if (mode == .reaction_send) 1 else null,
            .x_num = if (mode == .reaction_capture) 10 else null,
            .y_num = if (mode == .reaction_capture) 10 else null,
        }, &bg_reply);
        try t.expectEqual(framing.State.wrong_window, bg_reply.state);
    }
    try t.expectEqual(addr_reads_before, address.value_reads);
    worker.client.windows.items[0].test_foreground = true;

    // 3. Pre-validating FocusProof on verify_and_insert rejects wrong token BEFORE readVideo / findDocumentObservedBudgeted.
    const reads_before_tok = address.value_reads;
    var bad_tok_reply: Reply = .{};
    try worker.execute(t.allocator, .{
        .mode = .verify_and_insert,
        .hwnd = provider.hwnd,
        .video = &video_2,
        .page = &token,
        .token = "0123456789abcdef0123456789abcdef",
        .cancel_token = "fedcba9876543210fedcba9876543210",
        .payload_bytes_num = 1,
    }, &bad_tok_reply);
    try t.expectEqual(framing.State.wrong_input, bad_tok_reply.state);
    try t.expectEqual(reads_before_tok, address.value_reads);

    // 4. P0-3: chat_focus_and_clear does NOT mark `.unknown` when SetFocus fails before any SendInput.
    var live_cancel = try ipc.Cancellation.create();
    defer live_cancel.close();
    provider.resetCounts();
    provider.setCandidates(&doc_a, &.{&chat_a});
    provider.setFocusObservations(&doc_a, &doc_a);
    var setfocus_fail_reply: Reply = .{};
    try t.expectError(error.AutomationUnavailable, worker.execute(t.allocator, .{
        .mode = .chat_focus_and_clear,
        .hwnd = provider.hwnd,
        .video = &video_2,
        .page = &token,
        .cancel_token = &live_cancel.token,
    }, &setfocus_fail_reply));
    try t.expectEqual(@as(usize, 1), chat_a.focus_calls);
    try t.expect(setfocus_fail_reply.state != .unknown);

    // 5. P0-6: findChatInCached honours cancelled permit immediately without reading any candidates.
    var cancelled = try ipc.Cancellation.create();
    defer cancelled.close();
    cancelled.cancel();
    const cancel_auth: ipc.Authorization = .{ .cancellation = cancelled.handle, .pipe = read_pipe };
    provider.resetCounts();
    provider.setCandidates(&doc_a, &.{&chat_a});
    try t.expectEqual(pages.ChatSearch.cancelled, try pages.findChatInCached(&worker.client, &worker.client.windows.items[0], &doc_a.element, null, &cancel_auth));
    try t.expectEqual(@as(usize, 0), provider.candidate_reads);

    // 6. uia_input: expected == null with non-input focused in another tab (doc_b != doc_a) returns `.document_changed`.
    provider.resetCounts();
    provider.setFocusObservations(&doc_b_button, &doc_b_button);
    var obs_tab: uia.RequestObservation = .{};
    defer obs_tab.deinit();
    try t.expectEqual(
        uia.Client.FocusedInputResult.document_changed,
        try worker.client.focusedInputObserved(&worker.client.windows.items[0], null, null, &doc_a.element, &obs_tab),
    );

    // 7. PageSessionCache.cachedChat promotes hit to MRU slot (`len - 1`).
    var lru_cache: session.PageSessionCache = .{};
    defer lru_cache.deinit();
    const tok_1: [32]u8 = @splat('1');
    const tok_2: [32]u8 = @splat('2');
    lru_cache.storeChat(provider.hwnd, tok_1, video_1, &chat_a.element);
    lru_cache.storeChat(provider.hwnd, tok_2, video_2, &doc_b_button.element);
    try t.expectEqual(&doc_b_button.element, lru_cache.chat_cache.items[lru_cache.chat_cache.len - 1].element.get().?);
    try t.expectEqual(&chat_a.element, lru_cache.cachedChat(provider.hwnd, tok_1, video_1).?);
    try t.expectEqual(&chat_a.element, lru_cache.chat_cache.items[lru_cache.chat_cache.len - 1].element.get().?);
}

test "V28-12B regressions: ResolveError SSOT, encodedByteLen, multi-tab reaction LRU, metadata true LRU, and observation invalidation" {
    const t = std.testing;
    const reactions_mod = @import("reactions.zig");
    const provider = @import("uia_test_provider.zig");
    const sdk = win.sdk;

    // 1. State.bindsPageProof & ResolveError SSOT cover all 5 previously unmapped errors.
    try t.expect(framing.State.ok.bindsPageProof(.browser_context));
    try t.expect(framing.State.inserted.bindsPageProof(.verify_and_insert));
    try t.expect(!framing.State.inserted.bindsPageProof(.chat_clear));
    try t.expect(!framing.State.changed.bindsPageProof(.browser_context));
    try t.expectEqual(framing.ResolveFailureKind.metadata, framing.resolveFailureFromDetail("InvalidMetadata").?);
    try t.expectEqual(framing.ResolveFailureKind.automation, framing.resolveFailureFromDetail("ElementNotAvailable").?);
    try t.expectEqual(framing.ResolveFailureKind.automation, framing.resolveFailureFromDetail("AutomationTimeout").?);
    try t.expectEqual(framing.ResolveFailureKind.automation, framing.resolveFailureFromDetail("AccessDenied").?);
    try t.expectEqual(framing.ResolveFailureKind.automation, framing.resolveFailureFromDetail("AutomationDisconnected").?);

    // 2. TypedRequest.encodedByteLen matches formatted wire frame length exactly.
    var buf: framing.Buffer = undefined;
    const req: framing.TypedRequest = .{ .verify_and_insert = .{
        .hwnd = 77,
        .video = "ZigTest0001",
        .page = "0123456789abcdef0123456789abcdef",
        .cancel_token = "fedcba9876543210fedcba9876543210",
        .payload_bytes = 5,
        .inline_payload = "hello",
        .focus_token = "abcd",
    } };
    const framed = try req.format(&buf, 99);
    try t.expectEqual(framed.len, req.encodedByteLen());

    // 3. Registry.find preserves multi-tab reaction caches on the same HWND instead of evicting sibling tabs.
    const reg_json =
        \\{"version":1,"profiles":[{"browser":"brave","tokens":[{"name":"Heart","id":"","class":"","type":50000},{"name":"Smile","id":"","class":"","type":50000},{"name":"Party","id":"","class":"","type":50000},{"name":"Surprise","id":"","class":"","type":50000},{"name":"100 points","id":"","class":"","type":50000}]}]}
    ;
    var registry: reactions_mod.Registry = .{ .allocator = t.allocator };
    defer registry.deinit();
    try registry.configure(reg_json);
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
    const vid_a: uia.Video = "ZigTest000A".*;
    const vid_b: uia.Video = "ZigTest000B".*;

    provider.setCandidates(&doc_a, &ptrs_a);
    const first_a = try registry.find(t.allocator, &client, &window, vid_a, profile, .{ .document = &doc_a.element, .token = tok_a }, 0);
    try t.expect(first_a.group != null and !first_a.cached);

    provider.setCandidates(&doc_b, &ptrs_b);
    const first_b = try registry.find(t.allocator, &client, &window, vid_b, profile, .{ .document = &doc_b.element, .token = tok_b }, 0);
    try t.expect(first_b.group != null and !first_b.cached);
    try t.expectEqual(@as(usize, 2), registry.cache.len);

    // Switching back to tab A on the same HWND hits cache without re-scanning UIA!
    provider.setCandidates(&doc_a, &.{});
    const hit_a = try registry.find(t.allocator, &client, &window, vid_a, profile, .{ .document = &doc_a.element, .token = tok_a }, 0);
    try t.expect(hit_a.group != null and hit_a.cached);
    registry.deinit();
    for (0..5) |idx| {
        try btns_a[idx].expectReleased();
        try btns_b[idx].expectReleased();
    }

    // 4. metadata.Cache evicts true LRU (not oldest-fetched) while keeping TTL bound to fetched_at.
    const LruMock = struct {
        threadlocal var now_ms: i64 = 1000;
        threadlocal var fetches: usize = 0;
        fn clock() i64 {
            return now_ms;
        }
        fn fetch(alloc: std.mem.Allocator, _: uia.Video, _: u64) !metadata.Metadata {
            fetches += 1;
            const author = try alloc.dupe(u8, "Caster");
            errdefer alloc.free(author);
            return .{ .author = author, .channel = try alloc.dupe(u8, "/@caster") };
        }
        const Target = struct {
            pub fn confirm(_: @This(), _: bool) !bool {
                return true;
            }
        };
    };
    LruMock.now_ms = 1000;
    LruMock.fetches = 0;
    var meta_cache: metadata.Cache = .{ .allocator = t.allocator, .fetch = LruMock.fetch, .clock = LruMock.clock };
    defer meta_cache.deinit();
    const deadline = resolution.now() + resolution.total_ms;
    var first_id: uia.Video = undefined;
    var second_id: uia.Video = undefined;
    for (0..128) |idx| {
        var id: uia.Video = "Vid00000000".*;
        _ = std.fmt.bufPrint(id[3..], "{d:0>8}", .{idx}) catch unreachable;
        if (idx == 0) first_id = id;
        if (idx == 1) second_id = id;
        LruMock.now_ms = @intCast(1000 + idx);
        _ = try meta_cache.resolve(id, deadline, LruMock.Target{});
    }
    try t.expectEqual(@as(usize, 128), LruMock.fetches);
    // Touch first_id (oldest fetched) so second_id becomes the true LRU victim!
    LruMock.now_ms = 5000;
    _ = try meta_cache.resolve(first_id, deadline, LruMock.Target{});
    try t.expectEqual(@as(usize, 128), LruMock.fetches);
    // Insert 129th video -> must evict second_id, keeping first_id cached.
    LruMock.now_ms = 6000;
    _ = try meta_cache.resolve("Vid00000128".*, deadline, LruMock.Target{});
    try t.expectEqual(@as(usize, 129), LruMock.fetches);
    try t.expect(meta_cache.entries.contains(first_id));
    try t.expect(!meta_cache.entries.contains(second_id));
    // TTL of first_id is still governed by fetched_at (1000), not last_used (5000).
    LruMock.now_ms = 1000 + 12 * 60 * 60 * 1000;
    _ = try meta_cache.resolve(first_id, deadline, LruMock.Target{});
    try t.expectEqual(@as(usize, 130), LruMock.fetches);

    // 5. RequestObservation.invalidate clears cached focus and active document state.
    var obs: uia.RequestObservation = .{};
    defer obs.deinit();
    obs.focused_queried = true;
    obs.focused_doc_state = .in_document;
    obs.active_document_known = true;
    obs.focused.resetRetained(&doc_a.element);
    obs.invalidate();
    try t.expect(!obs.focused_queried);
    try t.expectEqual(uia.RequestObservation.FocusedDocState.unknown, obs.focused_doc_state);
    try t.expect(!obs.active_document_known);
    try t.expect(obs.focused.get() == null);
    try doc_a.expectReleased();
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

    const reg_json =
        \\{"version":1,"profiles":[{"browser":"brave","tokens":[{"name":"Heart","id":"","class":"","type":50000},{"name":"Smile","id":"","class":"","type":50000},{"name":"Party","id":"","class":"","type":50000},{"name":"Surprise","id":"","class":"","type":50000},{"name":"100 points","id":"","class":"","type":50000}]}]}
    ;
    var worker: Worker = .{
        .client = provider.client(),
        .registry = .{ .allocator = t.allocator },
        .cache = .{ .allocator = t.allocator },
    };
    defer worker.deinit();
    try worker.registry.configure(reg_json);
    var window = provider.window();
    window.test_foreground = true;
    window.browser_len = 5;
    @memcpy(window.browser_buf[0..5], "brave");

    // 1. reaction_ops.react checks activePageMatchesObserved BEFORE registry.find:
    // when focus is on doc_b while bound to doc_a, react returns `.changed` with 0 DOM candidate scans.
    provider.resetCounts();
    provider.setCandidates(&doc_a, &.{&btn_b});
    provider.setFocusObservations(&btn_b, &btn_b);
    var obs_react: uia.RequestObservation = .{};
    defer obs_react.deinit();
    var reply: Reply = .{};
    const tok_a: [32]u8 = @splat('a');
    const vid_a: uia.Video = "ZigTest0001".*;
    try worker.react(
        t.allocator,
        &window,
        vid_a,
        .{ .mode = .reaction_check, .hwnd = provider.hwnd, .video = &vid_a, .page = &tok_a },
        .{ .document = &doc_a.element, .token = tok_a },
        &obs_react,
        &reply,
    );
    try t.expectEqual(framing.State.changed, reply.state);
    try t.expectEqual(@as(usize, 0), provider.candidate_reads);

    // 2. focusedInputObserved uses cached_chat fast path when focused == cached_chat and writes obs.focused_document.
    provider.resetCounts();
    provider.setFocusObservations(&chat_a, &chat_a);
    var obs_chat: uia.RequestObservation = .{};
    defer obs_chat.deinit();
    switch (try worker.client.focusedInputObserved(&window, null, &chat_a.element, &doc_a.element, &obs_chat)) {
        .matched => |found| {
            var owned = found;
            defer owned.deinit();
            try t.expectEqual(domain.youtube.InputKind.chat, owned.kind);
            try t.expectEqual(&chat_a.element, owned.element.get().?);
            try t.expectEqual(&doc_a.element, owned.document.get().?);
        },
        else => return error.ExpectedChatMatch,
    }
    try t.expectEqual(uia.RequestObservation.FocusedDocState.in_document, obs_chat.focused_doc_state);
    try t.expectEqual(&doc_a.element, obs_chat.focused_document.get().?);

    // 3. Navigating to a non-YouTube URL (readVideo == null) clears stale worker.focus.
    var addr: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &root, .value = provider.text("https://example.com/") };
    worker.client.windows.items[0] = window;
    worker.client.windows.len = 1;
    worker.client.windows.items[0].address = .{
        .element = win.ComPtr(win.Element).initRetained(&addr.element),
        .check_descendant_focus = false,
    };
    worker.focus = .{
        .hwnd = provider.hwnd,
        .element = win.ComPtr(win.Element).initRetained(&chat_a.element),
        .token = @splat('f'),
        .video = vid_a,
    };
    var nav_reply: Reply = .{};
    try worker.execute(t.allocator, .{ .mode = .browser_context, .hwnd = provider.hwnd }, &nav_reply);
    try t.expect(worker.focus == null);
    worker.client.windows.items[0].address.?.deinit();
    worker.client.windows.items[0].address = null;
    worker.client.windows.len = 0;
    obs_react.deinit();
    obs_chat.deinit();

    for ([_]*Node{ &root, &doc_a, &doc_b, &chat_box, &chat_a, &btn_b, &addr }) |node| {
        try node.expectReleased();
    }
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
    var obs_mismatch: uia.RequestObservation = .{};
    defer obs_mismatch.deinit();
    try t.expectEqual(
        uia.Client.FocusedInputResult.document_changed,
        try client.focusedInputObserved(&window, null, null, &doc_b.element, &obs_mismatch),
    );
    obs_mismatch.deinit();

    // 2. DocumentLookup.focused_only returns .no_focused_document immediately when focus is on browser chrome
    //    without triggering uniqueVisibleDocumentDetailed DOM scan.
    provider.resetCounts();
    provider.setCandidates(&root, &.{&doc_a});
    provider.setFocusObservations(&chrome_edit, &chrome_edit);
    var obs_chrome: uia.RequestObservation = .{};
    defer obs_chrome.deinit();
    const doc_result = try client.findDocumentObservedBudgeted(&window, .focused_only, &obs_chrome, .{
        .max_wait_ms = 500,
        .poll_ms = 25,
    });
    try t.expectEqual(std.meta.Tag(@TypeOf(doc_result)).no_focused_document, std.meta.activeTag(doc_result));
    try t.expectEqual(@as(usize, 0), provider.candidate_reads);
    obs_chrome.deinit();

    // 3. PageSessionCache eviction hook fires Registry.evictPage when a PageProof is SPA-evicted.
    const HookState = struct {
        evicted_hwnd: usize = 0,
        evicted_token: [32]u8 = @splat(0),
        count: usize = 0,
        fn onEvict(ctx: *anyopaque, hwnd: usize, token: [32]u8) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.evicted_hwnd = hwnd;
            s.evicted_token = token;
            s.count += 1;
        }
    };
    var hook_state: HookState = .{};
    var sessions: session.PageSessionCache = .{
        .evict_hook = .{ .ctx = &hook_state, .onEvict = HookState.onEvict },
    };
    defer sessions.deinit();
    const vid_a: uia.Video = "ZigTest0001".*;
    const vid_b: uia.Video = "ZigTest0002".*;
    const tok_a = try sessions.insertPageProof(&client, &window, &doc_a.element, vid_a, null);
    // SPA navigation to vid_b on the same doc_a evicts tok_a and triggers the eviction hook.
    try t.expect((try sessions.resolveDocToken(&client, provider.hwnd, &doc_a.element, vid_b)) == null);
    try t.expectEqual(@as(usize, 1), hook_state.count);
    try t.expectEqual(provider.hwnd, hook_state.evicted_hwnd);
    try t.expectEqualSlices(u8, &tok_a, &hook_state.evicted_token);
    sessions.deinit();

    for ([_]*Node{ &root, &doc_a, &doc_b, &chat_box_a, &chat_a, &chrome_edit }) |node| {
        try node.expectReleased();
    }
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
    worker.client.windows.items[0] = provider.windowWithDocumentWalker();
    worker.client.windows.items[0].test_foreground = true;
    worker.client.windows.len = 1;
    provider.setCandidates(&root, &.{&address});
    _ = try worker.client.readVideo(&worker.client.windows.items[0]);
    defer {
        if (worker.focus) |*f| f.deinit();
        worker.sessions.deinit();
        if (worker.client.windows.len > 0) {
            if (worker.client.windows.items[0].address) |*cached| cached.deinit();
        }
    }

    // 1. Video mismatch in validatePageContext returns .changed WITHOUT evicting saved Tab A session
    //    (preserving Tab A across tab switches); true same-document SPA eviction happens via resolveDocToken.
    const vid_a: uia.Video = "ZigTest0001".*;
    const vid_b: uia.Video = "ZigTest0002".*;
    const stale_tok: [32]u8 = @splat('a');
    worker.sessions.page_proofs.items[0] = .{
        .hwnd = provider.hwnd,
        .element = win.ComPtr(win.Element).initRetained(&doc_a.element),
        .token = stale_tok,
        .video = vid_a,
    };
    worker.sessions.page_proofs.len = 1;
    worker.sessions.storeChat(provider.hwnd, stale_tok, vid_a, &chat_input.element);

    var tab_switch_reply: Reply = .{};
    defer provider.setFocusObservations(null, null);
    provider.setFocusObservations(&chat_input, &chat_input);
    try worker.execute(t.allocator, .{
        .mode = .verify_input,
        .hwnd = provider.hwnd,
        .video = &vid_b,
        .page = &stale_tok,
    }, &tab_switch_reply);
    try t.expectEqual(framing.State.changed, tab_switch_reply.state);
    try t.expectEqual(@as(usize, 1), worker.sessions.page_proofs.len);
    try t.expectEqual(@as(usize, 1), worker.sessions.chat_cache.len);

    // True SPA navigation: PageToken=bind via chat_focus on the SAME doc_a with vid_b evicts stale_tok via resolveDocToken
    // and binds verified_chat directly to the newly minted token without an extra inDocumentCached walk.
    var bind_arena = std.heap.ArenaAllocator.init(t.allocator);
    defer bind_arena.deinit();
    provider.resetCounts();
    provider.setCandidates(&root, &.{&doc_a});
    provider.setFocusObservations(&chat_input, &chat_input);
    var spa_bind_reply: Reply = .{};
    try worker.execute(bind_arena.allocator(), .{
        .mode = .chat_focus,
        .hwnd = provider.hwnd,
        .video = &vid_b,
        .page = "bind",
    }, &spa_bind_reply);
    try t.expectEqual(framing.State.focused, spa_bind_reply.state);
    try t.expect(spa_bind_reply.page != null);
    try t.expect(!std.mem.eql(u8, &stale_tok, &spa_bind_reply.page.?));
    try t.expectEqual(@as(usize, 1), worker.sessions.page_proofs.len);
    try t.expectEqual(@as(usize, 1), worker.sessions.chat_cache.len);
    try t.expectEqual(&chat_input.element, worker.sessions.cachedChat(provider.hwnd, spa_bind_reply.page.?, vid_b).?);
    // Only 2 document_walker steps (single documentOfWithCache walk: chat_input -> doc_a -> root);
    // zero post-bind promoteUnboundChat/inDocumentCached walk (which would add 2 more steps).
    try t.expectEqual(@as(usize, 2), provider.document_walker_steps);

    // 2. chat_focus (PageToken=bind) pre-resolves existing doc token and hits bound chat_cache without duplicating unbound entries.
    var req_arena = std.heap.ArenaAllocator.init(t.allocator);
    defer req_arena.deinit();
    const live_tok = spa_bind_reply.page.?;
    provider.setFocusObservations(&chat_input, &chat_input);
    var focus_reply: Reply = .{};
    try worker.execute(req_arena.allocator(), .{
        .mode = .chat_focus,
        .hwnd = provider.hwnd,
        .video = &vid_b,
        .page = "bind",
    }, &focus_reply);
    try t.expectEqual(framing.State.focused, focus_reply.state);
    try t.expectEqualSlices(u8, &live_tok, &focus_reply.page.?);
    try t.expectEqual(@as(usize, 1), worker.sessions.chat_cache.len);

    // 2b. Non-matching editable focus inside doc_a preserves discovered Document in obs without a second ancestor walk,
    //     and `.ancestor`-cached `focused_document` exposes `get_CachedIsOffscreen` cleanly under strict cache enforcement.
    var non_chat_input: Node = .{ .kind = sdk.UIA_EditControlTypeId, .parent = &doc_a, .id = provider.text("input"), .editable = true, .focused = true };
    provider.setFocusObservations(&non_chat_input, &non_chat_input);
    var obs_non_chat: uia.RequestObservation = .{};
    defer obs_non_chat.deinit();
    try t.expectEqual(
        uia.Client.FocusedInputResult.wrong_input,
        try worker.client.focusedInputObserved(&worker.client.windows.items[0], null, null, &doc_a.element, &obs_non_chat),
    );
    try t.expectEqual(uia.RequestObservation.FocusedDocState.in_document, obs_non_chat.focused_doc_state);
    const cached_doc = obs_non_chat.focused_document.get().?;
    try t.expectEqual(&doc_a.element, cached_doc);
    var offscreen: sdk.BOOL = sdk.TRUE;
    try t.expectEqual(sdk.S_OK, win.call("get_CachedIsOffscreen", cached_doc, .{&offscreen}));
    try t.expectEqual(sdk.FALSE, offscreen);
    // Unrequested property on `.ancestor` cache (e.g., HasKeyboardFocus) must fail with E_INVALIDARG.
    var uncached_focus: sdk.BOOL = sdk.FALSE;
    try t.expectEqual(provider.E_INVALIDARG, win.call("get_CachedHasKeyboardFocus", cached_doc, .{&uncached_focus}));
    obs_non_chat.deinit();

    // 3. Dead HWND in windowFor is evicted and returns error.WindowUnavailable instead of hitting stale Window.
    const DeadHook = struct {
        fn alive(_: usize) bool {
            return false;
        }
    };
    win.test_window_alive_override = DeadHook.alive;
    defer win.test_window_alive_override = null;
    try t.expectError(error.WindowUnavailable, worker.client.windowFor(provider.hwnd));
    try t.expectEqual(@as(usize, 0), worker.client.windows.len);
}

test "V33 17B: hover stale-obs fix, acquireChatFocus cache purity, uniqueVisibleDocument iframe tolerance, resolveDocToken dead-tab eviction, and E_INVALIDARG split" {
    const provider = @import("uia_test_provider.zig");
    const uia_doc = @import("uia_document.zig");
    const reaction_ops = @import("reaction_ops.zig");
    const input_ops = @import("input_ops.zig");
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
    worker.client.windows.items[0] = provider.windowWithDocumentWalker();
    worker.client.windows.items[0].test_foreground = true;
    worker.client.windows.len = 1;
    const vid: uia.Video = "ZigTest0001".*;
    const win_ref = &worker.client.windows.items[0];
    provider.setCandidates(&root, &.{&addr});
    _ = try worker.client.readVideo(win_ref);
    provider.setCandidates(&root, &.{ &addr, &doc_a, &outside_iframe });
    defer {
        provider.compare_hr = sdk.S_OK;
        provider.setFocusObservations(null, null);
        if (worker.focus) |*f| f.deinit();
        worker.sessions.deinit();
        if (worker.client.windows.len > 0) {
            if (worker.client.windows.items[0].address) |*cached| cached.deinit();
        }
    }

    // 1. `uniqueVisibleDocumentDetailed` ignores `.outside_window` iframe while still rejecting two in-window documents as `.ambiguous`.
    {
        var obs: uia.RequestObservation = .{};
        defer obs.deinit();
        provider.setFocusObservations(null, null);
        var res = try uia_doc.resolveForegroundDocument(&worker.client, win_ref, &obs);
        defer if (res == .document) res.document.deinit();
        try t.expect(res == .document);
        try t.expectEqual(&doc_a.element, res.document.get().?);

        provider.setCandidates(&root, &.{ &addr, &doc_a, &doc_b });
        var obs2: uia.RequestObservation = .{};
        defer obs2.deinit();
        var res2 = try uia_doc.resolveForegroundDocument(&worker.client, win_ref, &obs2);
        defer if (res2 == .document) res2.document.deinit();
        try t.expect(res2 == .changed);
        provider.setCandidates(&root, &.{ &addr, &doc_a });
    }

    // 2. `reaction_ops.hover`: after `findLauncherIn` fails on `doc_a`, a tab switch to `doc_b` MUST return `.changed`
    //    (fresh activePageMatches), never `.unsupported` from a stale `obs` cached before `findLauncherIn`.
    {
        var obs: uia.RequestObservation = .{};
        defer obs.deinit();
        obs.recordFocusedDocument(&doc_a.element);
        obs.recordExpectedMatch(&doc_a.element, &doc_a.element);
        provider.setCandidates(&doc_a, &.{});
        provider.setFocusObservations(&doc_b, &doc_b);
        var reply: Reply = .{};
        try reaction_ops.hover(.{ .client = &worker.client, .registry = &worker.registry }, win_ref, vid, &doc_a.element, &obs, &reply);
        try t.expectEqual(framing.State.changed, reply.state);
    }

    // 3. `acquireChatFocus` does NOT pollute `chat_cache` when focus does not settle (`focus_failed`).
    {
        const tok = try worker.sessions.insertPageProof(&worker.client, win_ref, &doc_a.element, vid, null);
        provider.setCandidates(&root, &.{&fail_focus_chat});
        provider.setFocusObservations(null, null);
        var reply: Reply = .{};
        var obs: uia.RequestObservation = .{};
        defer obs.deinit();
        try input_ops.moveFocus(
            .{ .client = &worker.client, .sessions = &worker.sessions, .focus = &worker.focus, .prepared_input = &worker.prepared_input },
            t.allocator,
            win_ref,
            vid,
            &doc_a.element,
            tok,
            &obs,
            null,
            &reply,
        );
        try t.expectEqual(framing.State.focus_failed, reply.state);
        try t.expectEqual(@as(usize, 0), worker.sessions.chat_cache.len);
        provider.setCandidates(&root, &.{ &addr, &doc_a });
    }

    // 4. `resolveDocToken` evicts closed-tab `PageProof` returning `ElementNotAvailable` and propagates `AutomationDisconnected`.
    {
        var dead_doc: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
        const dead_tok = try worker.sessions.insertPageProof(&worker.client, win_ref, &dead_doc.element, vid, null);
        worker.sessions.storeChat(provider.hwnd, dead_tok, vid, &chat_input.element);
        provider.compare_hr = @bitCast(sdk.UIA_E_ELEMENTNOTAVAILABLE);
        try t.expect((try worker.sessions.resolveDocToken(&worker.client, provider.hwnd, &doc_b.element, vid)) == null);
        try t.expectEqual(@as(usize, 0), worker.sessions.page_proofs.len);
        try t.expectEqual(@as(usize, 0), worker.sessions.chat_cache.len);

        _ = try worker.sessions.insertPageProof(&worker.client, win_ref, &doc_a.element, vid, null);
        provider.compare_hr = sdk.RPC_E_DISCONNECTED;
        try t.expectError(error.AutomationDisconnected, worker.sessions.resolveDocToken(&worker.client, provider.hwnd, &doc_b.element, vid));
        provider.compare_hr = sdk.S_OK;
    }

    // 5. `win.check(E_INVALIDARG)` returns dedicated `error.CachePropertyNotRequested` (distinct from `AutomationUnavailable`).
    try t.expectError(error.CachePropertyNotRequested, win.check(sdk.E_INVALIDARG));
    try t.expectError(error.AutomationUnavailable, win.check(sdk.E_FAIL));
}
