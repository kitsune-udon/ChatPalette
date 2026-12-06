//! Headless App channel detection and resolve classifier unit tests.
const std = @import("std");
const t = std.testing;
const win = @import("desktop_win").api;
const transport = @import("worker_host.zig");
const messages = @import("messages.zig");
const host_bridge = @import("host_bridge.zig");
const interaction = @import("desktop_core").interaction_state;
const window_shell = @import("window_shell.zig");
const test_support = @import("test_support.zig");
const app_state = @import("app_state.zig");
const app_ui = @import("app_ui.zig");
const app_reactions = @import("app_reaction.zig");
const app_channel = @import("app_channel.zig");
const main = @import("main.zig");

const allocator = app_state.allocator;
const App = app_state.App;
const FakeForeground = test_support.FakeForeground;
const AppTestHarness = test_support.AppTestHarness;
const testTakeQuitMessage = test_support.testTakeQuitMessage;

test "V44 28A: handoff_active policy, null-window timers, resolveFailureKind, and RefreshCoalescer" {
    const frame = transport.protocol;

    // 1. InteractionCoordinator.enterHandoff blocks operationIdle/canEdit/canDrain/canFinishQuit/showPalette/shortcutDispatch.
    var h: AppTestHarness = undefined;
    try h.init();
    defer h.deinit();
    {
        const guard = h.app.coordinator.enterHandoff();
        defer guard.end();
        const snap = h.app.interactionState(false);
        try t.expect(snap.handoff_active);
        try t.expect(!interaction.Policy.operationIdle(snap));
        try t.expect(!interaction.Policy.canEdit(snap));
        try t.expect(!interaction.Policy.canDrain(snap));
        try t.expectEqual(interaction.ShowPaletteDecision.reject, interaction.Policy.showPalette(snap, false));
        try t.expectEqual(interaction.ShortcutDispatchDecision.reject, interaction.Policy.shortcutDispatch(snap, .palette));
        h.app.coordinator.setLifecycle(.quitting);
        try t.expect(!interaction.Policy.canFinishQuit(h.app.interactionState(false)));
        h.app.coordinator.setLifecycle(.running);
    }
    try t.expect(!h.app.interactionState(false).handoff_active);

    // 2. ReactionTimer and showReactionResult guard null HWND without calling SetTimer(null, ...).
    var rt = app_state.ReactionTimer.init(900);
    defer rt.deinit(null);
    try t.expect(!rt.arm(null, .preparation, 100));
    try t.expect(rt.armed == null and !rt.high_res_active);
    rt.cancel(null);

    // 3. launchPaletteReaction / launchPreparation fail immediately with .wrong_window when handoffForeground returns false.
    const fg = FakeForeground.bindApp(&h.app, null);
    defer fg.end();
    h.app.target = null;
    const origin = app_reactions.reactionOrigin(&h.app);
    app_reactions.launchPaletteReaction(&h.app, origin, "V44Handoff1".*, @splat('a'), .{ .kind = 1, .count = 1, .interval = 1000 });
    try t.expect(h.app.reactions.activity == .idle);
    try t.expect(h.app.reactions.last_outcome != null and h.app.reactions.last_outcome.?.reason == .wrong_window);

    // 4. Structured resolve_error classifies even without any string detail.
    var cpb2_reply = transport.Reply.initResolveError(0, .network, "", null);
    defer cpb2_reply.deinit();
    try t.expectEqual(frame.ResolveFailureKind.network, cpb2_reply.resolveFailureKind().?);

    // 5. RefreshCoalescer guard methods encapsulate active/pending transitions.
    var rc: window_shell.RefreshCoalescer = .{};
    rc.beginGuard();
    try t.expect(rc.isActive());
    try t.expect(!rc.beginOrDefer());
    try t.expect(rc.endGuardAndTakePending());
    try t.expect(!rc.isActive() and !rc.isPending());
}

test "V45 29A: ValidatedOutcome unified resolve classifier and empty-channel guard" {
    const frame = transport.protocol;

    var h: AppTestHarness = undefined;
    try h.init();
    defer h.deinit();

    // 1. `.ok` reply with empty channel classifies as `.failed` (error.ChannelLookupResult), not `.ok`.
    var empty_channel = transport.Reply.initState(0, .ok, "dQw4w9WgXcQ", null);
    defer empty_channel.deinit();
    const c_empty = (app_state.ValidatedOutcome{ .reply = &empty_channel }).classifyResolve();
    try t.expect(c_empty == .failed);
    try t.expectEqual(error.ChannelLookupResult, c_empty.failed.channel_error);

    // 2. `.ok` reply with ResolvedMetadata classifies as `.ok` with borrowed channel/author.
    var resolved_reply = try transport.Reply.initResolved(t.allocator, 0, "dQw4w9WgXcQ", "Streamer", "/@streamer", null);
    defer resolved_reply.deinit();
    const c_ok = (app_state.ValidatedOutcome{ .reply = &resolved_reply }).classifyResolve();
    try t.expect(c_ok == .ok);
    try t.expectEqualStrings("/@streamer", c_ok.ok.channel);
    try t.expectEqualStrings("Streamer", c_ok.ok.author);

    // 3. `.changed` / `.cancelled` classify as `.stale`, and structured `.unavailable` classifies by ResolveFailureKind.
    var changed_reply = transport.Reply.initState(0, .changed, "", null);
    defer changed_reply.deinit();
    try t.expectEqual(frame.State.changed, (app_state.ValidatedOutcome{ .reply = &changed_reply }).classifyResolve().stale);

    var net_reply = transport.Reply.initResolveError(0, .network, "", null);
    defer net_reply.deinit();
    const c_net = (app_state.ValidatedOutcome{ .reply = &net_reply }).classifyResolve();
    try t.expectEqual(error.ChannelLookupNetwork, c_net.failed.channel_error);
    try t.expectEqualStrings(messages.resolveFailureMessage(.network), c_net.failed.notice);

    // 4. `validateCompletedReply` with `WorkerTimeout` classifies as `ChannelLookupTimeout`.
    const resolve_job: app_state.ActiveJob = .{
        .request_id = 5,
        .mode = .resolve,
        .state = .{ .detect_profile = .{
            .source = .show,
            .context = h.app.paletteContext(),
            .origin = null,
        } },
    };
    const timeout_done: transport.AsyncClient.Completed = .{
        .request_id = 5,
        .request_may_have_arrived = false,
        .outcome = .{ .failed = error.WorkerTimeout },
    };
    const out = app_state.validateCompletedReply(&h.app, &resolve_job, &timeout_done);
    try t.expect(out == .failed);
    const c_timeout = out.classifyResolve();
    try t.expectEqual(error.ChannelLookupTimeout, c_timeout.failed.channel_error);
    try t.expectEqualStrings(messages.resolveFailureMessage(.deadline), c_timeout.failed.notice);
}

test "handleDetectDone and finishShowAfterDetectWithStatus release queue.active on quit" {
    var app: App = .{
        .db = undefined,
        .snapshot = undefined,
    };
    defer app.queue.deinit(allocator);

    try app.queue.enqueue(allocator, .{ .action = .palette, .window = 100 }, 0, null);
    const ticket1 = app.queue.nextTicket() orelse return error.TestUnexpectedResult;
    try t.expect(app.queue.active);

    app.coordinator.setLifecycle(.quitting);
    var detect_job: app_state.DetectJob = .{
        .source = .show,
        .context = app.paletteContext(),
        .origin = null,
    };
    app_channel.handleDetectDone(&app, &detect_job, .{ .failed = app_state.WorkerErrorInfo.fromSubmitError(.resolve, error.WorkerTimeout) });
    var target1: app_state.PaletteTarget = .{ .shortcut = ticket1 };
    target1.deinit();
    try t.expect(!app.queue.active);

    app.coordinator.setLifecycle(.running);
    try app.queue.enqueue(allocator, .{ .action = .palette, .window = 100 }, 0, null);
    const ticket2 = app.queue.nextTicket() orelse return error.TestUnexpectedResult;
    try t.expect(app.queue.active);
    app.coordinator.setLifecycle(.quitting);
    var target2: app_state.PaletteTarget = .{ .shortcut = ticket2 };
    main.finishShowAfterDetectWithStatus(&app, &target2, null, "quitting", false);
    try t.expect(!app.queue.active);
    try t.expect(testTakeQuitMessage(&app) != null);
}
