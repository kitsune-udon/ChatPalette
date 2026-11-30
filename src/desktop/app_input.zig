//! Level 2 desktop input/page validation helpers. Imports only app_state and leaf modules.
const std = @import("std");
const windows = @import("desktop_win");
const operations = @import("operations.zig");
const transport = @import("worker_client");
const diagnostic = @import("diagnostics.zig");
const messages = @import("app_messages.zig");
const frame = @import("worker_frame");
const interaction = @import("interaction_state.zig");
const app_state = @import("app_state.zig");
const App = app_state.App;

pub fn shortcutSuperseded(app: *const App, generation: u64) bool {
    return app.queue.generation != generation and app.queue.pending.items.len != 0;
}

pub fn pageCommandCurrent(app: *App, command: operations.Command) bool {
    if (app.commandCurrent(command)) return true;
    if (shortcutSuperseded(app, command.generation)) return false;
    if (!app.isQuitting()) return rejectPage(app, .cancelled);
    app.diag.state = .cancelled;
    return false;
}

pub fn pageReplySucceeded(app: *App, reply: *const transport.Reply, expected_video: ?operations.VideoId, expected_state: diagnostic.State) bool {
    return if (pageFailure(reply, expected_video, expected_state)) |failure| rejectPage(app, failure) else true;
}

pub fn pageFailure(reply: *const transport.Reply, expected_video: ?operations.VideoId, expected_state: diagnostic.State) ?diagnostic.State {
    const state = diagnostic.State.fromFrameState(reply.stateKind());
    if (state != expected_state) return if (state == .ok) .wrong_input else state;
    if (expected_video) |video| {
        if (!std.mem.eql(u8, reply.video(), &video)) return .changed;
    } else if (operations.videoId(reply.video()) == null) {
        return .unavailable;
    }
    return null;
}

pub fn rejectPage(app: *App, state: diagnostic.State) bool {
    app.diag.state = state;
    app.reportState(state);
    return false;
}

/// Presents a palette-insert failure by re-showing the palette only when `Policy.canRevealPaletteAfterInsert`
/// permits it and the target/palette is still foreground. Returns `true` if the failure was shown in the palette.
pub fn reportPaletteFailure(app: *App, context: app_state.PaletteContext, failure: anyerror) bool {
    if (!interaction.Policy.canRevealPaletteAfterInsert(app.interactionState(false))) return false;
    if (app.paletteContextCurrent(context) and (app.foreground(windows.number(context.target)) or
        app.foreground(windows.number(app.ui.palette.window))))
    {
        app.refreshPalette();
        app.ui.palette.inputFailure(switch (failure) {
            error.ProfileChanged => "配信者が変わりました。弾幕を選び直してください。",
            error.ProfileSelectionNotSaved => "自動選択を保存できませんでした。",
            error.ProfileLookupFailed => app.resolveFailureNotice(),
            error.TargetChanged, error.ForegroundChanged => messages.stateNotice(.changed),
            error.VideoUnavailable => messages.stateNotice(.unavailable),
            else => app.cleanupNotice(failure) orelse messages.stateNotice(app.workerFailureReason(failure).toDiagnosticState()),
        });
        app.ui.palette.show();
        return true;
    }
    return false;
}
