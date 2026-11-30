//! Leaf desktop worker job payload and input-lease types extracted from `app_state.zig`.
const std = @import("std");
const windows = @import("desktop_win");
const win = windows.api;
const keyboard = @import("input_channel");
const operations = @import("operations.zig");
const feedback = @import("reaction_progress.zig");
const reaction_registration = @import("reaction_registration.zig");
const Preparation = reaction_registration.Preparation;
const transport = @import("worker_client");
const view = @import("palette.zig");
const diagnostic = @import("diagnostics.zig");
const frame = @import("worker_frame");

const allocator = windows.heap;
pub const summary_capacity = 600;

pub const ProgressUpdate = struct {
    text: [summary_capacity]u8 = undefined,
    len: usize,
    phase: feedback.Phase,
    revision: u64,
};

pub const ReactionOrigin = struct {
    target: win.HWND,
    foreground: win.HWND,
    generation: u64,
    revision: u64,
};

pub const PaletteContext = struct {
    target: win.HWND,
    generation: u64,
    library: u64,
};

pub const ChannelLookupOrigin = struct {
    target: win.HWND,
    owner: win.DWORD,
    foreground: win.HWND,
    generation: u64,
};

pub const BrowserCache = union(enum) {
    unknown,
    known: ?[]const u8,
};

pub const PaletteTarget = union(enum) {
    active_window,
    previous_target,
    tray,
    shortcut: operations.QueueTicket,

    pub fn finishShortcut(self: *PaletteTarget, succeeded: bool) void {
        if (self.* == .shortcut) self.shortcut.finish(succeeded);
    }

    pub fn take(self: *PaletteTarget) PaletteTarget {
        return switch (self.*) {
            .active_window => .active_window,
            .previous_target => .previous_target,
            .tray => .tray,
            .shortcut => |*ticket| .{ .shortcut = ticket.take() },
        };
    }

    pub fn deinit(self: *PaletteTarget) void {
        if (self.* == .shortcut) self.shortcut.deinit();
    }
};

pub const DetectSource = union(enum) {
    change_mode,
    show: struct {
        target_source: PaletteTarget = .active_window,
        returning_from: win.HWND = null,
        had_detected: bool = false,
    },

    pub fn deinit(self: *DetectSource) void {
        if (self.* == .show) self.show.target_source.deinit();
    }
};

pub const DetectJob = struct {
    source: DetectSource,
    context: PaletteContext,
    origin: ?win.HWND = null,
    browser_cache: BrowserCache = .unknown,

    pub fn deinit(self: *DetectJob) void {
        self.source.deinit();
    }
};

pub const InputLease = struct {
    target: usize,
    cancellation: keyboard.Cancellation,
    payload: ?keyboard.Payload = null,

    pub fn acquire(target: usize, text: ?[]const u8) !InputLease {
        var cancellation = try keyboard.Cancellation.create();
        errdefer cancellation.close();
        // Option 6A: texts <= 16 KiB travel inline inside the binary IPC frame, skipping SHM creation.
        const payload = if (text) |value|
            if (value.len > frame.inline_payload_max_bytes) try keyboard.Payload.create(&cancellation.token, value) else null
        else
            null;
        return .{
            .target = target,
            .cancellation = cancellation,
            .payload = payload,
        };
    }

    pub fn inlinePayload(text: ?[]const u8) ?[]const u8 {
        const value = text orelse return null;
        return if (value.len <= frame.inline_payload_max_bytes) value else null;
    }

    pub fn cancel(self: *const InputLease) void {
        self.cancellation.cancel();
    }

    pub fn deinit(self: *InputLease) void {
        if (self.payload) |*payload| {
            payload.close();
            self.payload = null;
        }
        self.cancellation.close();
    }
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
    lookup_origin: ChannelLookupOrigin,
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

pub const ShortcutStep = enum {
    browser_context,
    page_focus,
    page_hover,
    slot_resolve,
    commit_input,
};

pub const ShortcutPageDiag = struct {
    started: u64,
    stage: diagnostic.PageStage,
};

pub const ShortcutJob = struct {
    ticket: operations.QueueTicket,
    browser: diagnostic.Browser,
    step: ShortcutStep = .browser_context,
    video: ?operations.VideoId = null,
    page_token: ?operations.PageToken = null,
    page_diag: ?ShortcutPageDiag = null,
    plan: ?operations.InputPlan = null,
    commit_mode: transport.Mode = .input_insert,

    pub fn command(self: *const ShortcutJob) operations.Command {
        return self.ticket.command;
    }

    pub fn take(self: *ShortcutJob) ShortcutJob {
        var out = self.*;
        out.ticket = self.ticket.take();
        self.plan = null;
        return out;
    }

    pub fn deinit(self: *ShortcutJob) void {
        if (self.plan) |*plan| {
            plan.deinit();
            self.plan = null;
        }
        self.ticket.deinit();
    }
};

pub const PaletteInsertStep = enum {
    context,
    commit,
};

pub const PaletteInsertJob = struct {
    owner: PaletteContext,
    plan: operations.InputPlan,
    plan_owned: bool = true,
    auto_profile: bool,
    profile_confirmed: bool,
    step: PaletteInsertStep = .context,
    video: ?operations.VideoId = null,
    page_token: ?operations.PageToken = null,

    pub fn take(self: *PaletteInsertJob) PaletteInsertJob {
        const out = self.*;
        self.plan_owned = false;
        return out;
    }

    pub fn deinit(self: *PaletteInsertJob) void {
        if (self.plan_owned) {
            self.plan.deinit();
            self.plan_owned = false;
        }
    }
};

pub const ReactionContextPurpose = union(enum) {
    start: view.ReactionOptions,
    prepare: transport.Mode,
};

pub const ReactionContextJob = struct {
    origin: ReactionOrigin,
    browser: []const u8,
    purpose: ReactionContextPurpose,
};

pub const ReactionPrepareStep = enum {
    pre_sync,
    operate,
    post_sync,
};

pub const ReactionPrepareJob = struct {
    pending: Preparation,
    step: ReactionPrepareStep,
};

pub const ReactionSendStep = enum {
    sync,
    send,
};

pub const ReactionSendJob = struct {
    generation: u64,
    step: ReactionSendStep,
};

pub const JobState = union(enum) {
    stopping_worker,
    detect_profile: DetectJob,
    resolve_channel: ResolveChannelJob,
    shortcut: ShortcutJob,
    palette_insert: PaletteInsertJob,
    reaction_context: ReactionContextJob,
    reaction_prepare: ReactionPrepareJob,
    reaction_send: ReactionSendJob,

    pub fn deinit(self: *JobState) void {
        switch (self.*) {
            .detect_profile => |*job| job.deinit(),
            .resolve_channel => |*job| job.deinit(),
            .shortcut => |*job| job.deinit(),
            .palette_insert => |*job| job.deinit(),
            else => {},
        }
    }
};

pub const ActiveJob = struct {
    request_id: u64,
    mode: ?transport.Mode,
    bind_page: bool = false,
    page_proof: ?operations.PageToken = null,
    generation: u64 = 0,
    input_lease: ?InputLease = null,
    state: JobState,

    pub fn inputLease(self: *const ActiveJob) ?*const InputLease {
        return if (self.input_lease) |*lease| lease else null;
    }

    pub fn clearInputLease(self: *ActiveJob) void {
        if (self.input_lease) |*lease| {
            lease.deinit();
            self.input_lease = null;
        }
    }

    pub fn hasInputLease(self: *const ActiveJob) bool {
        return self.input_lease != null;
    }

    pub fn cancelInput(self: *const ActiveJob) void {
        if (self.inputLease()) |lease| lease.cancel();
    }

    pub fn cancelInputIfTargetChanged(self: *const ActiveJob, generation_changed: bool, event_window: usize) void {
        if (self.inputLease()) |lease| {
            if (generation_changed or lease.target != event_window) lease.cancel();
        }
    }

    pub fn allowsShortcutSupersede(self: *const ActiveJob) bool {
        return self.state == .shortcut;
    }

    pub fn deinit(self: *ActiveJob) void {
        self.clearInputLease();
        self.state.deinit();
    }
};
