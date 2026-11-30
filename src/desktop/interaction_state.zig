//! Win32-independent lifecycle, nested modal loop scope, and interaction policy for the desktop host.
const std = @import("std");
const shortcuts = @import("domain").shortcuts;

pub const Lifecycle = enum {
    running,
    quitting,
    restarting,
    session_ended,

    pub fn isQuitting(self: Lifecycle) bool {
        return self != .running;
    }

    pub fn isRestarting(self: Lifecycle) bool {
        return self == .restarting;
    }

    pub fn isSessionEnded(self: Lifecycle) bool {
        return self == .session_ended;
    }
};

pub const NestedLoop = enum {
    none,
    popup_menu,
    modal_dialog,
    confirm_box,
    file_picker,

    pub fn isPopupMenu(self: NestedLoop) bool {
        return self == .popup_menu;
    }

    pub fn isModal(self: NestedLoop) bool {
        return self == .modal_dialog or self == .confirm_box or self == .file_picker;
    }
};

pub const LoopScope = struct {
    kind: NestedLoop = .none,
    depth: u8 = 0,
    menu_loop_depth: u8 = 0,

    pub const Guard = struct {
        scope: *LoopScope,
        previous: NestedLoop,

        pub fn end(self: Guard) void {
            self.scope.exit(self.previous);
        }
    };

    pub fn enter(self: *LoopScope, kind: NestedLoop) Guard {
        std.debug.assert(kind != .none);
        const previous = self.kind;
        self.kind = kind;
        self.depth +|= 1;
        return .{ .scope = self, .previous = previous };
    }

    pub fn exit(self: *LoopScope, previous: NestedLoop) void {
        if (self.depth > 0) self.depth -= 1;
        self.kind = if (self.depth == 0) .none else previous;
    }

    pub fn enterMenuLoop(self: *LoopScope) void {
        self.menu_loop_depth +|= 1;
    }

    pub fn leaveMenuLoop(self: *LoopScope) void {
        if (self.menu_loop_depth > 0) self.menu_loop_depth -= 1;
    }

    pub fn isActive(self: LoopScope) bool {
        return self.kind != .none or self.menu_loop_depth != 0;
    }

    pub fn isPopupMenu(self: LoopScope) bool {
        return self.kind == .popup_menu or self.menu_loop_depth != 0;
    }

    pub fn isModal(self: LoopScope) bool {
        return self.kind.isModal();
    }

    pub fn isConfirming(self: LoopScope) bool {
        return self.kind == .confirm_box;
    }
};

pub const Snapshot = struct {
    lifecycle: Lifecycle = .running,
    app_loop: NestedLoop = .none,
    app_menu_loop: bool = false,
    shortcut_dialog_open: bool = false,
    manager_loop: NestedLoop = .none,
    manager_editing: bool = false,
    worker_active: bool = false,
    worker_stopping: bool = false,
    queue_busy: bool = false,
    queue_active: bool = false,
    reactions_running: bool = false,
    reaction_pending_start: bool = false,
    updating_buttons: bool = false,
    input_cancelling: bool = false,
    updating_views: bool = false,
    manager_refreshing: bool = false,
    shortcut_editor_away: bool = false,

    pub fn hasPopupMenu(self: Snapshot) bool {
        return self.app_loop.isPopupMenu() or self.app_menu_loop or self.manager_loop.isPopupMenu();
    }

    pub fn hasAppModal(self: Snapshot) bool {
        return self.app_loop.isModal() or self.shortcut_dialog_open;
    }

    pub fn hasAnyModal(self: Snapshot) bool {
        return self.hasAppModal() or self.manager_loop.isModal();
    }

    pub fn managerBlocking(self: Snapshot) bool {
        return self.manager_editing or self.manager_loop.isModal();
    }
};

pub const HookDecision = struct {
    suspended: bool,
    browser_allowed: bool,
    stoppable: bool,
};

pub const GateDecision = enum {
    allow,
    recall_manager,
    recall_modal,
    busy_notice,
    reject,
};

pub const RestartDecision = enum {
    allow,
    reject,
    updating_views,
    reactions_busy,
    busy,
};

pub const ShowPaletteDecision = enum {
    allow,
    recall_manager,
    recall_modal,
    present_reaction,
    reject,
};

pub const InfoDecision = enum {
    allow_activate,
    allow_background,
    reject,
};

pub const ShortcutDispatchDecision = enum {
    allow,
    recall_shortcut_editor,
    recall_manager,
    present_reaction,
    reject,
};

pub const Policy = struct {
    pub fn operationIdle(state: Snapshot) bool {
        return !state.lifecycle.isQuitting() and
            !state.hasAnyModal() and
            !state.hasPopupMenu() and
            !state.worker_active and
            !state.queue_busy and
            !state.reactions_running;
    }

    pub fn canEdit(state: Snapshot) bool {
        return operationIdle(state) and !state.updating_views;
    }

    pub fn canStartEdit(state: Snapshot) bool {
        return canEdit(state) and !state.managerBlocking();
    }

    pub fn paletteOperationsAllowed(state: Snapshot) bool {
        return operationIdle(state) and !state.manager_refreshing and !state.managerBlocking();
    }

    pub fn canDrain(state: Snapshot) bool {
        return !state.lifecycle.isQuitting() and
            !state.worker_active and
            !state.reactions_running and
            !state.hasPopupMenu() and
            !state.hasAnyModal();
    }

    pub fn shouldCancelQueueOnBlockedDrain(state: Snapshot) bool {
        return state.hasAnyModal() and
            !state.worker_active and
            !state.reactions_running and
            !state.lifecycle.isQuitting() and
            !state.hasPopupMenu();
    }

    pub fn canStartPaletteInsert(state: Snapshot) bool {
        return !state.lifecycle.isQuitting() and
            !state.hasAnyModal() and
            !state.hasPopupMenu() and
            !state.managerBlocking() and
            !state.updating_buttons and
            !state.worker_active and
            !state.queue_active and
            !state.reactions_running;
    }

    pub fn canRevealPaletteAfterInsert(state: Snapshot) bool {
        return !state.lifecycle.isQuitting() and
            !state.hasAnyModal() and
            !state.hasPopupMenu() and
            !state.managerBlocking();
    }

    pub fn canStartPaletteReaction(state: Snapshot) bool {
        return canStartEdit(state) and !state.updating_buttons;
    }

    pub fn canAdvanceReactionTimer(state: Snapshot) bool {
        return !state.reaction_pending_start and
            !state.hasPopupMenu() and
            !state.worker_active;
    }

    pub fn canDispatchHostCommand(state: Snapshot) bool {
        return !state.hasPopupMenu();
    }

    pub fn requestRestart(state: Snapshot, reaction_queued: bool) RestartDecision {
        if (state.lifecycle.isQuitting()) return .reject;
        if (state.updating_views) return .updating_views;
        if (!state.managerBlocking()) {
            if (state.reactions_running or reaction_queued) return .reactions_busy;
            if (state.worker_active or state.queue_busy or state.hasAnyModal() or state.hasPopupMenu()) return .busy;
        }
        return .allow;
    }

    pub fn showPalette(state: Snapshot, from_shortcut: bool) ShowPaletteDecision {
        if (state.lifecycle.isQuitting() or state.hasPopupMenu()) return .reject;
        if (state.reactions_running) return .present_reaction;
        if (state.managerBlocking()) return .recall_manager;
        if (state.hasAppModal()) return .recall_modal;
        if (state.worker_active or (state.queue_active and !from_shortcut)) return .reject;
        return .allow;
    }

    pub fn showInformation(state: Snapshot, requires_activate: bool) InfoDecision {
        if (state.lifecycle.isQuitting() or state.hasAnyModal() or state.hasPopupMenu() or state.manager_editing)
            return .reject;
        if (canEdit(state)) return .allow_activate;
        return if (requires_activate) .reject else .allow_background;
    }

    pub fn shortcutHook(state: Snapshot, action: shortcuts.Action) HookDecision {
        const needs_browser = action != .stop and action != .palette;
        const app_modal = state.hasAppModal();
        const suspended = state.lifecycle.isQuitting() or state.hasPopupMenu() or (app_modal and !state.shortcut_editor_away);
        return .{
            .suspended = suspended,
            .browser_allowed = needs_browser and !suspended and !app_modal and !state.managerBlocking(),
            .stoppable = !suspended and !app_modal and (state.queue_busy or state.reactions_running or state.worker_active),
        };
    }

    pub fn shortcutAllowed(state: Snapshot, action: shortcuts.Action) bool {
        return !state.lifecycle.isQuitting() and
            !state.hasAnyModal() and
            !state.hasPopupMenu() and
            !state.updating_views and
            (action == .palette or !state.managerBlocking());
    }

    pub fn shortcutDispatch(state: Snapshot, action: shortcuts.Action) ShortcutDispatchDecision {
        if (state.lifecycle.isQuitting()) return .reject;
        if (state.hasAppModal()) {
            return if (action == .palette and state.shortcut_editor_away) .recall_shortcut_editor else .reject;
        }
        if (state.managerBlocking()) {
            return if (action == .palette) .recall_manager else .reject;
        }
        if (!shortcutAllowed(state, action)) return .reject;
        if (action == .palette and state.reactions_running) return .present_reaction;
        return .allow;
    }

    pub fn menuOpen(state: Snapshot, is_tray: bool) GateDecision {
        if (is_tray and !state.lifecycle.isQuitting() and !state.hasPopupMenu()) {
            if (state.managerBlocking()) return .recall_manager;
            if (state.hasAppModal()) return .recall_modal;
        }
        if (!canStartEdit(state) or state.worker_stopping) return .reject;
        return .allow;
    }

    pub fn quit(state: Snapshot) GateDecision {
        if (state.lifecycle.isQuitting()) return .reject;
        if (state.managerBlocking()) return .recall_manager;
        if (state.hasAppModal()) return .recall_modal;
        return .allow;
    }

    pub fn presentExisting(state: Snapshot) GateDecision {
        if (state.lifecycle.isQuitting()) return .reject;
        if (state.reactions_running or state.input_cancelling or state.worker_active or
            state.queue_busy or state.updating_views or state.hasPopupMenu())
            return .busy_notice;
        if (state.managerBlocking()) return .recall_manager;
        if (state.hasAppModal()) return .recall_modal;
        return .allow;
    }

    pub fn canFinishQuit(state: Snapshot) bool {
        return !state.lifecycle.isSessionEnded() and
            state.lifecycle.isQuitting() and
            !state.worker_active and
            !state.worker_stopping and
            !state.queue_active and
            !state.hasAnyModal() and
            !state.hasPopupMenu();
    }
};

test "LoopScope restores previous nested loop kind cleanly across RAII enter/exit" {
    try @import("test_mode.zig").requireHeadless();
    const t = std.testing;
    var scope: LoopScope = .{};
    try t.expect(!scope.isActive());
    const outer = scope.enter(.modal_dialog);
    try t.expect(scope.isModal());
    try t.expect(!scope.isPopupMenu());
    {
        const inner = scope.enter(.confirm_box);
        try t.expect(scope.isConfirming());
        try t.expectEqual(@as(u8, 2), scope.depth);
        inner.end();
    }
    try t.expectEqual(NestedLoop.modal_dialog, scope.kind);
    try t.expectEqual(@as(u8, 1), scope.depth);
    outer.end();
    try t.expectEqual(NestedLoop.none, scope.kind);
    try t.expectEqual(@as(u8, 0), scope.depth);
}

test "InteractionPolicy Cartesian matrix enforces shutdown, modal, popup, and hook invariants across 240 states" {
    try @import("test_mode.zig").requireHeadless();
    const t = std.testing;
    const lifecycles = [_]Lifecycle{ .running, .quitting, .restarting, .session_ended };
    const app_loops = [_]NestedLoop{ .none, .popup_menu, .modal_dialog, .confirm_box, .file_picker };
    const manager_loops = [_]NestedLoop{ .none, .popup_menu, .confirm_box };
    const bools = [_]bool{ false, true };

    var checked: usize = 0;
    for (lifecycles) |lifecycle| {
        for (app_loops) |app_loop| {
            for (manager_loops) |manager_loop| {
                for (bools) |manager_editing| {
                    for (bools) |busy| {
                        checked += 1;
                        const state: Snapshot = .{
                            .lifecycle = lifecycle,
                            .app_loop = app_loop,
                            .manager_loop = manager_loop,
                            .manager_editing = manager_editing,
                            .worker_active = busy,
                            .queue_busy = busy,
                            .reactions_running = busy,
                        };
                        const stop_hook = Policy.shortcutHook(state, .stop);
                        const palette_hook = Policy.shortcutHook(state, .palette);
                        const chat_hook = Policy.shortcutHook(state, .chat_focus);

                        // Invariant 1: Any quitting/restarting/session_ended state suspends hook and rejects all edits/menus/present.
                        if (lifecycle.isQuitting()) {
                            try t.expect(stop_hook.suspended and !stop_hook.browser_allowed and !stop_hook.stoppable);
                            try t.expect(palette_hook.suspended and chat_hook.suspended);
                            try t.expect(!Policy.operationIdle(state));
                            try t.expect(!Policy.canEdit(state));
                            try t.expect(!Policy.canStartEdit(state));
                            try t.expectEqual(GateDecision.reject, Policy.menuOpen(state, true));
                            try t.expectEqual(GateDecision.reject, Policy.menuOpen(state, false));
                            try t.expectEqual(GateDecision.reject, Policy.quit(state));
                            try t.expectEqual(GateDecision.reject, Policy.presentExisting(state));
                        }
                        if (lifecycle.isSessionEnded()) {
                            try t.expect(!Policy.canFinishQuit(state));
                        }

                        // Invariant 2: Any popup menu (App or Management) suspends hook (including Esc) and blocks new menus/edits/finishQuit.
                        if (state.hasPopupMenu()) {
                            try t.expect(stop_hook.suspended and !stop_hook.stoppable);
                            try t.expect(!Policy.operationIdle(state));
                            try t.expect(!Policy.canStartEdit(state));
                            try t.expect(!Policy.shortcutAllowed(state, .palette));
                            try t.expect(!Policy.shortcutAllowed(state, .chat_focus));
                            try t.expectEqual(GateDecision.reject, Policy.menuOpen(state, true));
                            try t.expectEqual(GateDecision.reject, Policy.menuOpen(state, false));
                            try t.expect(!Policy.canFinishQuit(state));
                        }

                        // Invariant 3: Management confirm_box or editing blocks nested menus and suppresses browser shortcut capture.
                        if (state.managerBlocking()) {
                            try t.expect(!chat_hook.browser_allowed);
                            try t.expect(!Policy.canStartEdit(state));
                            try t.expect(!Policy.shortcutAllowed(state, .chat_focus));
                            try t.expect(Policy.menuOpen(state, false) == .reject);
                            if (!lifecycle.isQuitting() and !state.hasPopupMenu()) {
                                try t.expectEqual(GateDecision.recall_manager, Policy.menuOpen(state, true));
                                try t.expectEqual(GateDecision.recall_manager, Policy.quit(state));
                            }
                        }

                        // Invariant 3b: Management confirm_box modal blocks canEdit, canDrain, canFinishQuit, and showInformation.
                        if (manager_loop.isModal()) {
                            try t.expect(!Policy.operationIdle(state));
                            try t.expect(!Policy.canEdit(state));
                            try t.expect(!Policy.canDrain(state));
                            try t.expect(!Policy.canFinishQuit(state));
                            try t.expectEqual(InfoDecision.reject, Policy.showInformation(state, false));
                            try t.expectEqual(InfoDecision.reject, Policy.showInformation(state, true));
                        }

                        // Invariant 4: Hook browser capture never accepts a browser shortcut that shortcutAllowed would discard.
                        if (chat_hook.browser_allowed) {
                            try t.expect(Policy.shortcutAllowed(state, .chat_focus));
                        }

                        // Invariant 5: Centralized showPalette / requestRestart / shortcutDispatch agree with quitting & popup invariants.
                        if (lifecycle.isQuitting()) {
                            try t.expectEqual(RestartDecision.reject, Policy.requestRestart(state, false));
                            try t.expectEqual(ShowPaletteDecision.reject, Policy.showPalette(state, false));
                            try t.expectEqual(ShortcutDispatchDecision.reject, Policy.shortcutDispatch(state, .palette));
                        }
                        if (state.hasPopupMenu()) {
                            try t.expectEqual(ShowPaletteDecision.reject, Policy.showPalette(state, false));
                            try t.expectEqual(InfoDecision.reject, Policy.showInformation(state, false));
                        }
                    }
                }
            }
        }
    }
    try t.expectEqual(@as(usize, 240), checked);

    // Shortcut editor away-from-foreground recall exception: suspended becomes false for palette recall while browser remains false.
    const away_modal: Snapshot = .{
        .app_loop = .modal_dialog,
        .shortcut_editor_away = true,
    };
    const away_hook = Policy.shortcutHook(away_modal, .palette);
    try t.expect(!away_hook.suspended);
    try t.expect(!away_hook.browser_allowed);
    try t.expect(!away_hook.stoppable);

    // V29-13C: Popup menu + ShortcutDialog overlap preserves BOTH modal and popup flags.
    const overlap: Snapshot = .{
        .app_loop = .popup_menu,
        .shortcut_dialog_open = true,
    };
    try t.expect(overlap.hasPopupMenu());
    try t.expect(overlap.hasAppModal());
    try t.expect(overlap.hasAnyModal());
    try t.expect(!Policy.canRevealPaletteAfterInsert(overlap));
    try t.expect(!Policy.canDispatchHostCommand(overlap));

    // V29-13C: Popup menu alone blocks palette reveal after failed insert, and updating_buttons / pending_start gate reactions.
    try t.expect(!Policy.canRevealPaletteAfterInsert(.{ .app_loop = .popup_menu }));
    try t.expect(!Policy.canRevealPaletteAfterInsert(.{ .manager_loop = .popup_menu }));
    try t.expect(Policy.canRevealPaletteAfterInsert(.{}));
    try t.expect(!Policy.canStartPaletteReaction(.{ .updating_buttons = true }));
    try t.expect(Policy.canStartPaletteReaction(.{}));
    try t.expect(!Policy.canAdvanceReactionTimer(.{ .reaction_pending_start = true }));
    try t.expect(!Policy.canAdvanceReactionTimer(.{ .app_loop = .popup_menu }));
    try t.expect(!Policy.canAdvanceReactionTimer(.{ .worker_active = true }));
    try t.expect(Policy.canAdvanceReactionTimer(.{}));
}
