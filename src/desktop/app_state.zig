//! Level 0 desktop state, job payload types, and pure/UI/settings/diagnostics methods on App.
//! Imports only leaf desktop/storage/ipc modules — never app_input, app_reactions, app_jobs, or main.
const std = @import("std");
const spec_constants = @import("spec_constants");
const windows = @import("desktop_win");
const win = windows.api;
const input = @import("input.zig");
const keyboard = @import("input_channel");
const shortcuts = @import("shortcuts.zig");
const operations = @import("operations.zig");
const feedback = @import("reaction_progress.zig");
const reaction_registration = @import("reaction_registration.zig");
const Preparation = reaction_registration.Preparation;
const ReactionTimer = @import("reaction_timer.zig").Timer;
const StatusTip = @import("status_tip.zig").StatusTip;
const transport = @import("worker_client");
const storage = @import("storage");
const view = @import("palette.zig");
const management = @import("management.zig");
const support = @import("support.zig");
const diagnostic = @import("diagnostics.zig");
const messages = @import("app_messages.zig");
const interaction = @import("interaction_state.zig");
const host_bridge = @import("host_bridge.zig");
const app_tray = @import("app_tray.zig");
const job_types = @import("app_job_types.zig");
const frame = @import("worker_frame");
const version = @import("app_info").version;

pub const allocator = windows.heap;
pub const Startup = enum { normal, quiet, smoke };
pub const PaletteTarget = job_types.PaletteTarget;
pub const timer_reaction_feedback = 3;
pub const timer_status_tip = 4;
pub const first_reaction_timer_id = timer_status_tip + 1;
pub const summary_capacity = job_types.summary_capacity;
pub const worker_exit_notice = "補助プロセスの終了を確認できませんでした。原因は診断情報で確認できます。";

pub const ProgressUpdate = job_types.ProgressUpdate;
pub const ReactionOrigin = job_types.ReactionOrigin;
pub const PaletteContext = job_types.PaletteContext;
pub const ChannelLookupOrigin = job_types.ChannelLookupOrigin;
pub const BrowserCache = job_types.BrowserCache;
pub const DetectSource = job_types.DetectSource;
pub const DetectJob = job_types.DetectJob;
pub const InputLease = job_types.InputLease;
pub const ResolveChannelPurpose = job_types.ResolveChannelPurpose;
pub const ResolveChannelJob = job_types.ResolveChannelJob;
pub const ShortcutStep = job_types.ShortcutStep;
pub const ShortcutPageDiag = job_types.ShortcutPageDiag;
pub const ShortcutJob = job_types.ShortcutJob;
pub const PaletteInsertStep = job_types.PaletteInsertStep;
pub const PaletteInsertJob = job_types.PaletteInsertJob;
pub const ReactionContextPurpose = job_types.ReactionContextPurpose;
pub const ReactionContextJob = job_types.ReactionContextJob;
pub const ReactionPrepareStep = job_types.ReactionPrepareStep;
pub const ReactionPrepareJob = job_types.ReactionPrepareJob;
pub const ReactionSendStep = job_types.ReactionSendStep;
pub const ReactionSendJob = job_types.ReactionSendJob;
pub const JobState = job_types.JobState;
pub const ActiveJob = job_types.ActiveJob;

pub const ReactionState = struct {
    pub const StartingMeta = struct {
        window: usize,
        generation: u64,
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
    generation: u64 = 0,
    // New attempts and results can take ownership without changing the timer generation.
    revision: u64 = 0,
    timer: ReactionTimer = .init(first_reaction_timer_id),
    starting_reaction: bool = false,
    pending_progress: ?ProgressUpdate = null,
    rendering_progress: bool = false,
    updating_buttons: bool = false,
    result: ?feedback.Result = null,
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

    pub fn takeStarting(self: *ReactionState) ?StartingMeta {
        if (self.activity != .starting) return null;
        const out = self.activity.starting;
        self.activity = .idle;
        return out;
    }

    pub fn copyPreparation(self: *const ReactionState) ?Preparation {
        if (self.activity != .preparing) return null;
        var out: Preparation = undefined;
        out = self.activity.preparing;
        return out;
    }

    pub fn takePreparation(self: *ReactionState) ?Preparation {
        if (self.activity != .preparing) return null;
        var out: Preparation = undefined;
        out = self.activity.preparing;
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
        if (self.activity == .sending) {
            if (self.activity.sending.shortcut_ticket) |*ticket| ticket.deinit();
            self.activity = .idle;
        }
        if (self.result) |result| result.deinit();
        self.result = null;
        self.timer.deinit(host_window);
    }
};

pub const DiagnosticState = struct {
    mode: ?transport.Mode = null,
    page: ?diagnostic.PageOperation = null,
    registration: ?diagnostic.RegistrationOperation = null,
    state: ?diagnostic.State = null,
    elapsed_ms: u64 = 0,
    worker_failure: ?diagnostic.WorkerFailure = null,
    resolve_failure: ?diagnostic.ResolveFailure = null,
    stop_failure: ?anyerror = null,
};

pub const WindowsState = struct {
    palette: view.Palette = .{},
    manager: management.Management = .{},
    shortcuts: support.ShortcutDialog = .{},
    help: support.Document = .{},
    diagnostic_view: support.Document = .{},
    reaction_details: support.Document = .{},
    reaction_progress: feedback.Overlay = .{},
    status_tip: StatusTip = .{},

    pub fn closeAll(self: *WindowsState) void {
        self.shortcuts.close();
        self.help.close();
        self.diagnostic_view.close();
        self.reaction_details.close();
        self.reaction_progress.close();
        self.status_tip.close();
        self.palette.close();
        self.manager.close();
    }
};

pub const ModalState = union(enum) {
    none,
    owned: win.HWND,

    pub fn owner(self: ModalState) win.HWND {
        return switch (self) {
            .none => null,
            .owned => |hwnd| hwnd,
        };
    }
};

pub const RegistrationCache = struct {
    const Key = struct {
        db_ptr: usize = 0,
        path_ptr: usize = 0,
        path_len: usize = 0,
        data_version: ?i64 = null,
        registration_revision: u64 = 0,

        fn forStore(store: *const storage.Store) Key {
            return .{
                .db_ptr = @intFromPtr(store),
                .path_ptr = @intFromPtr(store.path.ptr),
                .path_len = store.path.len,
                .data_version = store.dataVersion(),
                .registration_revision = store.registration_revision,
            };
        }
    };

    key: ?Key = null,
    entries: std.EnumArray(diagnostic.Browser, ?bool) = std.EnumArray(diagnostic.Browser, ?bool).initFill(null),

    pub fn invalidate(self: *RegistrationCache) void {
        self.key = null;
        self.entries = std.EnumArray(diagnostic.Browser, ?bool).initFill(null);
    }

    pub fn lookup(self: *const RegistrationCache, store: *const storage.Store, browser: []const u8) ?bool {
        if (!store.isUsable()) return null;
        const kind = diagnostic.Browser.fromName(browser);
        if (kind == .unselected) return null;
        const expected = self.key orelse return null;
        if (!std.meta.eql(expected, Key.forStore(store))) return null;
        return self.entries.get(kind);
    }

    pub fn put(self: *RegistrationCache, store: *const storage.Store, browser: []const u8, configured: bool) void {
        if (!store.isUsable()) return;
        const kind = diagnostic.Browser.fromName(browser);
        if (kind == .unselected) return;
        const next_key = Key.forStore(store);
        if (self.key == null or !std.meta.eql(self.key.?, next_key)) {
            self.key = next_key;
            self.entries = std.EnumArray(diagnostic.Browser, ?bool).initFill(null);
        }
        self.entries.set(kind, configured);
    }
};

pub const App = struct {
    startup_ready: bool = false,
    lifecycle: interaction.Lifecycle = .running,
    loop_scope: interaction.LoopScope = .{},
    executable: [:0]const u16,
    db: *storage.Store,
    snapshot: storage.Snapshot,
    executable_hash: messages.AsyncExecutableHash = .{},
    running_digest: ?[32]u8 = null,
    running_executable_stat: ?messages.ExecutableStat = null,
    worker_allocator: std.mem.Allocator = allocator,
    foreground_reader: *const fn () callconv(.winapi) win.HWND = win.GetForegroundWindow,
    window: win.HWND = null,
    host_vtables: ?*const host_bridge.HostVTables = null,
    events: host_bridge.EventQueue = .{},
    draining_events: bool = false,
    ui: WindowsState = .{},
    history: storage.LibraryHistory,
    tray: app_tray.Tray = .{},
    keyboard: input.Hook = .{ .context = noopKeyboardContext, .enqueue = noopShortcut },
    queue: operations.Queue = .{},
    async_worker: transport.AsyncClient = .{},
    active_job: ?ActiveJob = null,
    reactions: ReactionState = .{},
    diag: DiagnosticState = .{},
    target: win.HWND = null,
    library_revision: u64 = 0,
    input_settings_revision: u64 = 0,
    modal_state: ModalState = .none,
    registration_cache: RegistrationCache = .{},
    taskbar_created: win.UINT = 0,

    fn noopKeyboardContext(_: ?*anyopaque, _: shortcuts.Action) input.ShortcutContext {
        return .{ .window = 0, .browser = false, .stoppable = false };
    }

    fn noopShortcut(_: ?*anyopaque, _: shortcuts.Event) void {}

    pub fn paletteSink(self: *App) ?host_bridge.PaletteSink {
        const vt = self.host_vtables orelse return null;
        return .{ .context = self, .vtable = vt.palette };
    }

    pub fn managementSink(self: *App) ?host_bridge.ManagementSink {
        const vt = self.host_vtables orelse return null;
        return .{ .context = self, .vtable = vt.management };
    }

    pub fn eventSink(self: *App) ?host_bridge.EventSink {
        const vt = self.host_vtables orelse return null;
        return .{ .context = self, .post_event = vt.post_event };
    }

    pub fn nestedLoopSink(self: *App) ?host_bridge.NestedLoopSink {
        const vt = self.host_vtables orelse return null;
        return .{ .context = self, .on_nested_loop = vt.nested_loop };
    }

    pub fn deinit(self: *App) void {
        self.executable_hash.deinit();
        self.keyboard.remove();
        self.tray.remove(self.window);
        // Detach window and join the IPC thread BEFORE destroying the host window or EventQueue.
        self.events.detachWindow();
        self.async_worker.deinit();
        if (self.active_job) |*job| {
            job.deinit();
            self.active_job = null;
        }
        self.ui.closeAll();
        self.reactions.deinit(self.window);
        self.events.deinit();
        if (self.window != null) {
            _ = win.SetWindowLongPtrW(self.window, win.GWLP_USERDATA, 0);
            _ = win.DestroyWindow(self.window);
            self.window = null;
        }
        self.queue.deinit(allocator);
        self.history.deinit();
        self.snapshot.deinit();
    }

    pub fn isWorkerActive(self: *const App) bool {
        return self.active_job != null or self.async_worker.isActive();
    }

    pub fn isWorkerStopping(self: *const App) bool {
        return self.async_worker.isStopping();
    }

    pub fn isWorkerRunning(self: *const App) bool {
        return self.async_worker.isWorkerRunning();
    }

    pub fn registrationsReady(self: *const App) bool {
        return self.async_worker.registrationsReady();
    }

    pub fn invalidateRegistrations(self: *App) void {
        self.registration_cache.invalidate();
        self.async_worker.invalidateRegistrations();
    }

    pub fn acceptRegistrationReply(self: *App, reply: *const transport.Reply) !void {
        try self.async_worker.acceptRegistrationReply(reply);
    }

    pub fn postHostEvent(self: *App, event: host_bridge.HostEvent) void {
        if (self.isSessionEnded()) return;
        _ = self.events.push(self.window, event);
    }

    pub fn reactionButtonsActive(self: *const App) bool {
        return self.reactions.isRunning() or self.quickReactionStarting() or self.reactionQueued();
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
        if (self.ui.palette.window == null) {
            const prefs = self.snapshot.data.preferences;
            if (prefs.auto_mode and !self.ui.palette.detected_profile) return null;
            return if (self.snapshot.data.findProfile(prefs.input_profile_id)) |profile| profile.name else null;
        }
        return if (self.ui.palette.inputProfile()) |profile| profile.name else null;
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
        return self.lifecycle.isQuitting();
    }

    pub fn isRestarting(self: *const App) bool {
        return self.lifecycle.isRestarting();
    }

    pub fn isSessionEnded(self: *const App) bool {
        return self.lifecycle.isSessionEnded();
    }

    pub fn isModal(self: *const App) bool {
        return self.interactionState(false).hasAnyModal();
    }

    pub fn hasPopupMenu(self: *const App) bool {
        return self.loop_scope.isPopupMenu() or self.ui.manager.isPopupMenu();
    }

    pub fn interactionState(self: *const App, shortcut_editor_away: bool) interaction.Snapshot {
        return .{
            .lifecycle = self.lifecycle,
            .app_loop = self.loop_scope.kind,
            .app_menu_loop = self.loop_scope.menu_loop_depth != 0,
            .shortcut_dialog_open = self.ui.shortcuts.isOpen(),
            .manager_loop = self.ui.manager.loop_scope.kind,
            .manager_editing = self.ui.manager.isEditing(),
            .worker_active = self.isWorkerActive(),
            .worker_stopping = self.isWorkerStopping(),
            .queue_busy = self.queue.busy(),
            .queue_active = self.queue.active,
            .reactions_running = self.reactions.isRunning(),
            .reaction_pending_start = self.reactions.starting_reaction,
            .updating_buttons = self.reactions.updating_buttons,
            .input_cancelling = if (self.active_job) |*job| job.hasInputLease() else false,
            .updating_views = self.updatingViews(),
            .manager_refreshing = self.ui.manager.isRefreshing(),
            .shortcut_editor_away = shortcut_editor_away,
        };
    }

    pub const ModalGuard = struct {
        app: *App,
        loop_guard: interaction.LoopScope.Guard,
        prev_modal: ModalState,

        pub fn end(self: ModalGuard) void {
            self.app.modal_state = self.prev_modal;
            self.app.events.leaveNestedLoop();
            self.loop_guard.end();
        }
    };

    pub fn enterModal(self: *App, kind: interaction.NestedLoop, parent: win.HWND) ModalGuard {
        const loop_guard = self.loop_scope.enter(kind);
        self.events.enterNestedLoop();
        const prev_modal = self.modal_state;
        if (prev_modal == .none and parent != null) self.modal_state = .{ .owned = parent };
        return .{ .app = self, .loop_guard = loop_guard, .prev_modal = prev_modal };
    }

    pub fn completeExecutableHash(self: *App) void {
        if (self.running_digest == null) {
            if (self.executable_hash.waitDigest()) |digest| {
                self.running_digest = digest;
                if (self.running_executable_stat == null) self.running_executable_stat = self.executable_hash.stat;
            }
        } else {
            _ = self.executable_hash.waitDigest();
        }
    }

    pub fn recallActiveModal(self: *App) void {
        if (self.ui.shortcuts.windowAwayFrom(win.GetForegroundWindow())) |editor| {
            windows.recallOwnedWindow(editor);
        } else {
            const owner = self.modal_state.owner() orelse self.ui.shortcuts.owner.parent orelse self.dialogParent();
            windows.recallModalOwner(owner, owner != self.window);
        }
    }

    pub fn presentExisting(self: *App) void {
        if (!self.startup_ready) return;
        switch (interaction.Policy.presentExisting(self.interactionState(false))) {
            .reject => return,
            .busy_notice => return self.announceBusyRecall(),
            .recall_manager => {
                if (self.ui.manager.activeDialogWindow()) |editor| windows.recallOwnedWindow(editor) else self.ui.manager.show();
                return;
            },
            .recall_modal => {
                self.recallActiveModal();
                return;
            },
            .allow => {},
        }
        if (self.ui.palette.window != null and win.IsWindowVisible(self.ui.palette.window) != 0) {
            windows.recallOwnedWindow(self.ui.palette.window);
        } else if (self.ensurePalette()) {
            self.ui.palette.operationButtons(self.paletteOperationsAllowed(), self.reactionButtonsActive());
            self.ui.palette.show();
        }
    }

    pub fn registrationLabel(self: *App, browser: ?[]const u8, buffer: []u8) []const u8 {
        const kind = browser orelse return "対象ブラウザー：未選択";
        const configured = self.registration_cache.lookup(self.db, kind) orelse blk: {
            const value = self.db.hasReactionRegistration(kind) catch |failure|
                return std.fmt.bufPrint(buffer, "設定状態：未確認（{s}）", .{@errorName(failure)}) catch "設定状態：未確認";
            self.registration_cache.put(self.db, kind, value);
            break :blk value;
        };
        return if (configured) "設定済み（メニューの認識は未確認）" else "未設定（「ボタン設定・結果…」から設定）";
    }

    pub fn refreshRegistrationStatus(self: *App) void {
        self.refreshRegistrationStatusFor(input.browser(self.target));
    }

    pub fn refreshRegistrationStatusFor(self: *App, browser_kind: ?[]const u8) void {
        var buffer: [192]u8 = undefined;
        self.ui.palette.registrationStatus(self.registrationLabel(browser_kind, &buffer));
    }

    pub const PaletteEnsure = enum { failed, existing, created };

    pub fn ensurePalette(self: *App) bool {
        return self.ensurePaletteForBrowser(null) != .failed;
    }

    pub fn ensurePaletteForBrowser(self: *App, cached_browser: ?(?[]const u8)) PaletteEnsure {
        if (self.ui.palette.window == null) {
            self.ui.palette.open(self.window) catch {
                self.ui.palette.close();
                self.report("パレットを開けませんでした。");
                return .failed;
            };
            self.ui.palette.host_sink = self.paletteSink();
            self.ui.palette.refreshSnapshot(&self.snapshot);
            self.ui.palette.resetReaction(self.snapshot.data.preferences);
            if (cached_browser) |browser| {
                self.refreshRegistrationStatusFor(browser);
            } else {
                self.refreshRegistrationStatus();
            }
            self.ui.palette.operationButtons(self.paletteOperationsAllowed(), self.reactionButtonsActive());
            self.refreshTray();
            return .created;
        }
        return .existing;
    }

    pub fn ensureManagement(self: *App) bool {
        if (self.ui.manager.window == null) {
            self.ui.manager.create(self.window, self.db, &self.snapshot, &self.history) catch {
                self.ui.manager.close();
                self.report("管理画面を開けませんでした。");
                return false;
            };
            self.ui.manager.host_sink = self.managementSink();
        }
        return true;
    }

    pub fn openManagement(self: *App, from_palette: bool) void {
        const first_display = self.ui.manager.window == null;
        if (!self.canEdit() or !self.ensureManagement()) return;
        if (self.ui.manager.isEditing()) {
            _ = win.ShowWindow(self.ui.palette.window, win.SW_HIDE);
            self.ui.manager.show();
            return;
        }
        if (from_palette) {
            const lost_automatic_target = self.snapshot.data.preferences.auto_mode and input.browser(self.target) == null;
            const row = if (self.ui.palette.selectedRow()) |selected|
                if (lost_automatic_target and selected.profile_id.len != 0) null else selected
            else
                null;
            self.ui.manager.selectForEditing(
                if (row) |value| value.profile_id else if (lost_automatic_target) "" else self.ui.palette.visibleProfileId(),
                if (row) |value| value.item.id else "",
            ) catch return self.report("編集する弾幕を選択できませんでした。");
            if (lost_automatic_target) {
                self.ui.palette.setDetectedProfile(false);
                self.ui.palette.deferHiddenRefreshSnapshot(&self.snapshot);
                self.refreshTray();
            }
        } else if (first_display and self.snapshot.sharedItems().len() != 0) {
            self.ui.manager.selectForEditing("", self.snapshot.sharedItems().at(0).id) catch
                return self.report("編集する弾幕を選択できませんでした。");
        }
        _ = win.ShowWindow(self.ui.palette.window, win.SW_HIDE);
        self.ui.manager.show();
    }

    pub fn linkFromPalette(self: *App) void {
        if (!self.canEdit() or !self.ensureManagement()) return;
        if (self.ui.manager.isEditing()) {
            _ = win.ShowWindow(self.ui.palette.window, win.SW_HIDE);
            self.ui.manager.show();
            return;
        }
        _ = win.ShowWindow(self.ui.palette.window, win.SW_HIDE);
        self.ui.manager.show();
        self.ui.manager.linkFromPalette();
    }

    pub fn canEdit(self: *const App) bool {
        return interaction.Policy.canEdit(self.interactionState(false));
    }

    pub fn canStartEdit(self: *const App) bool {
        return interaction.Policy.canStartEdit(self.interactionState(false));
    }

    pub fn operationIdle(self: *const App) bool {
        return interaction.Policy.operationIdle(self.interactionState(false));
    }

    pub fn paletteOperationsAllowed(self: *const App) bool {
        // The palette itself owns its transient refresh/search guard.
        return interaction.Policy.paletteOperationsAllowed(self.interactionState(false));
    }

    pub fn updatingViews(self: *const App) bool {
        return self.ui.manager.isRefreshing() or self.ui.palette.isBusy();
    }

    pub fn shortcutAllowed(self: *const App, action: shortcuts.Action) bool {
        return interaction.Policy.shortcutAllowed(self.interactionState(false), action);
    }

    pub fn channelLookupCurrent(self: *const App, origin: ChannelLookupOrigin) bool {
        if (!self.canEdit() or self.target != origin.target or self.queue.generation != origin.generation or
            win.GetForegroundWindow() != origin.foreground) return false;
        var owner: win.DWORD = 0;
        _ = win.GetWindowThreadProcessId(origin.target, &owner);
        return owner == origin.owner;
    }

    pub fn libraryChanged(self: *App) void {
        self.library_revision +%= 1;
        self.refreshSavedPalette();
    }

    pub fn refreshPalette(self: *App) void {
        self.ui.palette.refreshSnapshot(&self.snapshot);
        self.refreshTray();
    }

    pub fn refreshSavedPalette(self: *App) void {
        if (win.IsWindowVisible(self.ui.palette.window) == 0) {
            self.ui.palette.deferHiddenRefreshSnapshot(&self.snapshot);
            self.refreshTray();
            return;
        }
        self.refreshPalette();
        if (management.savedViewWarning(false, self.ui.palette.hasRefreshFailure())) |notice| self.report(notice);
    }

    pub fn paletteContext(self: *const App) PaletteContext {
        return .{ .target = self.target, .generation = self.queue.generation, .library = self.library_revision };
    }

    pub fn paletteTargetCurrent(self: *const App, context: PaletteContext) bool {
        return !self.isQuitting() and self.target == context.target and self.queue.generation == context.generation;
    }

    pub fn paletteContextCurrent(self: *const App, context: PaletteContext) bool {
        return self.paletteTargetCurrent(context) and self.library_revision == context.library;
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

    pub fn showInformation(self: *App, command: u16) void {
        const decision = interaction.Policy.showInformation(self.interactionState(false), command == app_tray.menu_help);
        if (decision == .reject) return;
        const parent = self.dialogParent();
        const activate = decision == .allow_activate;
        switch (command) {
            app_tray.menu_help => {
                self.ui.help.dialog.nested_loop_sink = self.nestedLoopSink();
                self.ui.help.show(parent, .help, true) catch self.notify("使い方を表示できませんでした。");
            },
            app_tray.menu_diag => {
                self.ui.diagnostic_view.dialog.nested_loop_sink = self.nestedLoopSink();
                self.ui.diagnostic_view.show(parent, .{ .diagnostic = .{
                    .source = .{ .context = self, .read = readDiagnosticSnapshot },
                    .version = version,
                } }, activate) catch self.notify("診断情報を表示できませんでした。");
            },
            app_tray.menu_reaction_result => {
                self.ui.reaction_details.dialog.nested_loop_sink = self.nestedLoopSink();
                self.showReactionDetails(parent, activate) catch
                    self.notify("リアクションの実行結果を表示できませんでした。");
            },
            else => unreachable,
        }
    }

    fn showReactionDetails(self: *App, parent: win.HWND, activate: bool) !void {
        if (activate) self.ui.reaction_progress.hide();
        const text = if (self.reactions.result) |result| try result.document(allocator) else null;
        defer if (text) |value| allocator.free(value);
        try self.ui.reaction_details.show(parent, .{ .reaction = text }, activate);
    }

    pub fn showMessageBox(self: *App, parent: win.HWND, value: []const u8, title: [:0]const u16, flags: win.UINT) c_int {
        const guard = self.enterModal(.confirm_box, parent);
        defer guard.end();
        var stack = std.heap.stackFallback(1024, allocator);
        const alloc = stack.get();
        const buffer = std.unicode.utf8ToUtf16LeAllocZ(alloc, value) catch return 0;
        defer alloc.free(buffer);
        return windows.messageBoxW(parent, buffer, title, flags);
    }

    pub fn confirmDialog(context: *anyopaque, parent: win.HWND, text: [:0]const u16, title: [:0]const u16, flags: win.UINT) bool {
        const self: *App = @ptrCast(@alignCast(context));
        const guard = self.enterModal(.confirm_box, parent);
        defer guard.end();
        return windows.messageBoxW(parent, text, title, flags) == win.IDYES;
    }

    pub fn readDiagnosticSnapshot(context: *anyopaque, force_rehash: bool) diagnostic.Snapshot {
        const self: *App = @ptrCast(@alignCast(context));
        return self.diagnosticSnapshotWithRehash(win.GetTickCount64(), force_rehash);
    }

    pub fn diagnosticSnapshot(self: *App, now: u64) diagnostic.Snapshot {
        return self.diagnosticSnapshotWithRehash(now, false);
    }

    pub fn diagnosticSnapshotWithRehash(self: *App, now: u64, force_rehash: bool) diagnostic.Snapshot {
        return .{
            .distribution = self.distributionStatus(force_rehash),
            .browser = diagnostic.Browser.fromName(input.browser(self.target)),
            .operation = self.diag.mode,
            .page_operation = self.diag.page,
            .registration_operation = self.diag.registration,
            .state = self.diag.state orelse .unknown,
            .elapsed_ms = self.diag.elapsed_ms,
            .worker_failure = self.diag.worker_failure,
            .resolve_failure = self.diag.resolve_failure,
            .stop_failure = self.diag.stop_failure,
            .phase = self.diagnosticReactionPhase(now),
            .worker_running = self.isWorkerRunning(),
            .automatic = self.snapshot.data.preferences.auto_mode,
        };
    }

    pub fn distributionStatus(self: *App, force_rehash: bool) diagnostic.Distribution {
        if (self.isSessionEnded()) return .running_unknown;
        if (self.running_digest == null) {
            if (self.executable_hash.waitDigest()) |digest| {
                self.running_digest = digest;
                if (self.running_executable_stat == null) self.running_executable_stat = self.executable_hash.stat;
            }
        }
        const running = self.running_digest orelse return .running_unknown;
        const matched = messages.executableMatchesRunning(self.executable, running, self.running_executable_stat, force_rehash) catch return .disk_unknown;
        return if (matched) .matching else .modified;
    }

    pub fn diagnosticReactionPhase(self: *const App, now: u64) diagnostic.Phase {
        switch (self.reactions.activity) {
            .sending => |sending| {
                const job = sending.job;
                if (job.stop_requested) return .stopping;
                if (!job.active_request and job.shortcut == null and job.completed == 0) {
                    var reading = sending.clock;
                    if (reading.read() < job.due_ns) return .waiting;
                }
                return .running;
            },
            .preparing => |pending| {
                if (pending.generation != self.reactions.generation) return .stopping;
                return if (!self.isWorkerActive() and now < pending.due) .waiting else .running;
            },
            .starting, .idle => {},
        }
        if (self.quickReactionStarting()) return .running;
        if (self.reactionQueued()) return .queued;
        return if (self.reactions.result != null) .finished else .idle;
    }

    pub fn quickReactionStarting(self: *const App) bool {
        const meta = self.reactions.startingMeta() orelse return false;
        return self.queue.active and meta.generation == self.queue.generation;
    }

    pub fn reactionQueued(self: *const App) bool {
        for (self.queue.pending.items) |command| {
            if (command.event.action == .reaction) return true;
        }
        return false;
    }

    pub fn reportState(self: *App, state: diagnostic.State) void {
        self.report(messages.stateNotice(state));
    }

    pub fn report(self: *App, state: []const u8) void {
        const message = messages.noticeText(state);
        self.ui.palette.status(message);
        if (win.IsWindowVisible(self.ui.palette.window) != 0) return;
        if (win.IsWindowVisible(self.ui.reaction_progress.window) != 0 and self.reactions.hide_at == null) return;
        self.showStatusTip(message);
    }

    pub fn notify(self: *App, message: []const u8) void {
        self.ui.palette.status(message);
        if (win.IsWindowVisible(self.ui.palette.window) == 0) self.showStatusTip(message);
    }

    pub fn showStatusTip(self: *App, message: []const u8) void {
        if (self.isQuitting() or self.window == null) return;
        const duration_ms: u32 = spec_constants.status_tip_duration_ms;
        self.ui.status_tip.show(self.window, message, win.GetTickCount64(), duration_ms) catch return;
        if (win.SetTimer(self.window, timer_status_tip, duration_ms, null) == 0) self.ui.status_tip.close();
    }

    pub fn expireStatusTip(self: *App) void {
        const now = win.GetTickCount64();
        self.ui.status_tip.expire(now);
        if (self.ui.status_tip.deadline) |due| {
            const remaining: u32 = @intCast(@max(1, due -| now));
            if (win.SetTimer(self.window, timer_status_tip, remaining, null) == 0) self.ui.status_tip.close();
        } else {
            _ = win.KillTimer(self.window, timer_status_tip);
        }
    }

    pub fn cleanupNotice(self: *const App, cause: anyerror) ?[]const u8 {
        const failure = self.diag.worker_failure orelse return null;
        if (failure.cause != cause or failure.cleanup == null) return null;
        return worker_exit_notice;
    }

    pub fn resolveFailureNotice(self: *const App) []const u8 {
        return if (self.diag.resolve_failure) |failure| failure.message() else "配信者情報を確認できませんでした。";
    }

    pub fn workerFailureDetail(self: *const App, cause: anyerror, buffer: *[256]u8) []const u8 {
        if (self.diag.worker_failure) |failure| {
            if (failure.cause == cause) return failure.format(buffer) catch @errorName(cause);
        }
        return @errorName(cause);
    }

    pub fn workerFailureReason(self: *const App, cause: anyerror) feedback.Reason {
        if (cause == error.PageProofMissing) return .changed;
        const failure = self.diag.worker_failure orelse return .unknown;
        if (failure.cause == cause and !failure.may_have_arrived) return .unavailable;
        return .unknown;
    }

    pub fn shortcutFailureNotice(self: *const App, slot_input: bool, cause: anyerror, buffer: *[512]u8) []const u8 {
        if (self.cleanupNotice(cause)) |notice| return notice;
        const page_recorded = if (self.diag.page) |page_operation| page_operation.latest else false;
        const fallback = if (page_recorded)
            @tagName(self.diag.state orelse .unknown)
        else
            @tagName(self.workerFailureReason(cause));
        if (!slot_input) return fallback;
        const failure = self.diag.worker_failure orelse return fallback;
        if (failure.cause != cause) return fallback;
        const notice = switch (self.diag.mode orelse return fallback) {
            .browser_context => "動画を確認できなかったため、弾幕は入力していません。",
            .resolve => "配信者を確認できなかったため、弾幕は入力していません。",
            .verify_input, .verify_chat => "入力欄を確認できなかったため、弾幕は入力していません。",
            else => return fallback,
        };
        var detail: [256]u8 = undefined;
        const reason = failure.format(&detail) catch return notice;
        return std.fmt.bufPrint(buffer, "{s} {s}", .{ notice, reason }) catch notice;
    }

    pub fn foregroundWindow(self: *const App) win.HWND {
        return self.foreground_reader();
    }

    pub fn foreground(self: *App, target: usize) bool {
        return !self.isQuitting() and target != 0 and windows.number(self.foregroundWindow()) == target;
    }
};
