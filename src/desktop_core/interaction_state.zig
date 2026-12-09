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

    pub fn isModal(self: NestedLoop) bool {
        return self == .modal_dialog or self == .confirm_box;
    }
};

pub const LoopScope = struct {
    modal_dialog_depth: u8 = 0,
    confirm_box_depth: u8 = 0,

    fn counterPtr(self: *LoopScope, kind: NestedLoop) *u8 {
        return switch (kind) {
            .none, .popup_menu => unreachable,
            .modal_dialog => &self.modal_dialog_depth,
            .confirm_box => &self.confirm_box_depth,
        };
    }

    pub fn fromKind(kind: NestedLoop) LoopScope {
        return switch (kind) {
            .none, .popup_menu => .{},
            .modal_dialog => .{ .modal_dialog_depth = 1 },
            .confirm_box => .{ .confirm_box_depth = 1 },
        };
    }

    pub fn exit(self: *LoopScope, kind: NestedLoop) void {
        if (kind == .none or kind == .popup_menu) return;
        const ptr = self.counterPtr(kind);
        if (ptr.* > 0) ptr.* -= 1;
    }

    pub fn isModal(self: LoopScope) bool {
        return self.modal_dialog_depth != 0 or self.confirm_box_depth != 0;
    }

    pub fn isBlockingModal(self: LoopScope) bool {
        return self.confirm_box_depth != 0;
    }
};

/// Centralizes lifecycle state, popup menu depth, app/editor nested modal loop ownership,
/// and active modal owner tracking without Win32 dependencies.
/// Uses a fixed-capacity modal-only `ActiveBlockerTable` so non-LIFO releases never corrupt `modal_owner`.
pub const InteractionCoordinator = struct {
    pub const max_blockers: usize = 16;

    pub const ScopeTarget = enum { app, editor };

    const BlockerEntry = struct {
        id: u64,
        scope: ScopeTarget,
        kind: NestedLoop,
        owner: ?usize,
    };

    lifecycle: Lifecycle = .running,
    popup_depth: u8 = 0,
    app_scope: LoopScope = .{},
    editor_scope: LoopScope = .{},
    overflow_app: LoopScope = .{},
    overflow_editor: LoopScope = .{},
    blockers: [max_blockers]?BlockerEntry = @splat(null),
    next_blocker_id: u64 = 1,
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
        id: u64,
        scope: ScopeTarget,
        kind: NestedLoop,

        pub fn end(self: LoopToken) void {
            self.coordinator.releaseBlocker(self.id, self.scope, self.kind);
        }
    };

    fn recomputeScopesAndOwner(self: *InteractionCoordinator) void {
        self.app_scope = self.overflow_app;
        self.editor_scope = self.overflow_editor;
        var earliest_owner: ?usize = null;
        var earliest_id: u64 = std.math.maxInt(u64);
        for (self.blockers) |slot| {
            const entry = slot orelse continue;
            const target = if (entry.scope == .app) &self.app_scope else &self.editor_scope;
            target.counterPtr(entry.kind).* +|= 1;
            if (entry.owner) |h| {
                if (h != 0 and entry.id < earliest_id) {
                    earliest_id = entry.id;
                    earliest_owner = h;
                }
            }
        }
        self.modal_owner = earliest_owner;
    }

    fn enterScope(self: *InteractionCoordinator, scope: ScopeTarget, kind: NestedLoop, owner: ?usize) LoopToken {
        std.debug.assert(kind != .none);
        if (kind == .popup_menu) {
            self.popup_depth +|= 1;
            return .{
                .coordinator = self,
                .id = 0,
                .scope = scope,
                .kind = .popup_menu,
            };
        }
        const id = self.next_blocker_id;
        self.next_blocker_id +%= 1;
        if (self.next_blocker_id == 0) self.next_blocker_id = 1;
        var inserted = false;
        for (&self.blockers) |*slot| {
            if (slot.* == null) {
                slot.* = .{ .id = id, .scope = scope, .kind = kind, .owner = owner };
                inserted = true;
                break;
            }
        }
        if (!inserted) {
            // Preserve overflow depth across subsequent `recomputeScopesAndOwner()` passes.
            const overflow = if (scope == .app) &self.overflow_app else &self.overflow_editor;
            overflow.counterPtr(kind).* +|= 1;
        }
        self.recomputeScopesAndOwner();
        return .{
            .coordinator = self,
            .id = if (inserted) id else 0,
            .scope = scope,
            .kind = kind,
        };
    }

    fn releaseBlocker(self: *InteractionCoordinator, id: u64, scope: ScopeTarget, kind: NestedLoop) void {
        if (kind == .popup_menu) {
            if (self.popup_depth > 0) self.popup_depth -= 1;
            return;
        }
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
        const overflow = if (scope == .app) &self.overflow_app else &self.overflow_editor;
        overflow.exit(kind);
        self.recomputeScopesAndOwner();
    }

    pub fn enter(self: *InteractionCoordinator, kind: NestedLoop, owner: ?usize) LoopToken {
        return self.enterScope(.app, kind, owner);
    }

    pub fn enterEditor(self: *InteractionCoordinator, kind: NestedLoop, owner: ?usize) LoopToken {
        return self.enterScope(.editor, kind, owner);
    }

    pub fn notifyPopup(self: *InteractionCoordinator, entering: bool) bool {
        if (entering) {
            self.popup_depth +|= 1;
            return false;
        }
        if (self.popup_depth > 0) self.popup_depth -= 1;
        return !self.hasPopupMenu();
    }

    pub fn hasPopupMenu(self: *const InteractionCoordinator) bool {
        return self.popup_depth != 0;
    }

    pub fn isModal(self: *const InteractionCoordinator) bool {
        return self.app_scope.isModal() or self.editor_scope.isModal();
    }

    pub fn activeModalOwner(self: *const InteractionCoordinator, fallback: ?usize) ?usize {
        if (self.modal_owner) |h| if (h != 0) return h;
        if (fallback) |h| if (h != 0) return h;
        return null;
    }
};

pub const Snapshot = struct {
    lifecycle: Lifecycle = .running,
    popup_menu_open: bool = false,
    app_scope: LoopScope = .{},
    editor_scope: LoopScope = .{},
    worker_active: bool = false,
    worker_stopping: bool = false,
    queue_busy: bool = false,
    queue_active: bool = false,
    reactions_running: bool = false,
    reaction_pending_start: bool = false,
    updating_buttons: bool = false,
    updating_views: bool = false,
    handoff_active: bool = false,
    key_capture_active: bool = false,
    has_unsaved_shortcuts: bool = false,

    pub fn hasPopupMenu(self: Snapshot) bool {
        return self.popup_menu_open;
    }

    pub fn hasAppModal(self: Snapshot) bool {
        return self.app_scope.isModal();
    }

    pub fn hasEditorModal(self: Snapshot) bool {
        return self.editor_scope.isModal();
    }

    pub fn hasEditorConfirmModal(self: Snapshot) bool {
        return self.editor_scope.isBlockingModal();
    }

    pub fn hasAnyModal(self: Snapshot) bool {
        return self.hasAppModal() or self.hasEditorModal();
    }

    pub fn editorBlocking(self: Snapshot) bool {
        return self.hasEditorModal();
    }
};

pub const HookDecision = struct {
    suspended: bool,
    browser_allowed: bool,
    stoppable: bool,
};

pub const GateDecision = enum {
    allow,
    recall_editor,
    recall_modal,
    recall_shortcuts,
    busy_notice,
    reject,
};

pub const RestartDecision = enum {
    allow,
    recall_editor,
    recall_modal,
    recall_shortcuts,
    reject,
    updating_views,
    reactions_busy,
    busy,
};

pub const ShowPaletteDecision = enum {
    allow,
    recall_editor,
    recall_modal,
    present_reaction,
    reject,
};

pub const ShortcutDispatchDecision = enum {
    allow,
    recall_modal,
    recall_editor,
    present_reaction,
    reject,
};

pub const Policy = struct {
    /// Canonical blocker priority shared across all top-level Policy gates.
    pub const Blocker = enum {
        quitting,
        popup_menu,
        editor_blocking,
        app_modal,
    };

    pub fn resolveBlocker(state: Snapshot) ?Blocker {
        if (state.lifecycle.isQuitting()) return .quitting;
        if (state.hasPopupMenu()) return .popup_menu;
        if (state.editorBlocking()) return .editor_blocking;
        if (state.hasAppModal()) return .app_modal;
        return null;
    }

    pub fn operationIdle(state: Snapshot) bool {
        return !state.lifecycle.isQuitting() and
            !state.hasAppModal() and
            !state.hasEditorConfirmModal() and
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
        return canEdit(state) and !state.editorBlocking();
    }

    pub fn paletteOperationsAllowed(state: Snapshot) bool {
        return operationIdle(state) and !state.editorBlocking();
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
        if (resolveBlocker(state)) |blocker| return switch (blocker) {
            .quitting => unreachable,
            .popup_menu => .busy,
            .editor_blocking => .recall_editor,
            .app_modal => .recall_modal,
        };
        if (state.reactions_running or reaction_queued) return .reactions_busy;
        if (state.worker_active or state.queue_busy) return .busy;
        if (state.has_unsaved_shortcuts) return .recall_shortcuts;
        return .allow;
    }

    pub fn showPalette(state: Snapshot, from_shortcut: bool) ShowPaletteDecision {
        if (resolveBlocker(state)) |blocker| return switch (blocker) {
            .quitting, .popup_menu => .reject,
            .editor_blocking => .recall_editor,
            .app_modal => .recall_modal,
        };
        if (state.handoff_active) return .reject;
        if (state.reactions_running) return .present_reaction;
        if (state.worker_active or (state.queue_active and !from_shortcut)) return .reject;
        return .allow;
    }

    pub fn shortcutHook(state: Snapshot, action: shortcuts.Action) HookDecision {
        const needs_browser = action != .stop and action != .palette;
        const app_modal = state.hasAppModal();
        // Allow `.palette` through when only an app modal is active so `shortcutDispatch`
        // can recall the modal to the foreground (`.recall_modal`).
        const suspended = state.lifecycle.isQuitting() or
            state.hasPopupMenu() or
            state.handoff_active or
            state.key_capture_active or
            (app_modal and action != .palette);
        return .{
            .suspended = suspended,
            .browser_allowed = needs_browser and !suspended and !app_modal and !state.editorBlocking(),
            .stoppable = !suspended and !app_modal and (state.queue_busy or state.reactions_running or state.worker_active),
        };
    }

    fn blockerToGate(blocker: Blocker, popup_decision: GateDecision) GateDecision {
        return switch (blocker) {
            .quitting => .reject,
            .popup_menu => popup_decision,
            .editor_blocking => .recall_editor,
            .app_modal => .recall_modal,
        };
    }

    pub fn shortcutAllowed(state: Snapshot, action: shortcuts.Action) bool {
        return !state.lifecycle.isQuitting() and
            !state.handoff_active and
            !state.key_capture_active and
            !state.hasAppModal() and
            !state.hasEditorConfirmModal() and
            !state.hasPopupMenu() and
            !state.updating_views and
            (action == .palette or !state.editorBlocking());
    }

    pub fn shortcutDispatch(state: Snapshot, action: shortcuts.Action) ShortcutDispatchDecision {
        if (state.key_capture_active) return .reject;
        if (resolveBlocker(state)) |blocker| return switch (blocker) {
            .quitting, .popup_menu => .reject,
            .editor_blocking => if (action == .palette) .recall_editor else .reject,
            .app_modal => if (action == .palette) .recall_modal else .reject,
        };
        if (state.updating_views or state.handoff_active) return .reject;
        if (action == .palette and state.reactions_running) return .present_reaction;
        // Reject `.palette` while a non-shortcut worker job (`reaction_context`, `resolve_channel`,
        // `detect_profile`, `palette_insert`) is in flight so it cannot enqueue into `app.queue`
        // and silently cancel the running operation.
        if (action == .palette and state.worker_active and !state.queue_busy) return .reject;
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
                if (state.editorBlocking()) return .recall_editor;
                if (state.hasAppModal()) return .recall_modal;
            },
            else => return blockerToGate(blocker, .allow),
        };
        if (state.has_unsaved_shortcuts) return .recall_shortcuts;
        return .allow;
    }

    pub fn presentExisting(state: Snapshot) GateDecision {
        if (state.lifecycle.isQuitting()) return .reject;
        if (state.reactions_running or state.worker_active or state.handoff_active or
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
    var coord: InteractionCoordinator = .{};
    try t.expect(!coord.isModal());
    const tok_modal = coord.enter(.modal_dialog, 0x100);
    try t.expect(coord.isModal());
    try t.expect(!coord.hasPopupMenu());
    try t.expect(!Policy.shortcutAllowed(.{ .handoff_active = true }, .palette));
    try t.expect(!Policy.shortcutAllowed(.{ .key_capture_active = true }, .palette));
    try t.expectEqual(GateDecision.busy_notice, Policy.presentExisting(.{ .handoff_active = true }));
    try t.expectEqual(ShowPaletteDecision.recall_modal, Policy.showPalette(.{
        .app_scope = LoopScope.fromKind(.modal_dialog),
        .reactions_running = true,
    }, false));
    try t.expectEqual(@as(?usize, 0x100), coord.activeModalOwner(0x300));
    {
        const tok_popup = coord.enter(.popup_menu, 0x999);
        // Popup inside modal keeps both modal_owner and isModal() intact.
        try t.expectEqual(@as(?usize, 0x100), coord.modal_owner);
        try t.expect(coord.app_scope.isModal() and coord.hasPopupMenu());
        {
            const tok_confirm = coord.enter(.confirm_box, 0x888);
            try t.expect(coord.app_scope.isBlockingModal());
            try t.expect(coord.app_scope.isModal() and coord.hasPopupMenu());
            tok_confirm.end();
        }
        try t.expect(!coord.app_scope.isBlockingModal());
        tok_popup.end();
    }
    try t.expect(coord.app_scope.isModal() and !coord.hasPopupMenu());
    tok_modal.end();
    try t.expectEqual(@as(?usize, 0x300), coord.activeModalOwner(0x300));
    try t.expectEqual(@as(?usize, null), coord.activeModalOwner(null));
    // Single ownership of lifecycle and editor_scope on InteractionCoordinator.
    {
        const mgr_guard = coord.enterEditor(.popup_menu, null);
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

test "InteractionPolicy Cartesian matrix enforces shutdown, modal, popup, and hook invariants across 128 states" {
    const t = std.testing;
    const lifecycles = [_]Lifecycle{ .running, .quitting, .restarting, .session_ended };
    const app_loops = [_]NestedLoop{ .none, .popup_menu, .modal_dialog, .confirm_box };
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
                        .popup_menu_open = app_loop == .popup_menu or manager_loop == .popup_menu,
                        .app_scope = LoopScope.fromKind(app_loop),
                        .editor_scope = LoopScope.fromKind(manager_loop),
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
                    if (state.editorBlocking()) {
                        try t.expect(!chat_hook.browser_allowed);
                        try t.expect(!Policy.canStartEdit(state));
                        try t.expect(!Policy.shortcutAllowed(state, .chat_focus));
                        try t.expect(Policy.menuOpen(state, false) == .reject);
                        try t.expect(!Policy.canDrain(state));
                        try t.expect(!Policy.canFinishQuit(state));
                        if (!lifecycle.isQuitting()) {
                            try t.expectEqual(GateDecision.recall_editor, Policy.quit(state));
                            if (!state.hasPopupMenu()) {
                                try t.expectEqual(GateDecision.recall_editor, Policy.menuOpen(state, true));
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
    try t.expectEqual(@as(usize, 128), checked);

    // Popup menu + app modal overlap preserves BOTH modal and popup flags,
    // recalls modal on quit, and rejects shortcutDispatch consistently with shortcutHook.
    const overlap: Snapshot = .{
        .popup_menu_open = true,
        .app_scope = LoopScope.fromKind(.modal_dialog),
    };
    try t.expect(overlap.hasPopupMenu());
    try t.expect(overlap.hasAppModal());
    try t.expect(overlap.hasAnyModal());
    try t.expectEqual(GateDecision.recall_modal, Policy.quit(overlap));
    try t.expectEqual(ShortcutDispatchDecision.reject, Policy.shortcutDispatch(overlap, .palette));
    try t.expect(!Policy.canRevealPaletteAfterInsert(overlap));
    try t.expect(!Policy.canDispatchHostCommand(overlap));

    // V29-13C / V53: Popup menu alone blocks palette reveal after failed insert, and modal_dialog gates reactions/drain/restart.
    try t.expect(!Policy.canRevealPaletteAfterInsert(.{ .popup_menu_open = true }));
    try t.expect(Policy.canRevealPaletteAfterInsert(.{}));
    try t.expect(!Policy.canStartPaletteReaction(.{ .updating_buttons = true }));
    try t.expect(Policy.canStartPaletteReaction(.{}));
    try t.expect(!Policy.canAdvanceReactionTimer(.{ .reaction_pending_start = true }));
    try t.expect(!Policy.canAdvanceReactionTimer(.{ .popup_menu_open = true }));
    try t.expect(!Policy.canAdvanceReactionTimer(.{ .app_scope = LoopScope.fromKind(.modal_dialog) }));
    try t.expect(!Policy.canAdvanceReactionTimer(.{ .editor_scope = LoopScope.fromKind(.modal_dialog) }));
    try t.expect(!Policy.canAdvanceReactionTimer(.{ .worker_active = true }));
    try t.expect(!Policy.canAdvanceReactionTimer(.{ .handoff_active = true }));
    try t.expect(!Policy.canAdvanceReactionTimer(.{ .lifecycle = .quitting }));
    try t.expect(Policy.canAdvanceReactionTimer(.{}));
    try t.expect(!Policy.canDrain(.{ .editor_scope = LoopScope.fromKind(.modal_dialog) }));
    try t.expect(Policy.shouldCancelQueueOnBlockedDrain(.{ .editor_scope = LoopScope.fromKind(.modal_dialog) }));
    // Non-shortcut worker activity rejects `.palette` while shortcut-queue worker activity allows chaining.
    try t.expectEqual(ShortcutDispatchDecision.reject, Policy.shortcutDispatch(.{ .worker_active = true, .queue_busy = false }, .palette));
    try t.expectEqual(ShortcutDispatchDecision.allow, Policy.shortcutDispatch(.{ .worker_active = true, .queue_busy = true }, .palette));
    // V45 29A: handoff_active suspends shortcutHook consistently with shortcutDispatch.
    const handoff_hook = Policy.shortcutHook(.{ .handoff_active = true, .reactions_running = true }, .chat_focus);
    try t.expect(handoff_hook.suspended and !handoff_hook.browser_allowed and !handoff_hook.stoppable);
    // V39 23A / V53: Policy.requestRestart surfaces manager/modal recall directly via unified modal_dialog scopes.
    try t.expectEqual(RestartDecision.recall_editor, Policy.requestRestart(.{ .editor_scope = LoopScope.fromKind(.modal_dialog) }, false));
    try t.expectEqual(RestartDecision.recall_modal, Policy.requestRestart(.{ .app_scope = LoopScope.fromKind(.modal_dialog) }, false));
}

test "V54 M3: ActiveBlockerTable preserves modal_owner across non-LIFO releases" {
    const t = std.testing;
    var coord: InteractionCoordinator = .{};

    const outer = coord.enter(.modal_dialog, 0x100);
    try t.expectEqual(@as(?usize, 0x100), coord.activeModalOwner(null));
    try t.expectEqual(@as(u8, 1), coord.app_scope.modal_dialog_depth);

    const inner = coord.enterEditor(.confirm_box, 0x200);
    try t.expectEqual(@as(?usize, 0x100), coord.activeModalOwner(null));
    try t.expectEqual(@as(u8, 1), coord.editor_scope.confirm_box_depth);

    // Non-LIFO release: outer closes while inner confirm_box is still active.
    outer.end();
    try t.expectEqual(@as(u8, 0), coord.app_scope.modal_dialog_depth);
    try t.expectEqual(@as(u8, 1), coord.editor_scope.confirm_box_depth);
    try t.expectEqual(@as(?usize, 0x200), coord.activeModalOwner(null));

    inner.end();
    try t.expectEqual(@as(u8, 0), coord.editor_scope.confirm_box_depth);
    try t.expectEqual(@as(?usize, null), coord.activeModalOwner(null));
}

test "InteractionCoordinator preserves overflow depth past 16 blockers and Policy allows palette recall_modal" {
    const t = std.testing;
    var coord: InteractionCoordinator = .{};
    var tokens: [18]InteractionCoordinator.LoopToken = undefined;
    for (&tokens, 0..) |*tok, i| {
        tok.* = coord.enter(.modal_dialog, 0x1000 + i);
    }
    try t.expectEqual(@as(u8, 18), coord.app_scope.modal_dialog_depth);
    // Releasing an in-table blocker must preserve the 2 overflowed blockers.
    tokens[0].end();
    try t.expectEqual(@as(u8, 17), coord.app_scope.modal_dialog_depth);
    for (tokens[1..]) |tok| tok.end();
    try t.expectEqual(@as(u8, 0), coord.app_scope.modal_dialog_depth);
    try t.expectEqual(@as(?usize, null), coord.activeModalOwner(null));

    // App modal alone must not suspend `.palette` in shortcutHook so shortcutDispatch reaches `.recall_modal`.
    const app_modal: Snapshot = .{ .app_scope = LoopScope.fromKind(.modal_dialog) };
    try t.expect(!Policy.shortcutHook(app_modal, .palette).suspended);
    try t.expect(Policy.shortcutHook(app_modal, .chat_focus).suspended);
    try t.expectEqual(ShortcutDispatchDecision.recall_modal, Policy.shortcutDispatch(app_modal, .palette));
    // Key capture suspends both hook and dispatch uniformly.
    const capturing: Snapshot = .{ .key_capture_active = true };
    try t.expect(Policy.shortcutHook(capturing, .palette).suspended);
    try t.expectEqual(ShortcutDispatchDecision.reject, Policy.shortcutDispatch(capturing, .palette));
    // Unsaved shortcuts gate both quit and requestRestart through Policy without ad-hoc host checks.
    const unsaved: Snapshot = .{ .has_unsaved_shortcuts = true };
    try t.expectEqual(GateDecision.recall_shortcuts, Policy.quit(unsaved));
    try t.expectEqual(RestartDecision.recall_shortcuts, Policy.requestRestart(unsaved, false));
    // Unified `notifyPopup` shares a single popup depth counter and signals release on transition to 0.
    try t.expect(!coord.notifyPopup(true));
    try t.expect(!coord.notifyPopup(true));
    try t.expect(!coord.notifyPopup(false));
    try t.expect(coord.notifyPopup(false));
}
