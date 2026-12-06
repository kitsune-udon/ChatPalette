//! Desktop application state, worker job types, submission/reply validation, and runtime reconciliation.
const std = @import("std");
const windows = @import("desktop_win");
const win = windows.api;
const input = @import("input.zig");
const shortcuts = @import("shortcuts.zig");
const operations = @import("operations.zig");
const feedback = @import("reaction_progress.zig");
const StatusTip = @import("status_tip.zig").StatusTip;
const transport = @import("worker_host.zig");
const storage = @import("storage");
const view = @import("palette.zig");
const management = @import("management.zig");
const support = @import("support.zig");
const interaction = @import("desktop_core").interaction_state;
const host_bridge = @import("host_bridge.zig");
const messages = @import("messages.zig");
const window_shell = @import("window_shell.zig");
const frame = transport.protocol;

pub const allocator = windows.heap;
pub const Startup = enum { normal, quiet, smoke };
pub const timer_reaction_feedback = 3;
pub const timer_status_tip = 4;
pub const first_reaction_timer_id = timer_status_tip + 1;
pub const summary_capacity = 600;

const create_waitable_timer_high_resolution: win.DWORD = 0x0000_0002;
const timer_access: win.DWORD = windows.core.SYNCHRONIZE | 0x0002; // TIMER_MODIFY_STATE

pub const ReactionTimer = struct {
    pub const Kind = enum { preparation, send };

    first_id: win.UINT_PTR,
    next_id: win.UINT_PTR,
    armed: ?Armed = null,
    high_res: win.HANDLE = null,
    high_res_active: bool = false,

    const Armed = struct {
        id: win.UINT_PTR,
        kind: Kind,
    };

    pub fn init(first_id: win.UINT_PTR) ReactionTimer {
        return .{ .first_id = first_id, .next_id = first_id };
    }

    pub fn isArmed(self: *const ReactionTimer) bool {
        return self.armed != null;
    }

    pub fn deinit(self: *ReactionTimer, window: win.HWND) void {
        self.cancel(window);
        if (self.high_res) |handle| {
            _ = windows.core.CloseHandle(handle);
            self.high_res = null;
        }
    }

    fn ensureHighRes(self: *ReactionTimer) win.HANDLE {
        if (self.high_res) |handle| return handle;
        const created = win.CreateWaitableTimerExW(null, null, create_waitable_timer_high_resolution, timer_access) orelse
            win.CreateWaitableTimerExW(null, null, 0, timer_access);
        self.high_res = created;
        return created;
    }

    pub fn arm(self: *ReactionTimer, window: win.HWND, kind: Kind, wait_ms: u32) bool {
        return self.armNs(window, kind, @as(u64, wait_ms) * std.time.ns_per_ms);
    }

    pub fn armNs(self: *ReactionTimer, window: win.HWND, kind: Kind, wait_ns: u64) bool {
        self.cancel(window);
        // KillTimer does not remove a WM_TIMER that is already queued.
        const id = self.next_id;
        self.next_id = @max(self.first_id, id +% 1);

        var high_res_armed = false;
        if (kind == .send and wait_ns > 0) {
            if (self.ensureHighRes()) |handle| {
                const ticks: i64 = @intCast(@min(@as(u64, std.math.maxInt(i64)), @max(@as(u64, 1), wait_ns / 100)));
                var due: windows.core.LARGE_INTEGER = .{ .QuadPart = -ticks };
                if (win.SetWaitableTimer(handle, &due, 0, null, null, 0) != 0) {
                    high_res_armed = true;
                }
            }
        }

        const wait_ms: u32 = @intCast(@min(@as(u64, std.math.maxInt(u32) / 2), std.math.divCeil(u64, wait_ns, std.time.ns_per_ms) catch unreachable));
        // Keep a backup WM_TIMER armed so modal loops and WM_TIMER-driven tests continue to work;
        // offset it behind the high-resolution waitable timer so it does not preempt precise wakeups.
        const backup_ms: u32 = if (high_res_armed) wait_ms +| 50 else @max(@as(u32, 1), wait_ms);
        if (window == null or win.SetTimer(window, id, backup_ms, null) == 0) {
            if (high_res_armed) _ = win.CancelWaitableTimer(self.high_res);
            return false;
        }
        self.high_res_active = high_res_armed;
        self.armed = .{ .id = id, .kind = kind };
        return true;
    }

    pub fn cancel(self: *ReactionTimer, window: win.HWND) void {
        if (self.high_res_active) {
            if (self.high_res) |handle| _ = win.CancelWaitableTimer(handle);
            self.high_res_active = false;
        }
        const timer = self.armed orelse return;
        self.armed = null;
        if (window != null) _ = win.KillTimer(window, timer.id);
    }

    pub fn matches(self: ReactionTimer, id: win.UINT_PTR) ?Kind {
        const timer = self.armed orelse return null;
        return if (timer.id == id) timer.kind else null;
    }

    /// One-shot consume for `WM_TIMER`: immediately disarms BOTH the periodic `WM_TIMER` and
    /// any paired high-resolution waitable timer so an early return in the callback can never
    /// cause infinite timer refiring or `MsgWaitForMultipleObjectsEx` spin.
    pub fn consumeMessage(self: *ReactionTimer, window: win.HWND, id: win.UINT_PTR) ?Kind {
        const timer = self.armed orelse return null;
        if (timer.id != id) return null;
        self.cancel(window);
        return timer.kind;
    }

    pub fn waitHandle(self: ReactionTimer) ?win.HANDLE {
        return if (self.high_res_active) self.high_res else null;
    }

    pub fn consumeWaitable(self: *ReactionTimer, window: win.HWND) ?Kind {
        if (!self.high_res_active) return null;
        self.high_res_active = false;
        const timer = self.armed orelse return null;
        self.armed = null;
        if (window != null) _ = win.KillTimer(window, timer.id);
        return timer.kind;
    }
};

// ============================================================================
// Worker Job & Progress Payload Types
// ============================================================================

pub const QueueGen = operations.QueueGen;
pub const ReactionGen = host_bridge.ReactionGen;

pub const ProgressUpdate = struct {
    text: [summary_capacity]u8 = undefined,
    len: usize,
    phase: feedback.Phase,
    revision: u64,
};

/// Queue-generation-scoped target snapshot for palette insert, auto-detect, and channel lookup.
pub const QueueTarget = struct {
    target: win.HWND,
    generation: QueueGen,
    library: u64 = 0,
    foreground: win.HWND = null,
    owner: win.DWORD = 0,

    pub fn matchesTarget(self: QueueTarget, app: *const App) bool {
        return !app.isQuitting() and app.target == self.target and app.queue.generation == self.generation;
    }
};

/// Reaction-generation-scoped origin snapshot for palette/menu reaction launches.
pub const ReactionOrigin = struct {
    target: win.HWND,
    foreground: win.HWND,
    generation: ReactionGen,
    revision: u64,

    pub fn isCurrent(self: ReactionOrigin, app: *const App) bool {
        return !app.isQuitting() and app.target == self.target and app.reactions.generation == self.generation and
            app.reactions.revision == self.revision;
    }
};

pub const Tray = struct {
    installed: bool = false,
    last_tip_hash: ?u64 = null,

    fn tipHash(tip: []const u16) u64 {
        return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(tip));
    }

    fn iconData(window: win.HWND) win.NOTIFYICONDATAW {
        var icon: win.NOTIFYICONDATAW = .{};
        icon.cbSize = @sizeOf(win.NOTIFYICONDATAW);
        icon.hWnd = window;
        icon.uID = 1;
        return icon;
    }

    pub fn formatTip(profile_name: ?[]const u8, dest: []u16) usize {
        const prefix = windows.wide("ChatPalette：");
        @memcpy(dest[0..prefix.len], prefix);
        windows.copyText(dest[prefix.len..], profile_name orelse "配信者未選択");
        return std.mem.indexOfScalar(u16, dest, 0) orelse dest.len;
    }

    pub fn install(self: *Tray, window: win.HWND, callback_message: win.UINT, profile_name: ?[]const u8) void {
        var icon = iconData(window);
        icon.uFlags = windows.NIF_ICON | windows.NIF_TIP | windows.NIF_MESSAGE;
        icon.uCallbackMessage = callback_message;
        icon.hIcon = win.LoadIconW(null, @ptrFromInt(32512));
        const len = formatTip(profile_name, &icon.szTip);
        const added = win.Shell_NotifyIconW(windows.NIM_ADD, &icon) != 0;
        const ok = added or (self.installed and win.Shell_NotifyIconW(windows.NIM_MODIFY, &icon) != 0);
        self.installed = ok;
        if (ok) self.last_tip_hash = tipHash(icon.szTip[0..len]);
    }

    pub fn refresh(self: *Tray, window: win.HWND, profile_name: ?[]const u8) void {
        if (!self.installed) return;
        var tip: [128]u16 = @splat(0);
        const len = formatTip(profile_name, &tip);
        const next_hash = tipHash(tip[0..len]);
        if (self.last_tip_hash == next_hash) return;
        var icon = iconData(window);
        icon.uFlags = windows.NIF_TIP;
        @memcpy(icon.szTip[0..tip.len], &tip);
        if (win.Shell_NotifyIconW(windows.NIM_MODIFY, &icon) != 0) {
            self.last_tip_hash = next_hash;
        }
    }

    pub fn announceBusyRecall(self: *const Tray, window: win.HWND, message: []const u8) bool {
        if (!self.installed) return false;
        var icon = iconData(window);
        icon.uFlags = windows.NIF_INFO;
        windows.copyText(&icon.szInfo, message);
        return win.Shell_NotifyIconW(windows.NIM_MODIFY, &icon) != 0;
    }

    pub fn remove(self: *Tray, window: win.HWND) void {
        if (!self.installed) return;
        var icon = iconData(window);
        _ = win.Shell_NotifyIconW(windows.NIM_DELETE, &icon);
        self.installed = false;
        self.last_tip_hash = null;
    }
};

pub const PaletteTarget = union(enum) {
    active_window,
    previous_target,
    tray,
    shortcut: operations.QueueTicket,

    pub fn finishShortcut(self: *PaletteTarget, succeeded: bool) void {
        if (self.* == .shortcut) self.shortcut.finish(succeeded);
    }

    pub fn deinit(self: *PaletteTarget) void {
        if (self.* == .shortcut) self.shortcut.deinit();
    }
};

pub const DetectSource = enum {
    change_mode,
    show,
};

pub const DetectJob = struct {
    source: DetectSource,
    context: QueueTarget,
    origin: ?win.HWND = null,
};

pub const ResolveChannelPurpose = union(enum) {
    open_dialog: struct {
        origin_scope: []u8,
        return_to_palette: bool,
    },
    verify_for_save: struct {
        editor_window: win.HWND,
        target_id: []u8,
        display_name: []u8,
    },
};

pub const ResolveChannelJob = struct {
    purpose: ResolveChannelPurpose,
    lookup_origin: QueueTarget,
    manager_window: win.HWND,
    editor_generation: u64,

    pub fn deinit(self: *ResolveChannelJob) void {
        switch (self.purpose) {
            .open_dialog => |open| allocator.free(open.origin_scope),
            .verify_for_save => |save| {
                allocator.free(save.target_id);
                allocator.free(save.display_name);
            },
        }
    }
};

pub const ShortcutCommitMode = enum {
    verify_and_insert,
    verify_and_enter,
    chat_focus_and_clear,

    pub fn outcomeState(self: ShortcutCommitMode) frame.State {
        return switch (self) {
            .verify_and_insert => .inserted,
            .verify_and_enter => .enter_sent,
            .chat_focus_and_clear => .cleared,
        };
    }

    pub fn workerMode(self: ShortcutCommitMode) transport.Mode {
        return switch (self) {
            .verify_and_insert => .verify_and_insert,
            .verify_and_enter => .verify_and_enter,
            .chat_focus_and_clear => .chat_focus_and_clear,
        };
    }

    pub fn successNotice(self: ShortcutCommitMode) []const u8 {
        return switch (self) {
            .verify_and_insert => messages.shortcut_inserted_notice,
            .verify_and_enter => messages.shortcut_enter_sent_notice,
            .chat_focus_and_clear => messages.shortcut_cleared_notice,
        };
    }
};

pub const ShortcutStep = union(enum) {
    browser_context,
    page_focus,
    page_hover,
    slot_resolve,
    commit_input: ShortcutCommitMode,
};

pub const ShortcutJob = struct {
    ticket: operations.QueueTicket,
    step: ShortcutStep = .browser_context,
    video: ?operations.VideoId = null,
    page_token: ?operations.PageToken = null,

    pub fn command(self: *const ShortcutJob) operations.Command {
        return self.ticket.command;
    }

    pub fn take(self: *ShortcutJob) ShortcutJob {
        var out = self.*;
        out.ticket = self.ticket.take();
        return out;
    }

    pub fn deinit(self: *ShortcutJob) void {
        self.ticket.deinit();
    }
};

pub const PaletteInsertJob = struct {
    owner: QueueTarget,
    plan: operations.InputPlan,
    auto_profile: bool,
    profile_confirmed: bool,

    pub fn take(self: *PaletteInsertJob) PaletteInsertJob {
        var out = self.*;
        out.plan = self.plan.take();
        return out;
    }

    pub fn deinit(self: *PaletteInsertJob) void {
        self.plan.deinit();
    }
};

pub const ReactionContextPurpose = union(enum) {
    start: view.ReactionOptions,
    prepare: transport.Mode,
};

pub const ReactionContextJob = struct {
    origin: ReactionOrigin,
    purpose: ReactionContextPurpose,
};

pub const ReactionPrepareJob = struct {
    generation: ReactionGen,
};

pub const ReactionSendJob = struct {
    generation: ReactionGen,
};

pub const PageExpectation = frame.PageTarget;

pub const JobState = union(enum) {
    stopping,
    detect_profile: DetectJob,
    resolve_channel: ResolveChannelJob,
    shortcut: ShortcutJob,
    palette_insert: PaletteInsertJob,
    reaction_context: ReactionContextJob,
    reaction_prepare: ReactionPrepareJob,
    reaction_send: ReactionSendJob,

    pub fn isReadOnlyForQuit(self: JobState) bool {
        return switch (self) {
            .detect_profile, .resolve_channel, .reaction_context => true,
            else => false,
        };
    }

    pub fn deinit(self: *JobState) void {
        switch (self.*) {
            .resolve_channel => |*job| job.deinit(),
            .shortcut => |*job| job.deinit(),
            .palette_insert => |*job| job.deinit(),
            else => {},
        }
    }
};

pub const ActiveJob = struct {
    request_id: u64,
    mode: transport.Mode = .browser_context,
    page: PageExpectation = .none,
    generation: QueueGen = .initial,
    input_target: ?usize = null,
    state: JobState,

    pub fn inputTargetChanged(self: *const ActiveJob, generation_changed: bool, event_window: usize) bool {
        if (generation_changed) return true;
        if (self.input_target) |target| return target != event_window;
        return false;
    }

    pub fn finishReactionShortcutTicket(self: *ActiveJob, ok: bool) void {
        if (self.state == .shortcut and self.state.shortcut.command().event.action == .reaction) {
            self.state.shortcut.ticket.finish(ok);
        }
    }

    pub fn deinit(self: *ActiveJob) void {
        self.input_target = null;
        self.state.deinit();
    }
};

// ============================================================================
// Reaction, Windows, and Registration State
// ============================================================================

pub const Preparation = struct {
    mode: transport.Mode,
    target: usize,
    video: operations.VideoId,
    page: operations.PageToken,
    generation: ReactionGen,
    due: u64,

    pub fn retriesState(mode: transport.Mode, state: frame.State) bool {
        return mode == .reaction_capture and (state == .unsupported or state == .wrong_window);
    }
};

pub const ReactionState = struct {
    pub const StartingMeta = struct {
        window: usize,
        generation: QueueGen,
    };

    pub const Sending = struct {
        job: operations.Reaction,
        clock: std.time.Timer,
        shortcut_ticket: ?operations.QueueTicket = null,
    };

    pub const Activity = union(enum) {
        idle,
        starting: StartingMeta,
        preparing: Preparation,
        sending: Sending,
    };

    activity: Activity = .idle,
    generation: ReactionGen = .initial,
    // New attempts and results can take ownership without changing the timer generation.
    revision: u64 = 0,
    timer: ReactionTimer = .init(first_reaction_timer_id),
    initializing_activity: bool = false,
    pending_progress: ?ProgressUpdate = null,
    rendering_progress: bool = false,
    last_outcome: ?feedback.Result = null,
    hide_at: ?u64 = null,
    render_at: u64 = 0,

    pub fn isRunning(self: *const ReactionState) bool {
        return self.activity == .sending or self.activity == .preparing;
    }

    pub fn isSending(self: *const ReactionState) bool {
        return self.activity == .sending;
    }

    pub fn sendingPtr(self: *ReactionState) ?*Sending {
        return if (self.activity == .sending) &self.activity.sending else null;
    }

    pub fn preparationPtr(self: *ReactionState) ?*Preparation {
        return if (self.activity == .preparing) &self.activity.preparing else null;
    }

    pub fn startingMeta(self: *const ReactionState) ?StartingMeta {
        return if (self.activity == .starting) self.activity.starting else null;
    }

    pub fn clearActivity(self: *ReactionState) void {
        if (self.activity == .sending) {
            if (self.activity.sending.shortcut_ticket) |*ticket| ticket.deinit();
        }
        self.activity = .idle;
    }

    pub fn setActivity(self: *ReactionState, next: Activity) void {
        self.clearActivity();
        self.activity = next;
    }

    pub fn setPendingProgress(self: *ReactionState, update: ProgressUpdate) void {
        self.pending_progress = update;
    }

    pub fn takePendingProgress(self: *ReactionState) ?ProgressUpdate {
        const out = self.pending_progress orelse return null;
        self.pending_progress = null;
        return out;
    }

    pub fn takeStarting(self: *ReactionState) ?StartingMeta {
        if (self.activity != .starting) return null;
        const out = self.activity.starting;
        self.activity = .idle;
        return out;
    }

    pub fn copyPreparation(self: *const ReactionState) ?Preparation {
        if (self.activity != .preparing) return null;
        return self.activity.preparing;
    }

    pub fn takePreparation(self: *ReactionState) ?Preparation {
        if (self.activity != .preparing) return null;
        const out = self.activity.preparing;
        self.activity = .idle;
        return out;
    }

    pub fn takeSending(self: *ReactionState) ?Sending {
        if (self.activity != .sending) return null;
        const out = self.activity.sending;
        self.activity = .idle;
        return out;
    }

    pub fn deinit(self: *ReactionState, host_window: win.HWND) void {
        self.clearActivity();
        self.pending_progress = null;
        self.last_outcome = null;
        self.timer.deinit(host_window);
    }
};

pub const WindowsState = struct {
    palette: view.Palette = .{},
    manager: management.Management = .{},
    shortcuts: support.ShortcutDialog = .{},
    reaction_progress: feedback.Overlay = .{},
    status_tip: StatusTip = .{},

    pub fn closeAll(self: *WindowsState) void {
        self.shortcuts.close();
        self.reaction_progress.close();
        self.status_tip.close();
        self.palette.close();
        self.manager.close();
    }
};

// ============================================================================
// Root Application Container
// ============================================================================

pub const App = struct {
    startup_ready: bool = false,
    coordinator: interaction.InteractionCoordinator = .{},
    shortcut_modal_guard: ?ModalGuard = null,
    manager_editor_guard: ?ModalGuard = null,
    resume_reaction_fn: ?*const fn (*App) void = null,
    db: *storage.Store,
    snapshot: storage.Snapshot,
    foreground_reader: *const fn () callconv(.winapi) win.HWND = win.GetForegroundWindow,
    window: win.HWND = null,
    host_port: ?host_bridge.HostPort = null,
    events: host_bridge.EventQueue = .{},
    updating_buttons: bool = false,
    buttons_dirty: bool = false,
    ui: WindowsState = .{},
    tray: Tray = .{},
    session_notification: windows.SessionNotification = .{},
    keyboard: input.Hook = .{ .context = noopKeyboardContext, .enqueue = noopShortcut },
    queue: operations.Queue = .{},
    async_worker: transport.AsyncClient = .{},
    active_job: ?ActiveJob = null,
    reactions: ReactionState = .{},
    target: win.HWND = null,
    detected_profile_active: bool = false,
    detected_profile_id: std.ArrayListUnmanaged(u8) = .empty,
    shortcut_parent_restore: win.HWND = null,
    library_revision: u64 = 0,
    input_settings_revision: u64 = 0,
    synced_reg_revision: ?u64 = null,
    defer_palette_refresh: bool = false,
    palette_refresh_dirty: bool = false,
    taskbar_created: win.UINT = 0,

    pub fn create(db: *storage.Store, snapshot: storage.Snapshot) !*App {
        const app = try allocator.create(App);
        app.* = .{
            .db = db,
            .snapshot = snapshot,
        };
        return app;
    }

    pub fn destroy(self: *App) void {
        self.deinit();
        allocator.destroy(self);
    }

    fn noopKeyboardContext(_: ?*anyopaque, _: shortcuts.Action) input.ShortcutContext {
        return .{ .window = 0, .browser = false, .stoppable = false };
    }

    fn noopShortcut(_: ?*anyopaque, _: shortcuts.Event) void {}

    /// Common runtime teardown sequence shared between `App.deinit()` and `WM_ENDSESSION`.
    pub fn teardownRuntime(self: *App, close_views: bool) void {
        self.session_notification.deinit();
        // Wake and abort any in-flight worker operation before stopping the worker thread,
        // and tear down the worker BEFORE releasing the keyboard hook / SharedHandle.
        self.keyboard.bumpCancelEpoch();
        self.events.detachWindow();
        self.async_worker.deinit();
        self.keyboard.remove();
        self.tray.remove(self.window);
        if (self.active_job) |*job| {
            job.deinit();
            self.active_job = null;
        }
        if (close_views) self.ui.closeAll();
        self.reactions.deinit(self.window);
    }

    pub fn deinit(self: *App) void {
        self.teardownRuntime(true);
        self.releaseShortcutModal();
        self.releaseManagerEditorModal();
        self.events.deinit();
        if (self.window != null) {
            _ = win.SetWindowLongPtrW(self.window, win.GWLP_USERDATA, 0);
            _ = win.DestroyWindow(self.window);
            self.window = null;
        }
        self.queue.deinit(allocator);
        self.detected_profile_active = false;
        self.detected_profile_id.deinit(allocator);
        self.snapshot.deinit();
    }

    pub fn effectiveProfileId(self: *const App) []const u8 {
        const prefs = self.snapshot.data.preferences;
        if (prefs.auto_mode) {
            return if (self.detected_profile_active) self.detected_profile_id.items else "";
        }
        return prefs.input_profile_id;
    }

    pub fn setDetectedProfileActive(self: *App, active: bool) void {
        self.detected_profile_active = active;
        if (!active) self.detected_profile_id.clearRetainingCapacity();
    }

    pub fn setDetectedProfileId(self: *App, id: []const u8) bool {
        self.detected_profile_id.clearRetainingCapacity();
        self.detected_profile_id.appendSlice(allocator, id) catch {
            self.detected_profile_active = false;
            return false;
        };
        self.detected_profile_active = true;
        return true;
    }

    pub fn retryShortcutParentRestore(self: *App) void {
        const parent = self.shortcut_parent_restore orelse return;
        if (win.IsWindow(parent) == 0) {
            self.shortcut_parent_restore = null;
            return;
        }
        if (self.isModal()) return;
        if (window_shell.ModalDialogShell.tryEnableParent(parent)) self.shortcut_parent_restore = null;
    }

    pub fn isWorkerActive(self: *const App) bool {
        return self.active_job != null or self.async_worker.isActive();
    }

    /// Hands foreground from Palette (and `also_hide`, if any) to `target` under the `handoff_active`
    /// guard so reentrant policy checks during the bounded wait observe the in-flight handoff.
    pub fn handoffForeground(self: *App, target: win.HWND, also_hide: win.HWND) bool {
        const guard = self.coordinator.enterHandoff();
        defer {
            guard.end();
            self.onBlockerReleased(.queued);
        }
        return windows.handoffForegroundFromPair(self.ui.palette.window, also_hide, target, windows.foreground_handoff_wait_ms, self.foreground_reader);
    }

    pub fn isSendingInput(self: *const App) bool {
        if (self.keyboard.sharedState()) |s| return s.isSendingInput();
        return false;
    }

    pub fn postHostEvent(self: *App, event: host_bridge.HostEvent) void {
        if (self.isSessionEnded()) return;
        _ = self.events.push(self.window, event);
    }

    pub fn reactionButtonsActive(self: *const App) bool {
        return self.reactions.isRunning() or self.quickReactionStarting() or self.queue.hasQueuedReaction();
    }

    pub fn commandCurrent(self: *App, command: operations.Command) bool {
        return !self.reactions.isRunning() and
            self.shortcutAllowed(command.event.action) and self.foreground(command.event.window) and
            self.queue.accepts(command, command.event.window);
    }

    pub fn scheduleDrain(self: *App) void {
        if (!self.isQuitting() and self.queue.busy()) self.postHostEvent(.drain);
    }

    pub fn postDrain(self: *App) void {
        if (!self.isQuitting()) self.postHostEvent(.drain);
    }

    pub fn trayProfileName(self: *const App) ?[]const u8 {
        const active_id = self.effectiveProfileId();
        return if (self.snapshot.data.findProfile(active_id)) |profile| profile.name else null;
    }

    pub fn refreshTray(self: *App) void {
        self.tray.refresh(self.window, self.trayProfileName());
    }

    pub fn announceBusyRecall(self: *App) void {
        const message = "ChatPaletteは処理中です。完了後にもう一度開いてください。";
        if (self.tray.announceBusyRecall(self.window, message)) return;
        self.showStatusTip(message);
    }

    pub fn isQuitting(self: *const App) bool {
        return self.coordinator.isQuitting();
    }

    pub fn isSessionEnded(self: *const App) bool {
        return self.coordinator.isSessionEnded();
    }

    pub fn isModal(self: *const App) bool {
        return self.coordinator.isModal();
    }

    pub fn interactionState(self: *const App, shortcut_editor_away: bool) interaction.Snapshot {
        return self.interactionStateWithForeground(shortcut_editor_away, null);
    }

    pub fn interactionStateWithForeground(self: *const App, shortcut_editor_away: bool, known_foreground: ?win.HWND) interaction.Snapshot {
        // Short-circuit on cheap in-memory job tag BEFORE any Win32 syscall (`IsWindowVisible` / `GetForegroundWindow`).
        const detecting_on_palette = self.active_job != null and
            self.active_job.?.state == .detect_profile and
            self.ui.palette.window != null and
            win.IsWindowVisible(self.ui.palette.window) != 0 and
            (known_foreground orelse self.foregroundWindow()) == self.ui.palette.window;
        return .{
            .lifecycle = self.coordinator.lifecycle,
            .app_scope = self.coordinator.app_scope,
            .manager_scope = self.coordinator.manager_scope,
            .worker_active = self.isWorkerActive(),
            .worker_stopping = self.async_worker.isStopping(),
            .queue_busy = self.queue.busy(),
            .queue_active = self.queue.active,
            .reactions_running = self.reactions.isRunning(),
            .reaction_pending_start = self.reactions.initializing_activity,
            .updating_buttons = self.updating_buttons,
            .updating_views = self.updatingViews(),
            .manager_refreshing = self.ui.manager.isRefreshing(),
            .shortcut_editor_away = shortcut_editor_away,
            .detecting_profile_on_visible_palette = detecting_on_palette,
            .handoff_active = self.coordinator.handoff_active,
        };
    }

    pub const ModalGuard = interaction.InteractionCoordinator.LoopToken;

    pub fn enterModal(self: *App, kind: interaction.NestedLoop, parent: win.HWND) ModalGuard {
        const owner_addr: ?usize = if (parent != null) @intFromPtr(parent) else null;
        return self.coordinator.enter(kind, owner_addr);
    }

    pub fn enterManagerModal(self: *App, kind: interaction.NestedLoop, parent: win.HWND) ModalGuard {
        const owner_addr: ?usize = if (parent != null) @intFromPtr(parent) else null;
        return self.coordinator.enterManager(kind, owner_addr);
    }

    pub fn acquireShortcutModal(self: *App, parent: win.HWND) void {
        if (self.shortcut_modal_guard == null) {
            self.shortcut_modal_guard = self.enterModal(.modal_dialog, parent);
        }
    }

    pub fn releaseShortcutModal(self: *App) void {
        if (self.shortcut_modal_guard) |guard| {
            self.shortcut_modal_guard = null;
            guard.end();
        }
    }

    pub fn acquireManagerEditorModal(self: *App, parent: win.HWND) void {
        if (self.manager_editor_guard == null) {
            self.manager_editor_guard = self.enterManagerModal(.modal_dialog, parent);
        }
    }

    pub fn releaseManagerEditorModal(self: *App) void {
        if (self.manager_editor_guard) |guard| {
            self.manager_editor_guard = null;
            guard.end();
        }
    }

    pub fn onBlockerReleased(self: *App, comptime mode: enum { immediate, queued }) void {
        if (self.isSessionEnded()) return;
        switch (mode) {
            .immediate => reconcileRuntimeState(self, true),
            .queued => self.postHostEvent(.popup_closed),
        }
    }

    pub fn notifyWindowNestedLoop(self: *App, entering: bool) void {
        const app_menu_cleared = self.coordinator.notifyWindowNestedLoop(entering);
        if (app_menu_cleared and !self.coordinator.hasPopupMenu()) self.onBlockerReleased(.queued);
    }

    pub fn notifyManagerPopup(self: *App, entering: bool) void {
        if (self.coordinator.notifyManagerPopup(entering)) self.onBlockerReleased(.queued);
    }

    pub fn recallActiveModal(self: *App) void {
        if (self.ui.shortcuts.windowAwayFrom(self.foregroundWindow())) |editor| {
            windows.recallOwnedWindow(editor);
        } else {
            const fallback = self.dialogParent();
            const owner_addr = self.coordinator.activeModalOwner(
                if (fallback != null) @intFromPtr(fallback) else null,
            );
            const owner: win.HWND = if (owner_addr) |addr| @ptrFromInt(addr) else null;
            windows.recallModalOwner(owner, owner != self.window);
        }
    }

    pub fn registrationLabel(self: *const App, browser: ?[]const u8, buffer: []u8) []const u8 {
        const kind = browser orelse return "対象ブラウザー：未選択";
        if (!self.db.isUsable())
            return std.fmt.bufPrint(buffer, "設定状態：未確認（{s}）", .{@errorName(error.StoreClosed)}) catch "設定状態：未確認";
        return if (self.snapshot.data.hasRegistration(kind)) "設定済み（メニューの認識は未確認）" else "未設定（「ボタン設定…」から設定）";
    }

    pub fn refreshRegistrationStatus(self: *App) void {
        var buffer: [192]u8 = undefined;
        self.ui.palette.registrationStatus(self.registrationLabel(input.browser(self.target), &buffer));
    }

    pub fn canEdit(self: *const App) bool {
        return interaction.Policy.canEdit(self.interactionState(false));
    }

    pub fn canStartEdit(self: *const App) bool {
        return interaction.Policy.canStartEdit(self.interactionState(false));
    }

    pub fn paletteOperationsAllowed(self: *const App) bool {
        return interaction.Policy.paletteOperationsAllowed(self.interactionState(false));
    }

    pub fn updatingViews(self: *const App) bool {
        return self.ui.manager.isRefreshing() or self.ui.palette.isBusy();
    }

    pub fn shortcutAllowed(self: *const App, action: shortcuts.Action) bool {
        return interaction.Policy.shortcutAllowed(self.interactionState(false), action);
    }

    pub fn channelLookupCurrent(self: *const App, origin: QueueTarget) bool {
        if (!self.canEdit() or !origin.matchesTarget(self) or self.foregroundWindow() != origin.foreground) return false;
        var owner: win.DWORD = 0;
        _ = win.GetWindowThreadProcessId(origin.target, &owner);
        return owner == origin.owner;
    }

    pub fn libraryChanged(self: *App) void {
        self.library_revision +%= 1;
        self.refreshSavedPalette();
    }

    pub fn beginPaletteRefreshBatch(self: *App) bool {
        const prev = self.defer_palette_refresh;
        self.defer_palette_refresh = true;
        return prev;
    }

    pub fn endPaletteRefreshBatch(self: *App, prev: bool) void {
        self.defer_palette_refresh = prev;
        if (!prev and self.palette_refresh_dirty) {
            self.palette_refresh_dirty = false;
            self.refreshPalette();
        }
    }

    pub fn refreshPalette(self: *App) void {
        if (self.defer_palette_refresh) {
            self.palette_refresh_dirty = true;
            return;
        }
        self.palette_refresh_dirty = false;
        self.ui.palette.refreshSnapshot(&self.snapshot, self.effectiveProfileId());
        self.refreshTray();
    }

    pub fn refreshSavedPalette(self: *App) void {
        if (win.IsWindowVisible(self.ui.palette.window) == 0) {
            self.ui.palette.deferHiddenRefreshSnapshot(&self.snapshot, self.effectiveProfileId());
            self.refreshTray();
            return;
        }
        self.refreshPalette();
        if (management.savedViewWarning(false, self.ui.palette.hasRefreshFailure())) |notice| self.reportText(notice);
    }

    pub fn paletteContext(self: *const App) QueueTarget {
        return .{ .target = self.target, .generation = self.queue.generation, .library = self.library_revision };
    }

    pub fn paletteContextCurrent(self: *const App, context: QueueTarget) bool {
        return context.matchesTarget(self) and self.library_revision == context.library;
    }

    pub fn dialogParent(self: *const App) win.HWND {
        if (self.ui.manager.window != null and win.IsWindowVisible(self.ui.manager.window) != 0 and
            win.IsWindowEnabled(self.ui.manager.window) != 0 and win.IsIconic(self.ui.manager.window) == 0)
            return self.ui.manager.window;
        if (self.ui.palette.window != null and win.IsWindowVisible(self.ui.palette.window) != 0 and
            win.IsWindowEnabled(self.ui.palette.window) != 0 and win.IsIconic(self.ui.palette.window) == 0)
            return self.ui.palette.window;
        return self.window;
    }

    pub fn showMessageBox(self: *App, parent: win.HWND, value: []const u8, title: [:0]const u16, flags: win.UINT) c_int {
        const guard = self.enterModal(.confirm_box, parent);
        defer {
            guard.end();
            self.onBlockerReleased(.queued);
        }
        var stack = std.heap.stackFallback(1024, allocator);
        const alloc = stack.get();
        const buffer = std.unicode.utf8ToUtf16LeAllocZ(alloc, value) catch return 0;
        defer alloc.free(buffer);
        return windows.messageBoxW(parent, buffer, title, flags);
    }

    pub fn confirmDialog(self: *App, parent: win.HWND, text: [:0]const u16, title: [:0]const u16, flags: win.UINT) bool {
        const guard = self.enterModal(.confirm_box, parent);
        defer {
            guard.end();
            self.onBlockerReleased(.queued);
        }
        return windows.messageBoxW(parent, text, title, flags) == win.IDYES;
    }

    pub fn confirmManagementDialog(self: *App, parent: win.HWND, text: [:0]const u16, title: [:0]const u16, flags: win.UINT) bool {
        const guard = self.enterManagerModal(.confirm_box, parent);
        defer {
            guard.end();
            self.onBlockerReleased(.queued);
        }
        return windows.messageBoxW(parent, text, title, flags) == win.IDYES;
    }

    pub fn quickReactionStarting(self: *const App) bool {
        const meta = self.reactions.startingMeta() orelse return false;
        return self.queue.active and meta.generation == self.queue.generation;
    }

    pub fn reportState(self: *App, state: frame.State) void {
        self.reportText(messages.stateNotice(state));
    }

    pub fn reportText(self: *App, message: []const u8) void {
        self.ui.palette.status(message);
        if (win.IsWindowVisible(self.ui.palette.window) != 0) return;
        if (win.IsWindowVisible(self.ui.reaction_progress.window) != 0 and self.reactions.hide_at == null) return;
        self.showStatusTip(message);
    }

    pub fn notify(self: *App, message: []const u8) void {
        self.ui.palette.status(message);
        if (win.IsWindowVisible(self.ui.palette.window) == 0) self.showStatusTip(message);
    }

    pub fn closeStatusTip(self: *App) void {
        self.ui.status_tip.close();
        if (self.window != null) _ = win.KillTimer(self.window, timer_status_tip);
    }

    pub fn showStatusTip(self: *App, message: []const u8) void {
        if (self.isQuitting() or self.window == null) return;
        const duration_ms: u32 = 3500;
        self.ui.status_tip.show(message, win.GetTickCount64(), duration_ms) catch return;
        if (win.SetTimer(self.window, timer_status_tip, duration_ms, null) == 0) self.closeStatusTip();
    }

    pub fn expireStatusTip(self: *App) void {
        const now = win.GetTickCount64();
        self.ui.status_tip.expire(now);
        if (self.ui.status_tip.deadline) |due| {
            const remaining: u32 = @intCast(@max(1, due -| now));
            if (win.SetTimer(self.window, timer_status_tip, remaining, null) == 0) self.closeStatusTip();
        } else {
            _ = win.KillTimer(self.window, timer_status_tip);
        }
    }

    pub fn foregroundWindow(self: *const App) win.HWND {
        return self.foreground_reader();
    }

    pub fn foreground(self: *App, target: usize) bool {
        return !self.isQuitting() and target != 0 and windows.number(self.foregroundWindow()) == target;
    }
};

// ============================================================================
// Worker Submission, Reply Validation, and Runtime Reconciliation
// ============================================================================

pub const WorkerErrorInfo = struct {
    cause: anyerror,
    mode: transport.Mode,
    state: frame.State,
    may_have_arrived: bool = true,

    pub fn fromSubmitError(mode: transport.Mode, cause: anyerror) WorkerErrorInfo {
        return .{
            .cause = cause,
            .mode = mode,
            .state = if (cause == error.PageProofMissing) .changed else .unknown,
            .may_have_arrived = false,
        };
    }

    pub fn reason(self: WorkerErrorInfo) feedback.Reason {
        if (self.cause == error.PageProofMissing) return .changed;
        if (!self.may_have_arrived) return .unavailable;
        return .unknown;
    }

    pub fn shortcutNotice(self: WorkerErrorInfo, slot_input: bool, page_state: ?frame.State) []const u8 {
        const fallback = messages.stateNotice(page_state orelse feedback.reasonToFrameState(self.reason()));
        if (!slot_input) return fallback;
        return switch (self.mode) {
            .browser_context => messages.slot_video_unverified_notice,
            .resolve => messages.slot_channel_unverified_notice,
            else => fallback,
        };
    }
};

pub const ClassifiedResolve = union(enum) {
    ok: struct {
        reply: *const transport.Reply,
        channel: []const u8,
        author: []const u8,
    },
    stale: frame.State,
    failed: struct {
        notice: []const u8,
        channel_error: anyerror,
        worker_error: ?WorkerErrorInfo = null,
    },
};

pub const ValidatedOutcome = union(enum) {
    reply: *const transport.Reply,
    failed: WorkerErrorInfo,

    pub fn classifyResolve(self: ValidatedOutcome) ClassifiedResolve {
        switch (self) {
            .failed => |err| {
                if (err.cause == error.WorkerTimeout) {
                    return .{ .failed = .{
                        .notice = messages.resolveFailureMessage(.deadline),
                        .channel_error = error.ChannelLookupTimeout,
                        .worker_error = err,
                    } };
                }
                return .{ .failed = .{
                    .notice = messages.resolve_communication_notice,
                    .channel_error = error.ChannelLookupCommunication,
                    .worker_error = err,
                } };
            },
            .reply => |reply| {
                if (reply.isState(.changed) or reply.isState(.cancelled)) {
                    return .{ .stale = reply.stateKind() };
                }
                if (!reply.isState(.ok)) {
                    if (reply.resolveFailureKind()) |kind| {
                        return .{ .failed = .{
                            .notice = messages.resolveFailureMessage(kind),
                            .channel_error = switch (kind) {
                                .deadline => error.ChannelLookupDeadline,
                                .network => error.ChannelLookupNetwork,
                                .metadata => error.ChannelLookupMetadata,
                                .automation => error.ChannelLookupAutomation,
                            },
                        } };
                    }
                    const fallback_notice = if (reply.isState(.unavailable))
                        "配信者情報を確認できませんでした。"
                    else
                        messages.stateNotice(reply.stateKind());
                    return .{ .failed = .{
                        .notice = fallback_notice,
                        .channel_error = error.ChannelLookupResult,
                    } };
                }
                const channel = reply.channel();
                if (channel.len == 0) {
                    return .{ .failed = .{
                        .notice = "配信者情報を確認できませんでした。",
                        .channel_error = error.ChannelLookupResult,
                    } };
                }
                return .{ .ok = .{
                    .reply = reply,
                    .channel = channel,
                    .author = reply.author(),
                } };
            },
        }
    }
};

pub fn shortcutSuperseded(app: *const App, generation: QueueGen) bool {
    return app.queue.generation != generation and app.queue.pending.items.len != 0;
}

pub fn pageCommandCurrent(app: *App, command: operations.Command) bool {
    if (app.commandCurrent(command)) return true;
    if (shortcutSuperseded(app, command.generation)) return false;
    if (!app.isQuitting()) return rejectPage(app, .cancelled);
    return false;
}

pub fn pageReplySucceeded(app: *App, reply: *const transport.Reply, expected_video: ?operations.VideoId, expected_state: frame.State) bool {
    return if (pageFailure(reply, expected_video, expected_state)) |failure| rejectPage(app, failure) else true;
}

pub fn pageFailure(reply: *const transport.Reply, expected_video: ?operations.VideoId, expected_state: frame.State) ?frame.State {
    const state = reply.stateKind();
    if (state != expected_state) return if (state == .ok) .wrong_input else state;
    if (expected_video) |video| {
        if (!std.mem.eql(u8, reply.video(), &video)) return .changed;
    } else if (operations.videoId(reply.video()) == null) {
        return .unavailable;
    }
    return null;
}

pub fn rejectPage(app: *App, state: frame.State) bool {
    app.reportState(state);
    return false;
}

pub fn updateReactionButtons(app: *App) void {
    updateReactionButtonsWith(app, app.interactionState(false));
}

pub fn updateReactionButtonsWith(app: *App, initial_snap: interaction.Snapshot) void {
    if (app.updating_buttons) {
        app.buttons_dirty = true;
        return;
    }
    app.updating_buttons = true;
    defer app.updating_buttons = false;
    var snap = initial_snap;
    while (true) {
        app.buttons_dirty = false;
        const active = app.reactionButtonsActive();
        const can_edit = interaction.Policy.canEdit(snap);
        const palette_allowed = interaction.Policy.paletteOperationsAllowed(snap);
        app.ui.palette.operationButtons(palette_allowed, active);
        if (app.ui.manager.window != null and win.IsWindowVisible(app.ui.manager.window) != 0)
            app.ui.manager.updateActionsFor(can_edit);
        if (!app.buttons_dirty) return;
        snap = app.interactionState(false);
    }
}

pub fn syncOperationButtons(app: *App) void {
    syncOperationButtonsWith(app, app.interactionState(false));
}

pub fn syncOperationButtonsWith(app: *App, snap: interaction.Snapshot) void {
    const allowed = interaction.Policy.paletteOperationsAllowed(snap);
    const active = app.reactionButtonsActive();
    const can_edit = interaction.Policy.canEdit(snap);
    const manager_visible = app.ui.manager.window != null and win.IsWindowVisible(app.ui.manager.window) != 0;
    const manager_out_of_sync = manager_visible and !app.ui.manager.isEditAllowedSynced(can_edit);
    if (app.ui.palette.operationsAllowed() != allowed or app.ui.palette.stopActive() != active or manager_out_of_sync)
        updateReactionButtonsWith(app, snap);
}

/// Unified post-operation / post-blocker reconciler: builds `interactionState` once on the common path,
/// resumes any paused reaction timer, finishes pending quit/drain, and syncs buttons.
pub fn reconcileRuntimeState(app: *App, schedule_drain: bool) void {
    if (app.isSessionEnded()) return;
    app.retryShortcutParentRestore();
    var state = app.interactionState(false);
    if (app.active_job == null and !app.reactions.timer.isArmed() and
        interaction.Policy.canAdvanceReactionTimer(state))
    {
        if (app.resume_reaction_fn) |resume_fn| {
            resume_fn(app);
            state = app.interactionState(false);
        }
    }
    if (app.active_job == null) {
        if (finishQuitWith(app, state)) {
            state = app.interactionState(false);
        } else if (schedule_drain and !app.reactions.isSending()) {
            app.scheduleDrain();
        }
    }
    syncOperationButtonsWith(app, state);
}

pub fn finishAndSchedule(app: *App) void {
    reconcileRuntimeState(app, true);
}

pub fn submitTyped(app: *App, req: frame.TypedRequest, state: JobState) !void {
    return submitTypedWithInputTarget(app, req, null, state);
}

pub fn submitTypedWithInputTarget(app: *App, req: frame.TypedRequest, input_target: ?usize, state: JobState) !void {
    if (app.isWorkerActive() or app.async_worker.isStopping()) return error.WorkerBusy;
    const req_id = try app.async_worker.submitTypedWithEpoch(
        req,
        app.keyboard.cancelEpoch(),
    );
    app.active_job = .{
        .request_id = req_id,
        .mode = req.mode(),
        .page = req.page,
        .generation = app.queue.generation,
        .input_target = input_target,
        .state = state,
    };
    syncOperationButtons(app);
}

pub fn syncRegistrationsToWorker(app: *App) !void {
    if (!app.db.isUsable()) return error.StoreClosed;
    try app.async_worker.setRegistrations(app.snapshot.data.registrations);
    app.synced_reg_revision = app.db.registration_revision;
}

pub fn ensureRegistrationsSynced(app: *App) !void {
    if (!app.db.isUsable()) return error.StoreClosed;
    if (app.synced_reg_revision == app.db.registration_revision) return;
    try syncRegistrationsToWorker(app);
}

pub fn finishQuit(app: *App) void {
    _ = finishQuitWith(app, app.interactionState(false));
}

pub fn finishQuitWith(app: *App, state: interaction.Snapshot) bool {
    if (!interaction.Policy.canFinishQuit(state)) return false;
    switch (startStop(app)) {
        .started => return true,
        .busy => return false,
        .idle => {},
    }
    if (app.isSessionEnded()) return false;
    win.PostQuitMessage(0);
    return true;
}

pub const BrowserContextTokens = struct {
    video: operations.VideoId,
    page: operations.PageToken,
};

pub const BrowserContextError = error{ MissingVideo, MissingPageToken };

pub fn parseBrowserContextTokens(reply: anytype) BrowserContextError!BrowserContextTokens {
    const video = reply.videoId() orelse return error.MissingVideo;
    const page = reply.pageTokenValue() orelse return error.MissingPageToken;
    return .{ .video = video, .page = page };
}

pub const StopSubmitState = enum { started, idle, busy };

pub fn startStop(app: *App) StopSubmitState {
    if (app.active_job != null) return .busy;
    const maybe_id = app.async_worker.submitStop() catch |err| {
        return if (err == error.WorkerBusy) .busy else .idle;
    };
    const req_id = maybe_id orelse return .idle;
    app.active_job = .{ .request_id = req_id, .state = .stopping };
    syncOperationButtons(app);
    return .started;
}

pub fn validateCompletedReply(app: *App, job: *const ActiveJob, done: *const transport.AsyncClient.Completed) ValidatedOutcome {
    const mode = job.mode;
    const superseded = job.state == .shortcut and shortcutSuperseded(app, job.generation);
    const reply: *const transport.Reply = switch (done.outcome) {
        .reply => |*r| r,
        .failed => |failure| {
            return .{ .failed = .{
                .cause = failure,
                .mode = mode,
                .state = if (done.request_may_have_arrived) .unknown else .unavailable,
                .may_have_arrived = done.request_may_have_arrived,
            } };
        },
        .stopped => return .{ .failed = WorkerErrorInfo.fromSubmitError(mode, error.WorkerExited) },
    };
    if (superseded) return .{ .reply = reply };

    const frame_state = reply.stateKind();
    const input_sent = if (mode.inputOutcomeState()) |outcome| frame_state == outcome else false;
    switch (job.page) {
        .none => {},
        .bind => if (frame_state.bindsPageProof(mode)) {
            if (operations.pageToken(reply.pageToken()) == null) {
                return .{ .failed = .{
                    .cause = if (input_sent) error.InputOutcomeUnknown else error.PageProofMissing,
                    .mode = mode,
                    .state = if (input_sent) .unknown else .changed,
                } };
            }
        },
        .token => |expected| if (frame_state.bindsPageProof(mode)) {
            if (!std.mem.eql(u8, &expected, reply.pageToken())) {
                return .{ .failed = .{
                    .cause = if (input_sent) error.InputOutcomeUnknown else error.PageProofMissing,
                    .mode = mode,
                    .state = if (input_sent) .unknown else .changed,
                } };
            }
        },
    }
    return .{ .reply = reply };
}
