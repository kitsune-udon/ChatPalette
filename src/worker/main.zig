//! Level 6 Worker entry point: named-pipe server, request dispatch, and external tool hooks.
const std = @import("std");
const builtin = @import("builtin");
const domain = @import("domain");
const spec_constants = @import("spec_constants");
const framing = @import("worker_frame");
const resolution = @import("resolve_deadline");
const input_ops = @import("input_ops.zig");
const keyboard = @import("worker_keyboard");
const metadata = @import("metadata.zig");
const pages = @import("pages.zig");
const reaction_ops = @import("reaction_ops.zig");
const reactions = @import("reactions.zig");
const session = @import("session.zig");
const uia = @import("uia.zig");
const win = @import("windows.zig");

pub const keyboard_api = keyboard;
pub const uia_api = uia;

comptime {
    if (pages.focus_wait_ms != spec_constants.focus_wait_ms) @compileError("focus_wait_ms mismatch");
    if (uia.default_cold_document_wait_ms != spec_constants.cold_document_wait_ms) @compileError("cold_document_wait_ms mismatch");
    if (uia.default_cold_document_poll_ms != spec_constants.cold_document_poll_ms) @compileError("cold_document_poll_ms mismatch");
    if (uia.address_cache_max != spec_constants.address_cache_max) @compileError("address_cache_max mismatch");
    if (session.chat_cache_slots != spec_constants.chat_cache_slots) @compileError("chat_cache_slots mismatch");
}

const eq = std.mem.eql;

const ResolveTarget = struct {
    worker: *Worker,
    window: *uia.Window,
    video: uia.Video,
    page: ?*win.Element,
    deadline: u64,

    pub fn confirm(self: ResolveTarget, from_cache: bool) !bool {
        try resolution.check(self.deadline);
        if (!from_cache) {
            if (!try session.sameVideo(&self.worker.client, self.window, self.video)) return false;
            if (self.page) |doc| {
                try resolution.check(self.deadline);
                if (!try self.worker.client.documentIsActive(self.window, doc)) return false;
            }
        }
        return true;
    }
};

/// Internal hooks exposed for development tools and integration fixtures.
pub const tool_hooks = struct {
    pub const UiaClientWindow = uia.Window;
    pub const VideoContext = domain.youtube.VideoContext;
    pub const pages_api = pages;
    pub const browserName = reactions.browserName;
    pub const supportedBrowser = domain.browser.supported;
};
// Preserved top-level compatibility alias for tests/integration/clean_install_scenario.zig.
pub const win_api = win;

const Handle = win.sdk.HANDLE;

pub const Mode = framing.Mode;
pub const Request = framing.ParsedRequest;
pub const Reply = session.Reply;
pub const chat_cache_slots = session.chat_cache_slots;

pub fn documentBinding(req: Request) ?uia.DocumentLookup {
    if (!eq(u8, req.page, "bind")) return null;
    return switch (req.mode.spec().bind_kind) {
        .none => null,
        .browser_context => .browser_context,
        .foreground => .foreground,
        .focused_only => .focused_only,
    };
}

pub fn parseRequest(frame: []const u8) !Request {
    return framing.ParsedRequest.parse(frame);
}

fn readExactly(pipe: Handle, buffer: []u8) !void {
    var offset: usize = 0;
    while (offset < buffer.len) {
        var count: u32 = 0;
        if (win.sdk.ReadFile(pipe, buffer[offset..].ptr, @intCast(buffer.len - offset), &count, null) == 0) {
            if (win.sdk.GetLastError() == win.sdk.ERROR_BROKEN_PIPE and offset == 0) return error.EndOfStream;
            return error.ReadFailed;
        }
        if (count == 0) return error.EndOfStream;
        offset += count;
    }
}

pub fn frameSize(header: *const framing.Header) !usize {
    return framing.decodeLength(header) orelse error.InvalidFrame;
}

fn writeExactly(pipe: Handle, data: []const u8) !void {
    var offset: usize = 0;
    while (offset < data.len) {
        var count: u32 = 0;
        if (win.sdk.WriteFile(pipe, data[offset..].ptr, @intCast(data.len - offset), &count, null) == 0 or count == 0)
            return error.WriteFailed;
        offset += count;
    }
}

pub const Worker = struct {
    pub const RequestContext = session.RequestContext;

    client: uia.Client,
    focus: ?session.FocusProof = null,
    prepared_input: ?session.PreparedInput = null,
    input_pipe: Handle = null,
    sessions: session.PageSessionCache = .{},
    registry: reactions.Registry = .{ .allocator = std.heap.c_allocator },
    cache: metadata.Cache = .{ .allocator = std.heap.c_allocator },

    pub fn init() !Worker {
        return .{ .client = try uia.Client.init() };
    }

    pub fn deinit(self: *Worker) void {
        if (self.focus) |*focus| focus.deinit();
        if (self.prepared_input) |*prepared| prepared.deinit();
        self.sessions.deinit();
        self.registry.deinit();
        self.cache.deinit();
        self.client.deinit();
    }

    fn inputRuntime(self: *Worker) input_ops.Runtime {
        return .{
            .client = &self.client,
            .sessions = &self.sessions,
            .focus = &self.focus,
            .prepared_input = &self.prepared_input,
        };
    }

    fn reactionRuntime(self: *Worker) reaction_ops.Runtime {
        return .{
            .client = &self.client,
            .registry = &self.registry,
        };
    }

    fn consumeFocusProof(self: *Worker, mode: Mode, hwnd: usize) ?session.FocusProof {
        if (mode.spec().preserves_focus_proof) {
            if (self.focus) |saved| {
                if (saved.hwnd != hwnd) {
                    self.focus = null;
                    return saved;
                }
            }
            return null;
        }
        const saved = self.focus;
        self.focus = null;
        return saved;
    }

    const AuthAndProof = struct {
        binding: ?uia.DocumentLookup,
        existing: ?*const session.PageProof,
        requires_focus_proof: bool,
    };

    /// Phase 1: Validate HWND, page-proof scoping, prepared input, and FocusProof token/HWND once.
    fn validateAuthAndProof(
        self: *Worker,
        req: Request,
        mode_spec: framing.ModeSpec,
        proof: ?*const session.FocusProof,
        prepared_input: ?*const session.PreparedInput,
        reply: *Reply,
    ) ?AuthAndProof {
        if (req.hwnd == 0) {
            if (mode_spec.changesPage()) reply.state = mode_spec.foregroundLossState() orelse .wrong_window;
            return null;
        }
        const requires_focus_proof = req.mode == .verify_chat or req.token.len != 0;
        if (requires_focus_proof) {
            const value = proof orelse {
                reply.state = .wrong_input;
                return null;
            };
            if (value.hwnd != req.hwnd or !eq(u8, req.token, &value.token)) {
                reply.state = .wrong_input;
                return null;
            }
        }
        const scoped = req.page.len != 0;
        const binding = documentBinding(req);
        const existing = if (scoped and binding == null) self.sessions.pageProof(req.hwnd, req.page) else null;
        if (mode_spec.requiresPrepared() and (existing == null or prepared_input == null or
            !eq(u8, req.page, &prepared_input.?.page_token)))
        {
            reply.state = .changed;
            return null;
        }
        if ((mode_spec.requiresScoped() or scoped) and existing == null and binding == null) {
            reply.state = .changed;
            return null;
        }
        return .{
            .binding = binding,
            .existing = existing,
            .requires_focus_proof = requires_focus_proof,
        };
    }

    const AcquiredPage = struct {
        window: *uia.Window,
        video: uia.Video,
        permit: ?keyboard.Authorization = null,
        new_document: win.ComPtr(win.Element) = .{},

        fn deinit(self: *AcquiredPage) void {
            self.new_document.deinit();
            if (self.permit) |*p| p.close();
        }
    };

    /// Phase 2: Acquire window, fail-closed foreground & cancel permit checks, read video, and bind document if requested.
    fn acquireWindowAndPage(
        self: *Worker,
        req: Request,
        mode_spec: framing.ModeSpec,
        auth: AuthAndProof,
        obs: *uia.RequestObservation,
        reply: *Reply,
    ) !?AcquiredPage {
        // Reject background foreground-required requests before touching the Window LRU cache.
        if (!builtin.is_test and mode_spec.requiresForeground() and @intFromPtr(win.sdk.GetForegroundWindow()) != req.hwnd) {
            reply.state = mode_spec.foregroundLossState() orelse .wrong_input;
            return null;
        }
        const window = try self.client.windowFor(req.hwnd);
        if (mode_spec.requiresForeground()) {
            // Fail closed before readVideo / OpenEventW / SHM mapping when target window is not foreground.
            // For PageToken=bind on changesPage, findDocumentObserved validates foreground focus ownership in one cached call.
            const fg_ok = if (mode_spec.changesPage() and auth.existing == null and auth.binding == null)
                try self.client.foregroundObserved(window, obs)
            else
                window.isForeground();
            if (!fg_ok) {
                reply.state = mode_spec.foregroundLossState() orelse .wrong_input;
                return null;
            }
        }
        var acquired: AcquiredPage = .{ .window = window, .video = undefined };
        errdefer acquired.deinit();
        if (mode_spec.requiresCancelToken()) {
            const opened = keyboard.Authorization.open(req.cancel_token, self.input_pipe) catch {
                reply.state = .cancelled;
                return null;
            };
            acquired.permit = opened;
            if (!opened.live()) {
                acquired.deinit();
                reply.state = .cancelled;
                return null;
            }
        }
        const permit_ptr: ?*const keyboard.Authorization = if (acquired.permit) |*p| p else null;
        // Reading the browser chrome first also makes its accessibility tree available on a cold request.
        acquired.video = try self.client.readVideo(window) orelse {
            if (self.focus) |*saved| {
                saved.deinit();
                self.focus = null;
            }
            acquired.deinit();
            return null;
        };
        if (self.focus) |*saved| {
            if (!eq(u8, &saved.video, &acquired.video)) {
                saved.deinit();
                self.focus = null;
            }
        }
        reply.video = acquired.video;
        if (auth.binding) |lookup| {
            const doc_budget: uia.WaitBudget = .{
                .resolve_deadline = req.resolve_deadline,
                .permit = permit_ptr,
                .max_wait_ms = self.client.cold_document_wait_ms,
                .poll_ms = self.client.cold_document_poll_ms,
            };
            switch (try self.client.findDocumentObservedBudgeted(window, lookup, obs, doc_budget)) {
                .document => |doc| acquired.new_document = doc,
                .wrong_window => {
                    if (mode_spec.requiresForeground()) {
                        acquired.deinit();
                        reply.state = mode_spec.foregroundLossState() orelse .wrong_input;
                        return null;
                    }
                },
                .cancelled => {
                    acquired.deinit();
                    reply.state = .cancelled;
                    return null;
                },
                .no_focused_document => {
                    acquired.deinit();
                    reply.state = mode_spec.foregroundLossState() orelse .wrong_input;
                    return null;
                },
                .changed => {},
            }
        }
        if (permit_ptr) |p| {
            if (!p.live()) {
                acquired.deinit();
                reply.state = .cancelled;
                return null;
            }
        }
        return acquired;
    }

    /// Phase 4: Single post-success page-binding point for all modes (including `.resolve`),
    /// sharing `State.bindsPageProof` as the SSOT with the Desktop side.
    fn commitPageBinding(self: *Worker, ctx: RequestContext, resolved_doc_token: bool, reply: *Reply) !void {
        const doc = ctx.page orelse return;
        if (!reply.state.bindsPageProof(ctx.mode)) return;
        const known_tok = ctx.page_token orelse if (!resolved_doc_token)
            try self.sessions.resolveDocToken(&self.client, ctx.window.hwnd, doc, ctx.video)
        else
            null;
        const tok = if (known_tok) |existing_tok| blk: {
            if (ctx.verified_chat) |chat_slot| {
                if (chat_slot.get()) |chat_el| {
                    self.sessions.storeChat(ctx.window.hwnd, existing_tok, ctx.video, chat_el);
                }
            }
            if (ctx.existing == null) self.sessions.promoteUnboundChat(&self.client, ctx.window, doc, ctx.video, existing_tok);
            break :blk existing_tok;
        } else blk: {
            const inserted = try self.sessions.insertPageProof(&self.client, ctx.window, doc, ctx.video, ctx.req.resolve_deadline);
            if (ctx.verified_chat) |chat_slot| {
                if (chat_slot.get()) |chat_el| {
                    self.sessions.storeChat(ctx.window.hwnd, inserted, ctx.video, chat_el);
                }
            }
            break :blk inserted;
        };
        reply.page = tok;
    }

    fn onPageProofEvicted(ctx: *anyopaque, hwnd: usize, token: [32]u8) void {
        const reg: *reactions.Registry = @ptrCast(@alignCast(ctx));
        reg.evictPage(hwnd, token);
    }

    pub fn execute(self: *Worker, allocator: std.mem.Allocator, req: Request, reply: *Reply) !void {
        self.sessions.evict_hook = .{ .ctx = &self.registry, .onEvict = onPageProofEvicted };
        defer self.sessions.evict_hook = null;
        const mode = req.mode;
        const mode_spec = mode.spec();
        var prepared_input: @TypeOf(self.prepared_input) = null;
        if (!mode_spec.preserves_focus_proof) {
            prepared_input = self.prepared_input;
            self.prepared_input = null;
        }
        defer if (prepared_input) |*prepared| prepared.deinit();
        if (req.resolve_deadline) |deadline| try resolution.check(deadline);
        if (mode == .reaction_configure) {
            try self.registry.configure(req.payload);
            reply.state = .configured;
            return;
        }
        var proof = self.consumeFocusProof(mode, req.hwnd);
        defer if (proof) |*value| value.deinit();

        const auth = self.validateAuthAndProof(
            req,
            mode_spec,
            if (proof) |*p| p else null,
            if (prepared_input) |*p| p else null,
            reply,
        ) orelse return;

        var obs: uia.RequestObservation = .{};
        defer obs.deinit();
        var acquired = (try self.acquireWindowAndPage(req, mode_spec, auth, &obs, reply)) orelse return;
        defer acquired.deinit();

        var verified_chat: win.ComPtr(win.Element) = .{};
        defer verified_chat.deinit();
        const page = if (auth.existing) |saved| saved.element.get() else acquired.new_document.get();
        var ctx: RequestContext = .{
            .mode = mode,
            .req = req,
            .window = acquired.window,
            .video = acquired.video,
            .binding = auth.binding,
            .existing = auth.existing,
            .page = page,
            .page_token = if (auth.existing) |saved| saved.token else null,
            .proof = if (proof) |*p| p else null,
            .prepared_input = if (prepared_input) |*p| p else null,
            .committed_state = mode_spec.input_outcome,
            .permit = if (acquired.permit) |*p| p else null,
            .obs = &obs,
            .verified_chat = &verified_chat,
        };
        if (!try self.validatePageContext(ctx, reply)) return;
        if (auth.requires_focus_proof and !eq(u8, &ctx.proof.?.video, &ctx.video)) {
            reply.state = .wrong_input;
            return;
        }
        // Delay `resolveDocToken` until after `validatePageContext` passes; pre-resolve for all modes that look up `chat_cache`.
        var resolved_doc_token = auth.existing != null;
        if (!resolved_doc_token and (mode == .chat_focus or mode == .chat_focus_and_clear or
            mode == .verify_and_insert or mode == .verify_and_enter or
            mode == .verify_input or mode == .verify_chat))
        {
            if (ctx.page) |doc| {
                ctx.page_token = try self.sessions.resolveDocToken(&self.client, ctx.window.hwnd, doc, ctx.video);
                resolved_doc_token = true;
            }
        }
        if (mode == .resolve) {
            try self.handleResolve(ctx.window, ctx.video, req.resolve_deadline.?, ctx.page, reply);
        } else {
            try self.dispatchMode(allocator, ctx, reply);
        }
        try self.commitPageBinding(ctx, resolved_doc_token, reply);
    }

    pub fn validatePageContext(self: *Worker, ctx: RequestContext, reply: *Reply) !bool {
        if (ctx.req.page.len != 0 and ctx.page == null) {
            reply.state = .changed;
            return false;
        }
        if (ctx.existing) |saved| {
            if (!eq(u8, &saved.video, &ctx.video)) {
                // Do not evict `saved.token` here: switching to another tab in the same browser window
                // changes the address-bar video while `saved.element` remains alive in its own tab.
                // True same-document SPA eviction is performed by `resolveDocToken` once `client.same` is proven.
                reply.state = .changed;
                return false;
            }
        }
        const mode_spec = ctx.mode.spec();
        const require_video = mode_spec.video_policy == .required or
            (mode_spec.video_policy == .optional and ctx.req.video.len != 0);
        if (require_video and !eq(u8, &ctx.video, ctx.req.video)) {
            reply.state = .changed;
            return false;
        }
        if (ctx.page) |doc| {
            if (ctx.binding) |lookup| {
                if (lookup == .foreground and !ctx.window.isForeground()) {
                    reply.state = mode_spec.foregroundLossState() orelse .changed;
                    return false;
                }
                if (!mode_spec.defersReconfirm() and !try session.sameVideo(&self.client, ctx.window, ctx.video)) {
                    reply.state = .changed;
                    return false;
                }
            } else if (!mode_spec.validatesDocInHandler()) {
                switch (try self.client.documentActiveStateObserved(ctx.window, doc, ctx.obs)) {
                    .active => {},
                    .wrong_window => {
                        reply.state = mode_spec.foregroundLossState() orelse .wrong_window;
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

    fn handleResolve(
        self: *Worker,
        window: *uia.Window,
        video: uia.Video,
        deadline: u64,
        page: ?*win.Element,
        reply: *Reply,
    ) !void {
        const value = try self.cache.resolve(video, deadline, ResolveTarget{
            .worker = self,
            .window = window,
            .video = video,
            .page = page,
            .deadline = deadline,
        }) orelse {
            reply.state = .changed;
            return;
        };
        reply.state = .ok;
        reply.author = value.author;
        reply.channel = value.channel;
    }

    fn dispatchMode(self: *Worker, allocator: std.mem.Allocator, ctx: RequestContext, reply: *Reply) !void {
        switch (ctx.mode) {
            .browser_context => reply.state = .ok,
            .verify_input, .verify_chat => {
                // Focus proof (hwnd, token, video) has already been validated in Worker.execute.
                const expected_el = if (ctx.mode == .verify_chat) ctx.proof.?.element.get() else null;
                _ = try input_ops.verify(
                    self.inputRuntime(),
                    ctx.window,
                    ctx.video,
                    expected_el,
                    ctx.mode == .verify_chat,
                    ctx.page,
                    ctx.page_token,
                    ctx.existing != null,
                    ctx.permit,
                    ctx.obs,
                    ctx.verified_chat,
                    reply,
                );
            },
            .chat_enter, .chat_clear, .input_insert => try input_ops.commitInput(self.inputRuntime(), allocator, ctx, reply),
            .verify_and_insert, .verify_and_enter => try input_ops.verifyAndCommit(self.inputRuntime(), allocator, ctx, reply),
            .chat_focus_and_clear => try input_ops.chatFocusAndClear(self.inputRuntime(), allocator, ctx, reply),
            .chat_focus => try input_ops.moveFocus(self.inputRuntime(), allocator, ctx.window, ctx.video, ctx.page, ctx.page_token, ctx.obs, ctx.verified_chat, reply),
            .reactions_show => try self.hover(ctx.window, ctx.video, ctx.page, ctx.obs, reply),
            .reaction_capture => try reaction_ops.captureReaction(self.reactionRuntime(), allocator, ctx.window, ctx.video, ctx.req, ctx.page, ctx.obs, reply),
            .reaction_check, .reaction_send => try self.react(allocator, ctx.window, ctx.video, ctx.req, if (ctx.existing) |saved|
                .{ .document = saved.element.get().?, .token = saved.token }
            else
                null, ctx.obs, reply),
            .resolve, .reaction_configure => unreachable,
        }
    }

    pub fn moveFocus(
        self: *Worker,
        allocator: std.mem.Allocator,
        window: *uia.Window,
        video: uia.Video,
        page: ?*win.Element,
        page_token: ?[32]u8,
        obs: *uia.RequestObservation,
        reply: *Reply,
    ) !void {
        return input_ops.moveFocus(self.inputRuntime(), allocator, window, video, page, page_token, obs, null, reply);
    }

    pub fn hover(self: *Worker, window: *uia.Window, video: uia.Video, page: ?*win.Element, obs: *uia.RequestObservation, reply: *Reply) !void {
        return reaction_ops.hover(self.reactionRuntime(), window, video, page, obs, reply);
    }

    pub fn react(self: *Worker, allocator: std.mem.Allocator, window: *uia.Window, video: uia.Video, req: Request, scope: ?reactions.Scope, obs: *uia.RequestObservation, reply: *Reply) !void {
        return reaction_ops.react(self.reactionRuntime(), allocator, window, video, req, scope, obs, reply);
    }
};

fn readFrame(pipe: Handle, buffer: *framing.Buffer) ![]const u8 {
    // Single-ReadFile lookahead: request-reply protocol never pipelines a second frame, so one ReadFile reads header + body.
    var count: u32 = 0;
    if (win.sdk.ReadFile(pipe, buffer.ptr, @intCast(buffer.len), &count, null) == 0) {
        if (win.sdk.GetLastError() == win.sdk.ERROR_BROKEN_PIPE) return error.EndOfStream;
        return error.ReadFailed;
    }
    if (count == 0) return error.EndOfStream;
    var total: usize = count;
    if (total < framing.header_bytes) {
        try readExactly(pipe, buffer[total..framing.header_bytes]);
        total = framing.header_bytes;
    }
    const size = try frameSize(buffer[0..framing.header_bytes]);
    const frame_total = framing.header_bytes + size;
    if (total > frame_total) return error.InvalidFrame;
    if (total < frame_total) {
        try readExactly(pipe, buffer[total..frame_total]);
    }
    return buffer[framing.header_bytes..frame_total];
}

fn serve(pipe: Handle, ready: Handle) !void {
    const alloc = std.heap.c_allocator;
    var worker = try Worker.init();
    defer worker.deinit();
    worker.input_pipe = pipe;
    // Separate request and reply buffers ensure parsed request slices never alias reply encoding.
    const req_buf = try alloc.create(framing.Buffer);
    defer alloc.destroy(req_buf);
    const reply_buf = try alloc.create(framing.Buffer);
    defer alloc.destroy(reply_buf);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    // Signal readiness only after COM/UIA worker initialization and IPC buffers are ready.
    if (win.sdk.SetEvent(ready) == 0) return error.SignalFailed;
    while (true) {
        defer _ = arena.reset(if (arena.queryCapacity() > 256 * 1024) .free_all else .retain_capacity);
        // The legacy worker exits with code 1 when its owner closes the pipe.
        const body = try readFrame(pipe, req_buf);
        const req = try parseRequest(body);
        const result = executeRequest(&worker, arena.allocator(), req);
        try writeExactly(pipe, try encodeReplyFor(reply_buf, req.seq_num, req.hwnd, result));
    }
}

fn executeRequest(worker: *Worker, allocator: std.mem.Allocator, req: Request) Reply {
    var result: Reply = .{};
    worker.execute(allocator, req, &result) catch |failure| {
        if (!req.mode.spec().retainsOutcome()) result = .{};
        result.detail = @errorName(failure);
    };
    if (req.resolve_deadline) |deadline| {
        resolution.check(deadline) catch return .{ .detail = "ResolveDeadlineExceeded" };
    }
    return result;
}

pub fn serializeReply(buffer: *framing.Buffer, req: Request, result: *const Reply) ![]const u8 {
    return serializeReplyFor(buffer, req.seq_num, req.hwnd, result);
}

fn serializeReplyFor(buffer: *framing.Buffer, seq_num: u64, hwnd: usize, result: *const Reply) ![]const u8 {
    return framing.formatBinaryReply(
        buffer,
        seq_num,
        hwnd,
        result.state,
        if (result.video) |*v| v else "",
        result.author,
        result.channel,
        result.detail,
        if (result.page) |*tok| tok else null,
    );
}

pub fn encodeReply(buffer: *framing.Buffer, req: Request, result: Reply) ![]const u8 {
    return encodeReplyFor(buffer, req.seq_num, req.hwnd, result);
}

fn encodeReplyFor(buffer: *framing.Buffer, seq_num: u64, hwnd: usize, result: Reply) ![]const u8 {
    return serializeReplyFor(buffer, seq_num, hwnd, &result) catch {
        // Preserve the outcome of an issued action when diagnostic data is too large.
        var reduced = result;
        if (result.state == .captured or result.state == .ok) reduced.state = .unavailable;
        reduced.detail = "ReplyTooLarge";
        reduced.author = "";
        reduced.channel = "";
        reduced.page = null;
        return try serializeReplyFor(buffer, seq_num, hwnd, &reduced);
    };
}

pub fn validPipeName(name: []const u8) bool {
    if (name.len == 0 or name.len > 200) return false;
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "-_{}", ch) == null) return false;
    }
    return true;
}

pub fn run(name: []const u8) !void {
    const allocator = std.heap.c_allocator;
    if (!validPipeName(name)) return error.InvalidPipeName;
    var pipe_buf: [256]u8 = undefined;
    const path = try framing.pipePath(&pipe_buf, name);
    const path_w = try std.unicode.utf8ToUtf16LeAllocZ(allocator, path);
    defer allocator.free(path_w);
    const pipe = win.sdk.CreateFileW(path_w, win.sdk.GENERIC_READ | win.sdk.GENERIC_WRITE, 0, null, win.sdk.OPEN_EXISTING, 0, null);
    if (pipe == win.sdk.INVALID_HANDLE_VALUE) return error.OpenPipe;
    defer _ = win.sdk.CloseHandle(pipe);
    const event_name = try framing.readyEventName(&pipe_buf, name);
    const event_w = try std.unicode.utf8ToUtf16LeAllocZ(allocator, event_name);
    defer allocator.free(event_w);
    const ready = win.sdk.OpenEventW(win.sdk.EVENT_MODIFY_STATE, 0, event_w) orelse return error.OpenReadyEvent;
    defer _ = win.sdk.CloseHandle(ready);
    try serve(pipe, ready);
}

test {
    _ = @import("worker_test.zig");
    _ = @import("windows_test.zig");
    _ = @import("fixed_lru.zig");
    _ = win;
    _ = uia;
    _ = pages;
    _ = reactions;
    _ = metadata;
}
