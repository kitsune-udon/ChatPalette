//! In-process Worker entry point: Worker lifecycle, unified operation pipeline, and tool hooks.
const std = @import("std");
const builtin = @import("builtin");
const domain = @import("domain");
pub const protocol = @import("protocol.zig");
pub const oembed = @import("oembed.zig");
const input_ops = @import("input_ops.zig");
const keyboard = @import("keyboard.zig");
const reactions = @import("reactions.zig");
const session = @import("session.zig");
const uia_core = @import("uia_core.zig");
const uia_chrome = @import("uia_chrome.zig");
const win = @import("windows.zig");

pub const keyboard_api = keyboard;
pub const uia_api = uia_core;
pub const win_api = win;
pub const Mode = protocol.Mode;
pub const Reply = protocol.Reply;
pub const RegSnapshot = reactions.RegSnapshot;

const eq = std.mem.eql;

/// Declarative per-mode execution specification unifying document binding, focus policy, and page validation.
pub const OpSpec = struct {
    doc_binding: ?uia_chrome.DocumentLookup = null,
    preserve_focus: bool = false,
    require_scoped: bool = false,
    prefer_full_focused: bool = false,
    fg_loss_state: ?protocol.State = null,
    reconfirm_new_video: bool = false,
    resolve_existing_doc_token: bool = false,
    require_video: bool = false,

    pub fn checksExistingActive(self: OpSpec) bool {
        return self.doc_binding != .focused_only;
    }
};

pub const op_specs = std.EnumArray(Mode, OpSpec).init(.{
    .browser_context = .{
        .doc_binding = .browser_context,
        .preserve_focus = true,
        .reconfirm_new_video = true,
    },
    .resolve = .{
        .doc_binding = .foreground,
        .preserve_focus = true,
        .reconfirm_new_video = true,
    },
    .chat_focus = .{
        .doc_binding = .foreground,
        .prefer_full_focused = true,
        .fg_loss_state = .wrong_window,
        .resolve_existing_doc_token = true,
    },
    .reactions_show = .{
        .doc_binding = .foreground,
        .require_scoped = true,
        .fg_loss_state = .wrong_window,
        .resolve_existing_doc_token = true,
    },
    .reaction_capture = .{
        .require_scoped = true,
        .fg_loss_state = .wrong_window,
        .require_video = true,
    },
    .reaction_check = .{
        .require_scoped = true,
        .fg_loss_state = .wrong_window,
        .require_video = true,
    },
    .reaction_send = .{
        .require_scoped = true,
        .fg_loss_state = .wrong_window,
        .require_video = true,
    },
    .verify_and_insert = .{
        .doc_binding = .focused_only,
        .require_scoped = true,
        .prefer_full_focused = true,
        .fg_loss_state = .wrong_input,
        .resolve_existing_doc_token = true,
    },
    .verify_and_enter = .{
        .doc_binding = .focused_only,
        .require_scoped = true,
        .prefer_full_focused = true,
        .fg_loss_state = .wrong_input,
        .resolve_existing_doc_token = true,
    },
    .chat_focus_and_clear = .{
        .doc_binding = .foreground,
        .require_scoped = true,
        .prefer_full_focused = true,
        .fg_loss_state = .wrong_window,
        .resolve_existing_doc_token = true,
    },
});

pub fn documentBinding(req: protocol.TypedRequest) ?uia_chrome.DocumentLookup {
    if (req.page != .bind) return null;
    return op_specs.get(req.mode()).doc_binding;
}

pub const Worker = struct {
    pub const RequestContext = session.RequestContext;
    pub const MetadataFetchFn = *const fn (?*anyopaque, std.mem.Allocator, protocol.VideoId, protocol.ExecutionToken) anyerror!oembed.Metadata;

    client: uia_core.UiaCore,
    sessions: session.PageSessionCache = .{},
    registry: reactions.Registry = .{ .allocator = std.heap.c_allocator },
    http: oembed.HttpClient = .{ .allocator = std.heap.c_allocator },
    metadata_cache: ?*oembed.SharedMetadataCache = null,
    oembed_cancel: ?*oembed.CancelSlot = null,
    resolve_oembed: bool = false,
    needs_reinit: bool = false,
    metadata_fetch_fn: if (builtin.is_test) ?MetadataFetchFn else void = if (builtin.is_test) null else {},
    metadata_fetch_ctx: if (builtin.is_test) ?*anyopaque else void = if (builtin.is_test) null else {},

    pub fn init() !Worker {
        return .{
            .client = try uia_core.UiaCore.init(),
            .resolve_oembed = true,
        };
    }

    pub fn deinit(self: *Worker) void {
        self.http.deinit();
        self.sessions.deinit();
        self.registry.deinit();
        self.client.deinit();
    }

    /// Tears down all COM-apartment-bound handles (sessions, registry conditions, and UIA core)
    /// and marks the worker for lazy re-initialization on the next request.
    pub fn resetComApartment(self: *Worker) void {
        self.sessions.deinit();
        self.registry.resetConditions();
        self.client.deinit();
        self.needs_reinit = true;
    }

    fn canResolveMetadata(self: *const Worker) bool {
        if (self.resolve_oembed) return true;
        if (builtin.is_test) return self.metadata_fetch_fn != null;
        return false;
    }

    fn resolveMetadata(
        self: *Worker,
        out_alloc: std.mem.Allocator,
        video: uia_core.Video,
        exec: protocol.ExecutionToken,
        skip_cache: bool,
    ) anyerror!oembed.Metadata {
        if (exec.isCancelled()) return error.WorkerRequestCancelled;
        const deadline = exec.deadline orelse protocol.deadlineAfter(protocol.resolve_total_ms);
        try protocol.checkDeadline(deadline);
        if (builtin.is_test) {
            if (self.metadata_fetch_fn) |fetch_fn| {
                return fetch_fn(self.metadata_fetch_ctx, out_alloc, video, exec);
            }
        }
        if (skip_cache) {
            return oembed.SharedMetadataCache.fetchAndStore(
                self.metadata_cache,
                &self.http,
                out_alloc,
                video,
                deadline,
                exec.shared,
                exec.cancel_epoch,
                self.oembed_cancel,
            );
        }
        return oembed.SharedMetadataCache.resolveVideo(
            self.metadata_cache,
            &self.http,
            out_alloc,
            video,
            deadline,
            exec.shared,
            exec.cancel_epoch,
            self.oembed_cancel,
        );
    }

    const MetadataGateResult = enum { matched_cached, matched_live, aborted };

    /// Resolves YouTube oEmbed metadata directly into `out_alloc` with zero intermediate copy.
    /// Distinguishes zero-I/O cache hits (`.matched_cached`) from live network fetches (`.matched_live`)
    /// so callers only invalidate pre-network UIA observations when network I/O actually occurred.
    fn resolveMetadataIntoReply(
        self: *Worker,
        out_alloc: std.mem.Allocator,
        video: uia_core.Video,
        exec: protocol.ExecutionToken,
        expected_channel: ?[]const u8,
        reply: *Reply,
    ) !MetadataGateResult {
        var skip_cache = false;
        // Zero-allocation fast path when checking `expected_channel` against `SharedMetadataCache`.
        if (expected_channel) |expected| {
            const has_test_override = if (builtin.is_test) self.metadata_fetch_fn != null else false;
            if (!has_test_override) {
                if (self.metadata_cache) |shared_cache| {
                    switch (shared_cache.matchChannelCached(out_alloc, video, expected)) {
                        .miss => skip_cache = true,
                        .matched => return .matched_cached,
                        .mismatch => |meta| {
                            reply.clearPayload();
                            reply.state = .changed;
                            reply.allocator = out_alloc;
                            reply.payload = .{ .resolved = .{ .author = meta.author, .channel = meta.channel } };
                            return .aborted;
                        },
                        .err => |err| {
                            if (err == error.OutOfMemory) return error.OutOfMemory;
                            reply.state = .unavailable;
                            if (protocol.ResolveFailureKind.fromError(err)) |re| reply.payload = .{ .resolve_err = re };
                            return .aborted;
                        },
                    }
                }
            }
        }
        if (self.resolveMetadata(out_alloc, video, exec, skip_cache)) |meta| {
            if (expected_channel) |expected| {
                if (std.mem.eql(u8, meta.channel, expected)) {
                    meta.deinit(out_alloc);
                    return .matched_live;
                }
                reply.clearPayload();
                reply.state = .changed;
                reply.allocator = out_alloc;
                reply.payload = .{ .resolved = .{ .author = meta.author, .channel = meta.channel } };
                return .aborted;
            }
            reply.clearPayload();
            reply.state = .ok;
            reply.allocator = out_alloc;
            reply.payload = .{ .resolved = .{ .author = meta.author, .channel = meta.channel } };
            return .matched_live;
        } else |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (err == error.WorkerRequestCancelled) {
                reply.state = .cancelled;
            } else {
                reply.state = .unavailable;
                if (protocol.ResolveFailureKind.fromError(err)) |re| reply.payload = .{ .resolve_err = re };
            }
            return .aborted;
        }
    }

    pub fn setRegistrationSnapshot(self: *Worker, snapshot: ?*reactions.RegSnapshot) !void {
        if (try self.registry.setSnapshot(snapshot)) {
            self.sessions.clearAllReactions();
        }
    }

    fn inputRuntime(self: *Worker) input_ops.Runtime {
        return .{
            .client = &self.client,
            .sessions = &self.sessions,
        };
    }

    fn reactionRuntime(self: *Worker) reactions.Runtime {
        return .{
            .client = &self.client,
            .sessions = &self.sessions,
            .registry = &self.registry,
        };
    }

    // ========================================================================
    // Explicit Execution Primitives
    // ========================================================================

    const AcquiredWindow = struct {
        window: *uia_core.Window,
        video: uia_core.Video,
    };

    fn acquireWindow(
        self: *Worker,
        allocator: std.mem.Allocator,
        req: protocol.TypedRequest,
        policy: OpSpec,
        has_existing_session: bool,
        exec: protocol.ExecutionToken,
        obs: *uia_chrome.RequestObservation,
        reply: *Reply,
    ) !?AcquiredWindow {
        const fg_loss_state = policy.fg_loss_state;
        if (exec.isCancelled()) {
            reply.state = .cancelled;
            return null;
        }
        if (!builtin.is_test and fg_loss_state != null and @intFromPtr(win.core.GetForegroundWindow()) != req.hwnd) {
            reply.state = fg_loss_state.?;
            return null;
        }
        var evicted_stale_window = false;
        const window = try uia_chrome.windowForTracked(&self.client, req.hwnd, &evicted_stale_window);
        if (evicted_stale_window) {
            self.sessions.evictWindow(req.hwnd);
            if (has_existing_session) {
                reply.state = .changed;
                return null;
            }
        }
        if (fg_loss_state) |fg_loss| {
            if (!window.isForeground()) {
                reply.state = fg_loss;
                return null;
            }
        }
        if (exec.isCancelled()) {
            reply.state = .cancelled;
            return null;
        }
        const video = try uia_chrome.readVideoObservedWithToken(&self.client, window, obs, exec, allocator) orelse {
            self.sessions.clearFocus();
            return null;
        };
        self.sessions.clearFocusIfVideoDiffers(video);
        reply.video_id = video;
        return .{ .window = window, .video = video };
    }

    fn resolvePage(
        self: *Worker,
        allocator: std.mem.Allocator,
        window: *uia_core.Window,
        video: uia_core.Video,
        req_video: ?protocol.VideoId,
        owned_doc: *win.ComPtr(win.Element),
        initial_page: session.BoundPage,
        exec: protocol.ExecutionToken,
        policy: OpSpec,
        obs: *uia_chrome.RequestObservation,
        reply: *Reply,
    ) !?session.BoundPage {
        var page = initial_page;
        if (page.lookup) |lookup| {
            const doc_budget = protocol.WaitBudget.fromToken(exec, self.client.cold_document_wait_ms, self.client.cold_document_poll_ms);
            const budgeted = try uia_chrome.findDocumentObservedBudgeted(&self.client, window, lookup, obs, doc_budget);
            switch (budgeted.result) {
                .document => |doc| {
                    owned_doc.* = doc;
                    page.document = owned_doc.get().?;
                    page.polled = budgeted.polled;
                },
                .wrong_window => {
                    if (policy.fg_loss_state) |fg_loss| {
                        reply.state = fg_loss;
                        return null;
                    }
                },
                .cancelled => {
                    reply.state = .cancelled;
                    return null;
                },
                .no_focused_document => {
                    reply.state = policy.fg_loss_state orelse .wrong_input;
                    return null;
                },
                .changed => {},
            }
        }
        if (exec.isCancelled()) {
            reply.state = .cancelled;
            return null;
        }
        if (page.lookup != null and page.document == null) {
            reply.state = .changed;
            return null;
        }
        const ctx: RequestContext = .{
            .window = window,
            .video = video,
            .page = page,
            .fg_loss_state = policy.fg_loss_state orelse .wrong_window,
            .exec = exec,
            .obs = obs,
            .scratch = allocator,
        };
        if (!try self.validateResolvedPage(ctx, req_video, policy, reply)) return null;
        if (policy.resolve_existing_doc_token and !page.token_resolved) {
            if (page.document) |doc| {
                page.token = try self.sessions.resolveDocToken(&self.client, window.hwnd, doc, video);
                page.token_resolved = true;
            }
        }
        return page;
    }

    pub fn validateResolvedPage(
        self: *Worker,
        ctx: RequestContext,
        req_video: ?protocol.VideoId,
        policy: OpSpec,
        reply: *Reply,
    ) !bool {
        if (ctx.page.saved_video) |saved_vid| {
            if (!eq(u8, &saved_vid, &ctx.video)) {
                reply.state = .changed;
                return false;
            }
        }
        if (req_video) |expected| {
            if (!eq(u8, &ctx.video, &expected)) {
                reply.state = .changed;
                return false;
            }
        } else if (policy.require_video) {
            reply.state = .changed;
            return false;
        }
        if (ctx.page.document) |doc| {
            if (ctx.page.lookup) |lookup| {
                if (lookup == .foreground and !ctx.window.isForeground()) {
                    reply.state = policy.fg_loss_state orelse .changed;
                    return false;
                }
                const video_still_fresh = !ctx.page.polled and ctx.obs.matchesKnownVideo(ctx.video);
                if (policy.reconfirm_new_video and !video_still_fresh and !try session.sameVideoObserved(&self.client, ctx.window, ctx.video, ctx.obs, ctx.exec, ctx.scratch)) {
                    reply.state = .changed;
                    return false;
                }
            } else if (policy.checksExistingActive()) {
                switch (try uia_chrome.documentActiveStateObserved(&self.client, ctx.window, doc, ctx.obs, ctx.exec)) {
                    .active => {},
                    .wrong_window => {
                        reply.state = policy.fg_loss_state orelse .wrong_window;
                        return false;
                    },
                    .changed => {
                        reply.state = .changed;
                        return false;
                    },
                }
            }
        }
        return true;
    }

    fn commitPageBinding(
        self: *Worker,
        mode: Mode,
        ctx: RequestContext,
        verified_input: ?*const session.VerifiedInput,
        reply: *Reply,
    ) !void {
        const doc = ctx.page.document orelse return;
        if (!reply.state.bindsPageProof(mode)) return;
        self.commitPageBindingInner(mode, ctx, doc, verified_input, reply) catch |failure| {
            if (reply.state.bindsPageProof(mode)) {
                reply.state = if (mode.retainsOutcome()) .unknown else .unavailable;
            }
            return failure;
        };
    }

    fn commitPageBindingInner(
        self: *Worker,
        mode: Mode,
        ctx: RequestContext,
        doc: *win.Element,
        verified_input: ?*const session.VerifiedInput,
        reply: *Reply,
    ) !void {
        const known_tok = ctx.page.token orelse if (!ctx.page.token_resolved)
            try self.sessions.resolveDocToken(&self.client, ctx.window.hwnd, doc, ctx.video)
        else
            null;
        const tok = known_tok orelse self.sessions.insertPageSession(ctx.window.hwnd, doc, ctx.video);
        if (verified_input) |vi| {
            if (vi.element.get()) |el| {
                if (!vi.stored) self.sessions.storeInput(ctx.window.hwnd, tok, ctx.video, el, vi.kind);
            }
        }
        if (mode == .chat_focus) self.sessions.bindFocusPageToken(ctx.window.hwnd, tok);
        reply.page = tok;
    }

    // ========================================================================
    // Public Entry Points & Unified Operation Pipeline
    // ========================================================================

    /// Execute a request and return an owned `protocol.Reply` allocated directly in `out_alloc`.
    pub fn handle(
        self: *Worker,
        out_alloc: std.mem.Allocator,
        scratch_alloc: std.mem.Allocator,
        req: protocol.TypedRequest,
        work_deadline: ?u64,
        shared: ?*protocol.SharedState,
        cancel_epoch: ?u32,
    ) !protocol.Reply {
        var reply: Reply = .{ .window_num = req.hwnd };
        errdefer reply.deinit();
        const reports_resolve_err = req.op == .resolve or
            (req.op == .verify_and_insert and req.op.verify_and_insert.expected_channel.len != 0);
        if (self.needs_reinit) {
            self.client.reinit() catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                if (reports_resolve_err) {
                    reply = Reply.initResolveError(req.hwnd, protocol.ResolveFailureKind.fromError(err) orelse .automation, "", null);
                } else {
                    reply.state = .unavailable;
                }
                return reply;
            };
            self.needs_reinit = false;
        }
        if (!self.client.isReady()) {
            reply.state = .unavailable;
            return reply;
        }
        var resolve_gate_passed = false;
        self.executeWithAllocators(out_alloc, scratch_alloc, req, .{
            .deadline = work_deadline,
            .shared = shared,
            .cancel_epoch = cancel_epoch,
        }, &resolve_gate_passed, &reply) catch |failure| {
            if (failure == error.OutOfMemory) return error.OutOfMemory;
            if (failure == error.AutomationDisconnected) {
                self.sessions.evictWindow(req.hwnd);
                self.client.evictWindow(req.hwnd);
                // Only tear down the entire COM/MTA apartment if IUIAutomation itself is disconnected;
                // a single crashed browser tab/window should only evict its own window/session cache.
                if (self.client.com_initialized and !self.isAutomationProxyHealthy()) {
                    self.resetComApartment();
                }
            } else if (failure == error.AutomationUnavailable or failure == error.AutomationTimeout) {
                self.sessions.evictWindow(req.hwnd);
                self.client.evictWindow(req.hwnd);
            }
            if (!req.mode().retainsOutcome()) {
                reply.deinit();
                reply = .{ .window_num = req.hwnd };
                if (failure == error.WorkerRequestCancelled) reply.state = .cancelled;
            } else {
                reply.clearPayload();
                if (failure == error.WorkerRequestCancelled and reply.state == .unavailable) reply.state = .cancelled;
            }
            if (reply.state == .unavailable and reports_resolve_err and !resolve_gate_passed) {
                if (protocol.ResolveFailureKind.fromError(failure)) |re| {
                    reply.payload = .{ .resolve_err = re };
                }
            }
        };
        return reply;
    }

    fn isAutomationProxyHealthy(self: *const Worker) bool {
        const auto = self.client.automation.get() orelse return false;
        if (auto.lpVtbl.*.GetRootElement != null) {
            var root = win.objectOrNull(win.Element, "GetRootElement", auto, .{}) catch return false;
            root.deinit();
            return true;
        }
        var cond = win.objectOrNull(win.Condition, "get_ControlViewCondition", auto, .{}) catch return false;
        cond.deinit();
        return true;
    }

    pub fn execute(self: *Worker, allocator: std.mem.Allocator, req: protocol.TypedRequest, reply: *Reply) !void {
        comptime std.debug.assert(builtin.is_test);
        var gate_passed = false;
        return self.executeWithAllocators(allocator, allocator, req, .{}, &gate_passed, reply);
    }

    pub fn executeWithContext(
        self: *Worker,
        allocator: std.mem.Allocator,
        req: protocol.TypedRequest,
        exec: protocol.ExecutionToken,
        reply: *Reply,
    ) !void {
        comptime std.debug.assert(builtin.is_test);
        var gate_passed = false;
        return self.executeWithAllocators(allocator, allocator, req, exec, &gate_passed, reply);
    }

    fn executeWithAllocators(
        self: *Worker,
        out_alloc: std.mem.Allocator,
        allocator: std.mem.Allocator,
        req: protocol.TypedRequest,
        exec: protocol.ExecutionToken,
        resolve_gate_passed: *bool,
        reply: *Reply,
    ) !void {
        self.sessions.pruneDeadSessions();
        const mode = req.mode();
        const policy = op_specs.get(mode);
        if (exec.isCancelled()) {
            reply.state = .cancelled;
            return;
        }
        if (exec.deadline) |d| try protocol.checkDeadline(d);

        var proof = self.sessions.consumeFocus(policy.preserve_focus, req.hwnd);
        defer if (proof) |*p| p.deinit();

        if (req.hwnd == 0) {
            if (policy.fg_loss_state) |st| reply.state = st;
            return;
        }

        // Validate focus_token proof upfront for verify_and_insert / verify_and_enter.
        var expected_input: ?*win.Element = null;
        var expected_focus_video: ?uia_core.Video = null;
        const focus_token: ?protocol.FocusToken = switch (req.op) {
            .verify_and_insert => |r| r.focus_token,
            .verify_and_enter => |r| r.focus_token,
            else => null,
        };
        if (focus_token) |tok| {
            const value = proof orelse {
                reply.state = .wrong_input;
                return;
            };
            const pid_ok = (builtin.is_test and value.window_pid == 0) or
                (value.window_pid != 0 and win.windowProcessId(req.hwnd) == value.window_pid);
            if (value.hwnd != req.hwnd or !pid_ok or !eq(u8, &tok, &value.token)) {
                reply.state = .wrong_input;
                return;
            }
            expected_input = value.element.get();
            expected_focus_video = value.video;
        }

        // Validate page-target preconditions fail-fast before any COM/UIA lookup.
        var owned_doc: win.ComPtr(win.Element) = .{};
        defer owned_doc.deinit();
        const initial_page: session.BoundPage = switch (req.page) {
            .none => blk: {
                if (policy.require_scoped) {
                    reply.state = .changed;
                    return;
                }
                break :blk .{};
            },
            .bind => blk: {
                const lookup = documentBinding(req) orelse {
                    reply.state = .changed;
                    return;
                };
                break :blk .{ .lookup = lookup };
            },
            .token => |tok| blk: {
                const saved = self.sessions.pageProof(req.hwnd, tok) orelse {
                    reply.state = .changed;
                    return;
                };
                owned_doc = saved.element.clone();
                break :blk .{
                    .document = owned_doc.get().?,
                    .token = saved.token,
                    .token_resolved = true,
                    .saved_video = saved.video,
                };
            },
        };

        var obs: uia_chrome.RequestObservation = .{ .prefer_full_focused = policy.prefer_full_focused };
        defer obs.deinit();

        const win_ctx = (try self.acquireWindow(
            allocator,
            req,
            policy,
            initial_page.token != null,
            exec,
            &obs,
            reply,
        )) orelse return;

        if (expected_focus_video) |expected_vid| {
            if (!eq(u8, &expected_vid, &win_ctx.video)) {
                reply.state = .wrong_input;
                return;
            }
        }

        const bound_page = (try self.resolvePage(
            allocator,
            win_ctx.window,
            win_ctx.video,
            req.video,
            &owned_doc,
            initial_page,
            exec,
            policy,
            &obs,
            reply,
        )) orelse return;

        if (exec.isCancelled()) {
            reply.state = .cancelled;
            return;
        }
        if (exec.deadline) |d| try protocol.checkDeadline(d);

        // Single-roundtrip auto-mode channel gate before touching focus/keyboard.
        if (req.op == .verify_and_insert and req.op.verify_and_insert.expected_channel.len != 0 and self.canResolveMetadata()) {
            switch (try self.resolveMetadataIntoReply(out_alloc, win_ctx.video, exec, req.op.verify_and_insert.expected_channel, reply)) {
                .aborted => return,
                .matched_cached => resolve_gate_passed.* = true,
                // Only invalidate pre-network focus/video observations when network I/O actually occurred.
                .matched_live => {
                    resolve_gate_passed.* = true;
                    obs.resetForRecheck();
                },
            }
        }

        var verified_input: session.VerifiedInput = .{};
        defer verified_input.deinit();

        const ctx: RequestContext = .{
            .window = win_ctx.window,
            .video = win_ctx.video,
            .page = bound_page,
            .fg_loss_state = policy.fg_loss_state orelse .wrong_window,
            .exec = exec,
            .obs = &obs,
            .scratch = allocator,
        };

        switch (req.op) {
            .browser_context => reply.state = .ok,
            .resolve => {
                if (self.canResolveMetadata()) {
                    _ = try self.resolveMetadataIntoReply(out_alloc, win_ctx.video, exec, null, reply);
                } else {
                    reply.state = .ok;
                }
            },
            .chat_focus => try input_ops.moveFocus(self.inputRuntime(), ctx, &verified_input, reply),
            .reactions_show => try reactions.hover(self.reactionRuntime(), ctx, reply),
            .reaction_capture => |r| try reactions.captureReaction(self.reactionRuntime(), out_alloc, ctx, .{ .x = r.x, .y = r.y }, reply),
            .reaction_check => try reactions.react(self.reactionRuntime(), ctx, null, reply),
            .reaction_send => |r| try reactions.react(self.reactionRuntime(), ctx, r.reaction, reply),
            .verify_and_insert => |r| try input_ops.verifyAndCommit(
                self.inputRuntime(),
                ctx,
                .{ .insert = r.text },
                .inserted,
                expected_input,
                expected_input != null,
                &verified_input,
                reply,
            ),
            .verify_and_enter => try input_ops.verifyAndCommit(
                self.inputRuntime(),
                ctx,
                .enter,
                .enter_sent,
                expected_input,
                true,
                &verified_input,
                reply,
            ),
            .chat_focus_and_clear => try input_ops.chatFocusAndClear(self.inputRuntime(), ctx, &verified_input, reply),
        }

        try self.commitPageBinding(mode, ctx, &verified_input, reply);
    }
};

test {
    _ = protocol;
    _ = oembed;
    _ = keyboard;
    _ = @import("worker_session_tests.zig");
    _ = @import("worker_input_tests.zig");
    _ = @import("worker_reaction_tests.zig");
    _ = @import("worker_uia_tests.zig");
    _ = @import("windows_test.zig");
    _ = win;
    _ = input_ops;
    _ = reactions;
}
