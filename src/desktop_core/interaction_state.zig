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

    pub fn isModal(self: NestedLoop) bool {
        return self == .modal_dialog or self == .confirm_box or self == .file_picker;
    }
};

pub const LoopScope = struct {
    popup_menu_depth: u8 = 0,
    modal_dialog_depth: u8 = 0,
    confirm_box_depth: u8 = 0,
    file_picker_depth: u8 = 0,
    menu_loop_depth: u8 = 0,

    pub const Guard = struct {
        scope: *LoopScope,
        kind: NestedLoop,

        pub fn end(self: Guard) void {
            self.scope.exit(self.kind);
        }
    };

    fn counterPtr(self: *LoopScope, kind: NestedLoop) *u8 {
        return switch (kind) {
            .none => unreachable,
            .popup_menu => &self.popup_menu_depth,
            .modal_dialog => &self.modal_dialog_depth,
            .confirm_box => &self.confirm_box_depth,
            .file_picker => &self.file_picker_depth,
        };
    }

    pub fn fromKind(kind: NestedLoop) LoopScope {
        return switch (kind) {
            .none => .{},
            .popup_menu => .{ .popup_menu_depth = 1 },
            .modal_dialog => .{ .modal_dialog_depth = 1 },
            .confirm_box => .{ .confirm_box_depth = 1 },
            .file_picker => .{ .file_picker_depth = 1 },
        };
    }

    pub fn enter(self: *LoopScope, kind: NestedLoop) Guard {
        std.debug.assert(kind != .none);
        self.counterPtr(kind).* +|= 1;
        return .{ .scope = self, .kind = kind };
    }

    pub fn exit(self: *LoopScope, kind: NestedLoop) void {
        if (kind == .none) return;
        const ptr = self.counterPtr(kind);
        if (ptr.* > 0) ptr.* -= 1;
    }

    pub fn enterMenuLoop(self: *LoopScope) void {
        self.menu_loop_depth +|= 1;
    }

    pub fn leaveMenuLoop(self: *LoopScope) void {
        if (self.menu_loop_depth > 0) self.menu_loop_depth -= 1;
    }

    pub fn isPopupMenu(self: LoopScope) bool {
        return self.popup_menu_depth != 0 or self.menu_loop_depth != 0;
    }

    pub fn isModal(self: LoopScope) bool {
        return self.modal_dialog_depth != 0 or self.confirm_box_depth != 0 or self.file_picker_depth != 0;
    }

    pub fn isBlockingModal(self: LoopScope) bool {
        return self.confirm_box_depth != 0 or self.file_picker_depth != 0;
    }

    pub fn isConfirming(self: LoopScope) bool {
        return self.confirm_box_depth != 0;
    }
};

/// Centralizes lifecycle state, app/manager nested modal/menu loop ownership,
/// and active modal owner tracking without Win32 dependencies.
/// Uses a fixed-capacity `ActiveBlockerTable` so non-LIFO releases never corrupt `modal_owner`.
pub const InteractionCoordinator = struct {
    pub const max_blockers: usize = 16;

    pub const ScopeTarget = enum { app, manager };

    const BlockerEntry = struct {
        id: u32,
        scope: ScopeTarget,
        kind: NestedLoop,
        owner: ?usize,
    };

    lifecycle: Lifecycle = .running,
    app_scope: LoopScope = .{},
    manager_scope: LoopScope = .{},
    blockers: [max_blockers]?BlockerEntry = @splat(null),
    next_blocker_id: u32 = 1,
    modal_owner: ?usize = null,
    handoff_active: bool = false,

    pub const HandoffGuard = struct {
        coordinator: *InteractionCoordinator,
        prev: bool,

        pub fn end(self: HandoffGuard) void {
            self.coordinator.handoff_active = self.prev;
        }
    };

    pub fn enterHandoff(self: *InteractionCoordinator) HandoffGuard {
        const prev = self.handoff_active;
        self.handoff_active = true;
        return .{ .coordinator = self, .prev = prev };
    }

    pub fn isQuitting(self: *const InteractionCoordinator) bool {
        return self.lifecycle.isQuitting();
    }

    pub fn isRestarting(self: *const InteractionCoordinator) bool {
        return self.lifecycle == .restarting;
    }

    pub fn isSessionEnded(self: *const InteractionCoordinator) bool {
        return self.lifecycle == .session_ended;
    }

    pub fn setLifecycle(self: *InteractionCoordinator, next: Lifecycle) void {
        self.lifecycle = next;
    }

    pub const LoopToken = struct {
        coordinator: *InteractionCoordinator,
        id: u32,
        scope: ScopeTarget,
        kind: NestedLoop,

        pub fn end(self: LoopToken) void {
            self.coordinator.releaseBlocker(self.id, self.scope, self.kind);
        }
    };

    fn recomputeScopesAndOwner(self: *InteractionCoordinator) void {
        const app_menu = self.app_scope.menu_loop_depth;
        const mgr_menu = self.manager_scope.menu_loop_depth;
        self.app_scope = .{ .menu_loop_depth = app_menu };
        self.manager_scope = .{ .menu_loop_depth = mgr_menu };
        var earliest_owner: ?usize = null;
        var earliest_id: u32 = std.math.maxInt(u32);
        for (self.blockers) |slot| {
            const entry = slot orelse continue;
            const target = if (entry.scope == .app) &self.app_scope else &self.manager_scope;
            target.counterPtr(entry.kind).* +|= 1;
            if (entry.kind.isModal()) {
                if (entry.owner) |h| {
                    if (h != 0 and entry.id < earliest_id) {
                        earliest_id = entry.id;
                        earliest_owner = h;
                    }
                }
            }
        }
        self.modal_owner = earliest_owner;
    }

    fn enterScope(self: *InteractionCoordinator, scope: ScopeTarget, kind: NestedLoop, owner: ?usize) LoopToken {
        std.debug.assert(kind != .none);
        const id = self.next_blocker_id;
        self.next_blocker_id +|= 1;
        if (self.next_blocker_id == 0) self.next_blocker_id = 1;
        var inserted = false;
        for (&self.blockers) |*slot| {
            if (slot.* == null) {
                slot.* = .{ .id = id, .scope = scope, .kind = kind, .owner = owner };
                inserted = true;
                break;
            }
        }
        if (inserted) {
            self.recomputeScopesAndOwner();
        } else {
            // Fallback if table saturates (>16 simultaneous nested loops): still track depth safely.
            const target = if (scope == .app) &self.app_scope else &self.manager_scope;
            target.counterPtr(kind).* +|= 1;
        }
        return .{
            .coordinator = self,
            .id = if (inserted) id else 0,
            .scope = scope,
            .kind = kind,
        };
    }

    fn releaseBlocker(self: *InteractionCoordinator, id: u32, scope: ScopeTarget, kind: NestedLoop) void {
        if (id != 0) {
            for (&self.blockers) |*slot| {
                if (slot.*) |entry| {
                    if (entry.id == id) {
                        slot.* = null;
                        self.recomputeScopesAndOwner();
                        return;
                    }
                }
            }
            return;
        }
        const target = if (scope == .app) &self.app_scope else &self.manager_scope;
        target.exit(kind);
    }

    pub fn enter(self: *InteractionCoordinator, kind: NestedLoop, owner: ?usize) LoopToken {
        return self.enterScope(.app, kind, owner);
    }

    pub fn enterManager(self: *InteractionCoordinator, kind: NestedLoop, owner: ?usize) LoopToken {
        return self.enterScope(.manager, kind, owner);
    }

    pub fn notifyManagerPopup(self: *InteractionCoordinator, entering: bool) bool {
        if (entering) {
            self.manager_scope.enterMenuLoop();
            return false;
        }
        self.manager_scope.leaveMenuLoop();
        return !self.hasPopupMenu();
    }

    pub fn notifyWindowNestedLoop(
        self: *InteractionCoordinator,
        entering: bool,
    ) bool {
        if (entering) {
            self.app_scope.enterMenuLoop();
            return false;
        }
        self.app_scope.leaveMenuLoop();
        return !self.app_scope.isPopupMenu();
    }

    pub fn hasPopupMenu(self: *const InteractionCoordinator) bool {
        return self.app_scope.isPopupMenu() or self.manager_scope.isPopupMenu();
    }

    pub fn isModal(self: *const InteractionCoordinator) bool {
        return self.app_scope.isModal() or self.manager_scope.isModal();
    }

    pub fn activeModalOwner(self: *const InteractionCoordinator, fallback: ?usize) ?usize {
        if (self.modal_owner) |h| if (h != 0) return h;
        if (fallback) |h| if (h != 0) return h;
        return null;
    }
};

pub const Snapshot = struct {
    lifecycle: Lifecycle = .running,
    app_scope: LoopScope = .{},
    manager_scope: LoopScope = .{},
    worker_active: bool = false,
    worker_stopping: bool = false,
    queue_busy: bool = false,
    queue_active: bool = false,
    reactions_running: bool = false,
    reaction_pending_start: bool = false,
    updating_buttons: bool = false,
    updating_views: bool = false,
    manager_refreshing: bool = false,
    shortcut_editor_away: bool = false,
    detecting_profile_on_visible_palette: bool = false,
    handoff_active: bool = false,

    pub fn hasPopupMenu(self: Snapshot) bool {
        return self.app_scope.isPopupMenu() or self.manager_scope.isPopupMenu();
    }

    pub fn hasAppModal(self: Snapshot) bool {
        return self.app_scope.isModal();
    }

    pub fn hasManagerModal(self: Snapshot) bool {
        return self.manager_scope.isModal();
    }

    pub fn hasManagerConfirmModal(self: Snapshot) bool {
        return self.manager_scope.isBlockingModal();
    }

    pub fn hasAnyModal(self: Snapshot) bool {
        return self.hasAppModal() or self.hasManagerModal();
    }

    pub fn managerBlocking(self: Snapshot) bool {
        return self.hasManagerModal();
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
    recall_manager,
    recall_modal,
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

pub const ShortcutDispatchDecision = enum {
    allow,
    recall_shortcut_editor,
    recall_modal,
    recall_manager,
    present_reaction,
    reject,
};

pub const Policy = struct {
    /// Canonical blocker priority shared across all top-level Policy gates.
    pub const Blocker = enum {
        quitting,
        popup_menu,
        manager_blocking,
        app_modal,
    };

    pub fn resolveBlocker(state: Snapshot) ?Blocker {
        if (state.lifecycle.isQuitting()) return .quitting;
        if (state.hasPopupMenu()) return .popup_menu;
        if (state.managerBlocking()) return .manager_blocking;
        if (state.hasAppModal()) return .app_modal;
        return null;
    }

    pub fn operationIdle(state: Snapshot) bool {
        return !state.lifecycle.isQuitting() and
            !state.hasAppModal() and
            !state.hasManagerConfirmModal() and
            !state.hasPopupMenu() and
            !state.handoff_active and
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

    fn canRunWork(state: Snapshot) bool {
        return !state.lifecycle.isQuitting() and
            !state.handoff_active and
            !state.worker_active and
            !state.hasPopupMenu() and
            !state.hasAnyModal();
    }

    pub fn canDrain(state: Snapshot) bool {
        return canRunWork(state) and !state.reactions_running;
    }

    pub fn shouldCancelQueueOnBlockedDrain(state: Snapshot) bool {
        return state.hasAnyModal() and
            !state.worker_active and
            !state.reactions_running and
            !state.lifecycle.isQuitting() and
            !state.hasPopupMenu();
    }

    pub fn canStartPaletteInsert(state: Snapshot) bool {
        return paletteOperationsAllowed(state) and !state.updating_buttons and !state.queue_active;
    }

    pub fn canRevealPaletteAfterInsert(state: Snapshot) bool {
        return resolveBlocker(state) == null;
    }

    pub fn canStartPaletteReaction(state: Snapshot) bool {
        return canStartEdit(state) and !state.updating_buttons;
    }

    pub fn canAdvanceReactionTimer(state: Snapshot) bool {
        return canRunWork(state) and !state.reaction_pending_start;
    }

    pub fn canDispatchHostCommand(state: Snapshot) bool {
        return !state.hasPopupMenu();
    }

    pub fn requestRestart(state: Snapshot, reaction_queued: bool) RestartDecision {
        if (state.lifecycle.isQuitting()) return .reject;
        if (state.updating_views) return .updating_views;
        if (resolveBlocker(state)) |blocker| switch (blocker) {
            .quitting => return .reject,
            .popup_menu => return .busy,
            .manager_blocking => return .recall_manager,
            .app_modal => return .recall_modal,
        };
        if (state.reactions_running or reaction_queued) return .reactions_busy;
        if (state.worker_active or state.queue_busy) return .busy;
        return .allow;
    }

    pub fn showPalette(state: Snapshot, from_shortcut: bool) ShowPaletteDecision {
        if (state.lifecycle.isQuitting() or state.hasPopupMenu() or state.handoff_active) return .reject;
        if (state.reactions_running) return .present_reaction;
        if (resolveBlocker(state)) |blocker| return switch (blocker) {
            .quitting, .popup_menu => .reject,
            .manager_blocking => .recall_manager,
            .app_modal => .recall_modal,
        };
        if (state.worker_active or (state.queue_active and !from_shortcut)) return .reject;
        return .allow;
    }

    pub fn shortcutHook(state: Snapshot, action: shortcuts.Action) HookDecision {
        const needs_browser = action != .stop and action != .palette;
        const app_modal = state.hasAppModal();
        const suspended = state.lifecycle.isQuitting() or
            state.hasPopupMenu() or
            state.handoff_active or
            (app_modal and !state.shortcut_editor_away);
        return .{
            .suspended = suspended,
            .browser_allowed = needs_browser and !suspended and !app_modal and !state.managerBlocking(),
            .stoppable = !suspended and !app_modal and (state.queue_busy or state.reactions_running or state.worker_active),
        };
    }

    fn blockerToGate(blocker: Blocker, popup_decision: GateDecision) GateDecision {
        return switch (blocker) {
            .quitting => .reject,
            .popup_menu => popup_decision,
            .manager_blocking => .recall_manager,
            .app_modal => .recall_modal,
        };
    }

    pub fn shortcutAllowed(state: Snapshot, action: shortcuts.Action) bool {
        return !state.lifecycle.isQuitting() and
            !state.handoff_active and
            !state.hasAppModal() and
            !state.hasManagerConfirmModal() and
            !state.hasPopupMenu() and
            !state.updating_views and
            (action == .palette or !state.managerBlocking());
    }

    pub fn shortcutDispatch(state: Snapshot, action: shortcuts.Action) ShortcutDispatchDecision {
        if (state.lifecycle.isQuitting()) return .reject;
        if (state.hasPopupMenu()) return .reject;
        // Shortcut editor away-from-foreground takes precedence for palette recall.
        if (state.hasAppModal() and state.shortcut_editor_away) {
            return if (action == .palette) .recall_shortcut_editor else .reject;
        }
        if (resolveBlocker(state)) |blocker| return switch (blocker) {
            .quitting, .popup_menu => .reject,
            .manager_blocking => if (action == .palette) .recall_manager else .reject,
            .app_modal => if (action == .palette) .recall_modal else .reject,
        };
        if (state.updating_views or state.handoff_active) return .reject;
        if (action == .palette and state.reactions_running) return .present_reaction;
        if (action == .palette and state.detecting_profile_on_visible_palette) return .reject;
        return .allow;
    }

    pub fn menuOpen(state: Snapshot, is_tray: bool) GateDecision {
        if (is_tray) {
            if (resolveBlocker(state)) |blocker| return blockerToGate(blocker, .reject);
        }
        if (!canStartEdit(state) or state.worker_stopping) return .reject;
        return .allow;
    }

    pub fn quit(state: Snapshot) GateDecision {
        if (resolveBlocker(state)) |blocker| switch (blocker) {
            // Active popup menus are explicitly dismissed via `EndMenu()` inside `quit()`.
            .popup_menu => {
                if (state.managerBlocking()) return .recall_manager;
                if (state.hasAppModal()) return .recall_modal;
            },
            else => return blockerToGate(blocker, .allow),
        };
        return .allow;
    }

    pub fn presentExisting(state: Snapshot) GateDecision {
        if (state.lifecycle.isQuitting()) return .reject;
        if (state.reactions_running or state.worker_active or
            state.queue_busy or state.updating_views or state.hasPopupMenu())
            return .busy_notice;
        if (resolveBlocker(state)) |blocker| return blockerToGate(blocker, .busy_notice);
        return .allow;
    }

    pub fn canFinishQuit(state: Snapshot) bool {
        return !state.lifecycle.isSessionEnded() and
            state.lifecycle.isQuitting() and
            !state.handoff_active and
            !state.worker_active and
            !state.worker_stopping and
            !state.queue_active and
            !state.hasAnyModal() and
            !state.hasPopupMenu();
    }
};

test "LoopScope and InteractionCoordinator preserve heterogeneous nested loops cleanly across RAII enter/exit" {
    const t = std.testing;
    var scope: LoopScope = .{};
    try t.expectEqual(LoopScope{}, scope);
    const outer = scope.enter(.modal_dialog);
    try t.expect(scope.isModal());
    try t.expect(!scope.isPopupMenu());
    {
        const inner = scope.enter(.popup_menu);
        // Independent counters preserve BOTH modal and popup flags simultaneously.
        try t.expect(scope.isModal());
        try t.expect(scope.isPopupMenu());
        try t.expectEqual(LoopScope{ .modal_dialog_depth = 1, .popup_menu_depth = 1 }, scope);
        {
            const confirm = scope.enter(.confirm_box);
            try t.expect(scope.isConfirming());
            try t.expect(scope.isModal());
            try t.expect(scope.isPopupMenu());
            confirm.end();
        }
        try t.expect(!scope.isConfirming());
        inner.end();
    }
    try t.expectEqual(LoopScope{ .modal_dialog_depth = 1 }, scope);
    try t.expect(scope.isModal() and !scope.isPopupMenu());
    outer.end();
    try t.expectEqual(LoopScope{}, scope);

    var coord: InteractionCoordinator = .{};
    try t.expect(!coord.isModal());
    const tok_modal = coord.enter(.modal_dialog, 0x100);
    try t.expect(coord.isModal());
    try t.expect(!Policy.shortcutAllowed(.{ .handoff_active = true }, .palette));
    try t.expectEqual(@as(?usize, 0x100), coord.activeModalOwner(0x300));
    {
        const tok_popup = coord.enter(.popup_menu, 0x999);
        // Popup inside modal keeps both modal_owner and isModal() intact.
        try t.expectEqual(@as(?usize, 0x100), coord.modal_owner);
        try t.expect(coord.app_scope.isModal() and coord.app_scope.isPopupMenu());
        tok_popup.end();
    }
    try t.expect(coord.app_scope.isModal() and !coord.app_scope.isPopupMenu());
    tok_modal.end();
    try t.expectEqual(@as(?usize, 0x300), coord.activeModalOwner(0x300));
    try t.expectEqual(@as(?usize, null), coord.activeModalOwner(null));
    // Single ownership of lifecycle and manager_scope on InteractionCoordinator.
    {
        const mgr_guard = coord.enterManager(.popup_menu, null);
        defer mgr_guard.end();
        try t.expect(coord.hasPopupMenu());
    }
    try t.expect(!coord.hasPopupMenu());
    coord.setLifecycle(.quitting);
    try t.expect(coord.isQuitting() and !coord.isRestarting() and !coord.isSessionEnded());
    coord.setLifecycle(.restarting);
    try t.expect(coord.isQuitting() and coord.isRestarting());
    coord.setLifecycle(.session_ended);
    try t.expect(coord.isQuitting() and coord.isSessionEnded());
}

test "InteractionPolicy Cartesian matrix enforces shutdown, modal, popup, and hook invariants across 160 states" {
    const t = std.testing;
    const lifecycles = [_]Lifecycle{ .running, .quitting, .restarting, .session_ended };
    const app_loops = [_]NestedLoop{ .none, .popup_menu, .modal_dialog, .confirm_box, .file_picker };
    const manager_loops = [_]NestedLoop{ .none, .popup_menu, .modal_dialog, .confirm_box };
    const bools = [_]bool{ false, true };

    var checked: usize = 0;
    for (lifecycles) |lifecycle| {
        for (app_loops) |app_loop| {
            for (manager_loops) |manager_loop| {
                for (bools) |busy| {
                    checked += 1;
                    const state: Snapshot = .{
                        .lifecycle = lifecycle,
                        .app_scope = LoopScope.fromKind(app_loop),
                        .manager_scope = LoopScope.fromKind(manager_loop),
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

                    // Invariant 3: Management confirm_box or modal_dialog (Editor) blocks nested menus, suppresses browser shortcut capture,
                    // and ALWAYS takes precedence over popup menus on quit (never bypassing unsaved edits).
                    if (state.managerBlocking()) {
                        try t.expect(!chat_hook.browser_allowed);
                        try t.expect(!Policy.canStartEdit(state));
                        try t.expect(!Policy.shortcutAllowed(state, .chat_focus));
                        try t.expect(Policy.menuOpen(state, false) == .reject);
                        try t.expect(!Policy.canDrain(state));
                        try t.expect(!Policy.canFinishQuit(state));
                        if (!lifecycle.isQuitting()) {
                            try t.expectEqual(GateDecision.recall_manager, Policy.quit(state));
                            if (!state.hasPopupMenu()) {
                                try t.expectEqual(GateDecision.recall_manager, Policy.menuOpen(state, true));
                            }
                        }
                    } else if (state.hasAppModal() and !lifecycle.isQuitting()) {
                        try t.expectEqual(GateDecision.recall_modal, Policy.quit(state));
                    }

                    // Invariant 3b: Management confirm_box blocks canEdit as well (while Editor modal_dialog allows editor-internal save via canEdit).
                    if (manager_loop == .confirm_box) {
                        try t.expect(!Policy.operationIdle(state));
                        try t.expect(!Policy.canEdit(state));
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
                        try t.expectEqual(ShortcutDispatchDecision.reject, Policy.shortcutDispatch(state, .palette));
                    }
                }
            }
        }
    }
    try t.expectEqual(@as(usize, 160), checked);

    // Shortcut editor away-from-foreground recall exception: suspended becomes false for palette recall while browser remains false.
    const away_modal: Snapshot = .{
        .app_scope = LoopScope.fromKind(.modal_dialog),
        .shortcut_editor_away = true,
    };
    const away_hook = Policy.shortcutHook(away_modal, .palette);
    try t.expect(!away_hook.suspended);
    try t.expect(!away_hook.browser_allowed);
    try t.expect(!away_hook.stoppable);

    // V29-13C / V50 / V53: Popup menu + ShortcutDialog (.modal_dialog) overlap preserves BOTH modal and popup flags,
    // recalls modal on quit, and rejects shortcutDispatch consistently with shortcutHook.
    const overlap: Snapshot = .{
        .app_scope = .{ .popup_menu_depth = 1, .modal_dialog_depth = 1 },
        .shortcut_editor_away = true,
    };
    try t.expect(overlap.hasPopupMenu());
    try t.expect(overlap.hasAppModal());
    try t.expect(overlap.hasAnyModal());
    try t.expectEqual(GateDecision.recall_modal, Policy.quit(overlap));
    try t.expectEqual(ShortcutDispatchDecision.reject, Policy.shortcutDispatch(overlap, .palette));
    try t.expect(!Policy.canRevealPaletteAfterInsert(overlap));
    try t.expect(!Policy.canDispatchHostCommand(overlap));

    // V29-13C / V53: Popup menu alone blocks palette reveal after failed insert, and modal_dialog gates reactions/drain/restart.
    try t.expect(!Policy.canRevealPaletteAfterInsert(.{ .app_scope = LoopScope.fromKind(.popup_menu) }));
    try t.expect(!Policy.canRevealPaletteAfterInsert(.{ .manager_scope = LoopScope.fromKind(.popup_menu) }));
    try t.expect(Policy.canRevealPaletteAfterInsert(.{}));
    try t.expect(!Policy.canStartPaletteReaction(.{ .updating_buttons = true }));
    try t.expect(Policy.canStartPaletteReaction(.{}));
    try t.expect(!Policy.canAdvanceReactionTimer(.{ .reaction_pending_start = true }));
    try t.expect(!Policy.canAdvanceReactionTimer(.{ .app_scope = LoopScope.fromKind(.popup_menu) }));
    try t.expect(!Policy.canAdvanceReactionTimer(.{ .app_scope = LoopScope.fromKind(.modal_dialog) }));
    try t.expect(!Policy.canAdvanceReactionTimer(.{ .manager_scope = LoopScope.fromKind(.modal_dialog) }));
    try t.expect(!Policy.canAdvanceReactionTimer(.{ .worker_active = true }));
    try t.expect(!Policy.canAdvanceReactionTimer(.{ .handoff_active = true }));
    try t.expect(!Policy.canAdvanceReactionTimer(.{ .lifecycle = .quitting }));
    try t.expect(Policy.canAdvanceReactionTimer(.{}));
    try t.expect(!Policy.canDrain(.{ .manager_scope = LoopScope.fromKind(.modal_dialog) }));
    try t.expect(Policy.shouldCancelQueueOnBlockedDrain(.{ .manager_scope = LoopScope.fromKind(.modal_dialog) }));
    // V45 29A: handoff_active suspends shortcutHook consistently with shortcutDispatch.
    const handoff_hook = Policy.shortcutHook(.{ .handoff_active = true, .reactions_running = true }, .chat_focus);
    try t.expect(handoff_hook.suspended and !handoff_hook.browser_allowed and !handoff_hook.stoppable);
    // V39 23A / V53: Policy.requestRestart surfaces manager/modal recall directly via unified modal_dialog scopes.
    try t.expectEqual(RestartDecision.recall_manager, Policy.requestRestart(.{ .manager_scope = LoopScope.fromKind(.modal_dialog) }, false));
    try t.expectEqual(RestartDecision.recall_modal, Policy.requestRestart(.{ .app_scope = LoopScope.fromKind(.modal_dialog) }, false));
}

test "V54 M3: ActiveBlockerTable preserves modal_owner across non-LIFO releases" {
    const t = std.testing;
    var coord: InteractionCoordinator = .{};

    const outer = coord.enter(.modal_dialog, 0x100);
    try t.expectEqual(@as(?usize, 0x100), coord.activeModalOwner(null));
    try t.expectEqual(@as(u8, 1), coord.app_scope.modal_dialog_depth);

    const inner = coord.enterManager(.confirm_box, 0x200);
    try t.expectEqual(@as(?usize, 0x100), coord.activeModalOwner(null));
    try t.expectEqual(@as(u8, 1), coord.manager_scope.confirm_box_depth);

    // Non-LIFO release: outer closes while inner confirm_box is still active.
    outer.end();
    try t.expectEqual(@as(u8, 0), coord.app_scope.modal_dialog_depth);
    try t.expectEqual(@as(u8, 1), coord.manager_scope.confirm_box_depth);
    try t.expectEqual(@as(?usize, 0x200), coord.activeModalOwner(null));

    inner.end();
    try t.expectEqual(@as(u8, 0), coord.manager_scope.confirm_box_depth);
    try t.expectEqual(@as(?usize, null), coord.activeModalOwner(null));
}
