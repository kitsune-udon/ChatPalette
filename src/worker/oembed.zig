//! Asynchronous WinHTTP YouTube oEmbed client (`HttpClient`), bounded 32-entry cache (`MetadataCache`),
//! and single-owner request cancellation (`CancelSlot`).
//! Runs on the dedicated COM/MTA worker thread inside `worker_host.zig`.
const std = @import("std");
const spec_constants = @import("spec_constants");
const domain = @import("domain");
const protocol = @import("protocol.zig");
const core = @import("win_abi_core");
const http = core.http;

const Allocator = std.mem.Allocator;
const OrderedMutex = core.sync.OrderedMutex;
pub const HINTERNET = http.HINTERNET;
pub const Video = domain.youtube.VideoId;

const max_response_bytes: usize = 64 * 1024;
const oembed_timeout_ms: u64 = spec_constants.worker_default_deadline_ms;
const cache_capacity: usize = spec_constants.oembed_cache_capacity;
const ok_ttl_ms: i64 = 12 * 60 * 60 * 1000;
const err_ttl_ms: i64 = 5 * 1000;

pub const Metadata = struct {
    author: []u8,
    channel: []u8,

    pub fn clone(self: Metadata, allocator: Allocator) !Metadata {
        const author = try allocator.dupe(u8, self.author);
        errdefer allocator.free(author);
        return .{ .author = author, .channel = try allocator.dupe(u8, self.channel) };
    }

    pub fn deinit(self: Metadata, allocator: Allocator) void {
        allocator.free(self.author);
        allocator.free(self.channel);
    }
};

/// Per-request WinHTTP async completion state, reference-counted between the worker caller and
/// the WinHTTP status callback until `WINHTTP_CALLBACK_STATUS_HANDLE_CLOSING` fires.
/// This allows `waitClosedBounded` to return within the shutdown budget without UAF even if
/// WPAD/DNS stalls `HANDLE_CLOSING`.
pub const AsyncOp = struct {
    allocator: ?Allocator = null,
    refs: protocol.RefCount = protocol.RefCount.init(1),
    mutex: OrderedMutex(4) = .{},
    cond: std.Thread.Condition = .{},
    completed: bool = false,
    status: u32 = 0,
    bytes_read: u32 = 0,
    win_err: u32 = 0,
    closing_done: bool = false,
    cancelled: bool = false,
    chunk: [4096]u8 = undefined,

    fn create(allocator: Allocator) !*AsyncOp {
        const ptr = try allocator.create(AsyncOp);
        ptr.* = .{ .allocator = allocator };
        return ptr;
    }

    fn retain(self: *AsyncOp) void {
        self.refs.retain();
    }

    fn release(self: *AsyncOp) void {
        if (self.refs.release()) {
            if (self.allocator) |alloc| alloc.destroy(self);
        }
    }

    fn resetStep(self: *AsyncOp) void {
        self.mutex.lock();
        self.completed = false;
        self.status = 0;
        self.bytes_read = 0;
        self.win_err = 0;
        self.mutex.unlock();
    }

    pub fn signalCancel(self: *AsyncOp) void {
        self.mutex.lock();
        self.cancelled = true;
        self.cond.broadcast();
        self.mutex.unlock();
    }

    fn waitClosedBounded(self: *AsyncOp, max_wait_ms: u64) bool {
        const deadline = protocol.deadlineAfter(max_wait_ms);
        self.mutex.lock();
        while (!self.closing_done) {
            const rem_ms = protocol.remainingMs(deadline, protocol.nowMs());
            if (rem_ms == 0) break;
            self.mutex.timedWait(&self.cond, rem_ms *| std.time.ns_per_ms) catch {};
        }
        const closed = self.closing_done;
        self.mutex.unlock();
        return closed;
    }

    const StepResult = struct {
        status: u32,
        bytes_read: u32,
        win_err: u32,
    };

    fn waitStep(
        self: *AsyncOp,
        deadline: u64,
        shared: ?*const protocol.SharedState,
        cancel_epoch: ?u32,
    ) error{ WorkerRequestCancelled, ResolveDeadlineExceeded }!StepResult {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (!self.completed) {
            if (self.cancelled or (if (shared) |s| s.isAborted(cancel_epoch) else false)) {
                return error.WorkerRequestCancelled;
            }
            const rem_ms = protocol.remainingMs(deadline, protocol.nowMs());
            if (rem_ms == 0) return error.ResolveDeadlineExceeded;
            // `CancelSlot.abort()` wakes `self.cond` immediately; use a short fallback poll only
            // for lock-free external `SharedState.cancel_epoch` bumps (e.g. `WH_KEYBOARD_LL` Esc).
            const wait_ms: u64 = if (shared != null) @min(rem_ms, 50) else rem_ms;
            self.mutex.timedWait(&self.cond, wait_ms *| std.time.ns_per_ms) catch {};
        }
        return .{ .status = self.status, .bytes_read = self.bytes_read, .win_err = self.win_err };
    }

    fn callback(
        _: HINTERNET,
        context: usize,
        status: u32,
        info: core.LPVOID,
        info_len: u32,
    ) callconv(.winapi) void {
        if (context == 0) return;
        const self: *AsyncOp = @ptrFromInt(context);
        self.mutex.lock();
        if (status == http.WINHTTP_CALLBACK_STATUS_HANDLE_CLOSING) {
            self.closing_done = true;
            self.cond.broadcast();
            self.mutex.unlock();
            self.release();
            return;
        }
        defer self.mutex.unlock();
        self.status = status;
        if (status == http.WINHTTP_CALLBACK_STATUS_READ_COMPLETE) {
            self.bytes_read = info_len;
        } else if (status == http.WINHTTP_CALLBACK_STATUS_REQUEST_ERROR and
            info != null and info_len >= @sizeOf(http.WINHTTP_ASYNC_RESULT))
        {
            const res: *const http.WINHTTP_ASYNC_RESULT = @ptrCast(@alignCast(info.?));
            self.win_err = res.dwError;
        }
        self.completed = true;
        self.cond.broadcast();
    }
};

/// Thread-safe cooperative cancellation signal for an active async WinHTTP request.
/// External threads only signal `abort()` — they never invoke `WinHttpCloseHandle` on
/// handles owned by the worker thread, eliminating cross-thread use-after-close / handle reuse.
pub const CancelSlot = struct {
    mutex: OrderedMutex(3) = .{},
    active: ?*AsyncOp = null,
    aborted: bool = false,

    pub fn reset(self: *CancelSlot) void {
        self.mutex.lock();
        self.aborted = false;
        self.active = null;
        self.mutex.unlock();
    }

    pub fn attach(self: *CancelSlot, op: *AsyncOp) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.aborted) return false;
        self.active = op;
        return true;
    }

    pub fn detach(self: *CancelSlot, op: *AsyncOp) void {
        self.mutex.lock();
        if (self.active == op) self.active = null;
        self.mutex.unlock();
    }

    pub fn abort(self: *CancelSlot) void {
        self.mutex.lock();
        self.aborted = true;
        if (self.active) |op| op.signalCancel();
        self.mutex.unlock();
    }

    pub fn isAborted(self: *CancelSlot) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.aborted;
    }
};

pub const PhaseTimeouts = struct {
    resolve: i32,
    connect: i32,
    send: i32,
    receive: i32,
};

/// Splits total remaining budget across the 4 WinHTTP phases (20% resolve / 30% connect / 15% send / 35% receive)
/// so resolve+connect+send+receive <= min(rem_ms, oembed_timeout_ms) with generous connect/TLS and receive headroom.
pub fn splitPhaseTimeouts(rem_ms: u64) PhaseTimeouts {
    const total: u64 = @max(@as(u64, 4), @min(rem_ms, oembed_timeout_ms));
    const resolve: u64 = @max(@as(u64, 1), total / 5);
    const connect: u64 = @max(@as(u64, 1), (total * 3) / 10);
    const send: u64 = @max(@as(u64, 1), (total * 3) / 20);
    const used = resolve + connect + send;
    const receive: u64 = if (total > used) total - used else 1;
    return .{
        .resolve = @intCast(resolve),
        .connect = @intCast(connect),
        .send = @intCast(send),
        .receive = @intCast(receive),
    };
}

const Entry = struct {
    used: bool = false,
    video: Video = @splat(0),
    fetched_at: i64 = 0,
    last_used: i64 = 0,
    result: anyerror!Metadata = error.MetadataUnavailable,
};

/// Pure in-memory 32-entry LRU cache (zero WinHTTP handle state).
pub const MetadataCache = struct {
    allocator: Allocator,
    entries: [cache_capacity]Entry = @splat(.{}),

    pub fn deinit(self: *MetadataCache) void {
        for (&self.entries) |*e| {
            if (e.used) {
                if (e.result) |m| m.deinit(self.allocator) else |_| {}
                e.* = .{};
            }
        }
    }

    pub fn lookup(self: *MetadataCache, video: Video) ?(anyerror!Metadata) {
        const now: i64 = @intCast(protocol.nowMs());
        for (&self.entries) |*e| {
            if (e.used and std.mem.eql(u8, &e.video, &video)) {
                if (!isExpired(e.*, now)) {
                    e.last_used = now;
                    return e.result;
                }
                if (e.result) |m| m.deinit(self.allocator) else |_| {}
                e.* = .{};
                break;
            }
        }
        return null;
    }

    pub fn isCacheableOutcome(value: anyerror!Metadata) bool {
        if (value) |_| return true else |err| {
            if (protocol.isTransportError(err)) return false;
            return switch (err) {
                error.OutOfMemory,
                error.WorkerRequestCancelled,
                error.ResolveDeadlineExceeded,
                => false,
                else => true,
            };
        }
    }

    /// Stores a completed fetch outcome unless transient (OOM/cancel/deadline/transport error).
    pub fn store(self: *MetadataCache, video: Video, value: anyerror!Metadata) void {
        if (!isCacheableOutcome(value)) return;
        const stored_at: i64 = @intCast(protocol.nowMs());
        const slot = self.selectSlot(video, stored_at);
        if (slot.used) {
            if (slot.result) |m| m.deinit(self.allocator) else |_| {}
        }
        slot.* = .{ .used = true, .video = video, .fetched_at = stored_at, .last_used = stored_at, .result = value };
    }

    fn isExpired(e: Entry, now: i64) bool {
        const ttl = if (e.result) |_| ok_ttl_ms else |_| err_ttl_ms;
        return now < e.fetched_at or now - e.fetched_at >= ttl;
    }

    fn selectSlot(self: *MetadataCache, video: Video, now: i64) *Entry {
        for (&self.entries) |*e| {
            if (e.used and std.mem.eql(u8, &e.video, &video)) return e;
        }
        var victim: *Entry = &self.entries[0];
        for (&self.entries) |*e| {
            if (!e.used or isExpired(e.*, now)) return e;
            if (e.last_used < victim.last_used) victim = e;
        }
        return victim;
    }
};

/// Thread-safe, ownership-safe wrapper around `MetadataCache`.
/// Always returns caller-owned clones under lock so concurrent cache eviction can never UAF borrowed slices.
pub const SharedMetadataCache = struct {
    mutex: OrderedMutex(0) = .{},
    cache: MetadataCache,

    pub fn init(allocator: Allocator) SharedMetadataCache {
        return .{ .cache = .{ .allocator = allocator } };
    }

    pub fn deinit(self: *SharedMetadataCache) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.cache.deinit();
    }

    pub const CachedChannelMatch = union(enum) {
        miss,
        matched,
        mismatch: Metadata,
        err: anyerror,
    };

    /// Zero-allocation fast path for auto-mode channel verification: compares `expected_channel`
    /// under lock and allocates a cloned `Metadata` only on mismatch.
    pub fn matchChannelCached(self: *SharedMetadataCache, out_alloc: Allocator, video: Video, expected_channel: []const u8) CachedChannelMatch {
        self.mutex.lock();
        defer self.mutex.unlock();
        const found = self.cache.lookup(video) orelse return .miss;
        if (found) |meta| {
            if (std.mem.eql(u8, meta.channel, expected_channel)) return .matched;
            return .{ .mismatch = meta.clone(out_alloc) catch |err| return .{ .err = err } };
        } else |err| {
            return .{ .err = err };
        }
    }

    pub fn lookupClone(self: *SharedMetadataCache, out_alloc: Allocator, video: Video) ?(anyerror!Metadata) {
        self.mutex.lock();
        defer self.mutex.unlock();
        const found = self.cache.lookup(video) orelse return null;
        if (found) |meta| {
            return meta.clone(out_alloc);
        } else |err| {
            return err;
        }
    }

    pub fn storeClone(self: *SharedMetadataCache, video: Video, value: anyerror!Metadata) void {
        if (!MetadataCache.isCacheableOutcome(value)) return;
        const to_store: anyerror!Metadata = if (value) |meta|
            meta.clone(self.cache.allocator) catch return
        else |err|
            err;
        self.mutex.lock();
        defer self.mutex.unlock();
        self.cache.store(video, to_store);
    }

    pub fn fetchAndStore(
        self: ?*SharedMetadataCache,
        http_client: *HttpClient,
        out_alloc: Allocator,
        video: Video,
        deadline: u64,
        shared: ?*const protocol.SharedState,
        cancel_epoch: ?u32,
        cancel_slot: ?*CancelSlot,
    ) anyerror!Metadata {
        const fetched = http_client.fetchInto(out_alloc, video, deadline, shared, cancel_epoch, cancel_slot);
        if (fetched) |meta| {
            if (self) |shared_cache| shared_cache.storeClone(video, meta);
            return meta;
        } else |err| {
            if (self) |shared_cache| shared_cache.storeClone(video, err);
            return err;
        }
    }

    pub fn resolveVideo(
        self: ?*SharedMetadataCache,
        http_client: *HttpClient,
        out_alloc: Allocator,
        video: Video,
        deadline: u64,
        shared: ?*const protocol.SharedState,
        cancel_epoch: ?u32,
        cancel_slot: ?*CancelSlot,
    ) anyerror!Metadata {
        if (self) |shared_cache| {
            if (shared_cache.lookupClone(out_alloc, video)) |cached| return cached;
        }
        return fetchAndStore(self, http_client, out_alloc, video, deadline, shared, cancel_epoch, cancel_slot);
    }
};

/// Asynchronous WinHTTP client reusing both session and `www.youtube.com` connection handles.
pub const HttpClient = struct {
    allocator: Allocator,
    session: HINTERNET = null,
    conn: HINTERNET = null,

    pub fn deinit(self: *HttpClient) void {
        if (self.conn) |c| {
            _ = http.WinHttpCloseHandle(c);
            self.conn = null;
        }
        if (self.session) |s| {
            _ = http.WinHttpCloseHandle(s);
            self.session = null;
        }
    }

    pub fn fetchInto(
        self: *HttpClient,
        out_alloc: Allocator,
        video: Video,
        deadline: u64,
        shared: ?*const protocol.SharedState,
        cancel_epoch: ?u32,
        cancel_slot: ?*CancelSlot,
    ) anyerror!Metadata {
        if (isCancelled(shared, cancel_epoch, cancel_slot)) return error.WorkerRequestCancelled;
        try protocol.checkDeadline(deadline);
        var close_incomplete = false;
        const value = self.fetchLive(out_alloc, video, deadline, shared, cancel_epoch, cancel_slot, &close_incomplete);
        if (value) |ok| {
            if (close_incomplete) self.deinit();
            return ok;
        } else |err| {
            // Tear down reused WinHTTP session/connection on transport failure, timeout, or
            // incomplete request-handle close so the next call reconnects cleanly.
            if (close_incomplete or protocol.isTransportError(err) or err == error.ResolveDeadlineExceeded) {
                self.deinit();
            }
            if (err != error.OutOfMemory and err != error.ResolveDeadlineExceeded and isCancelled(shared, cancel_epoch, cancel_slot)) {
                return error.WorkerRequestCancelled;
            }
            return err;
        }
    }

    fn isCancelled(shared: ?*const protocol.SharedState, cancel_epoch: ?u32, cancel_slot: ?*CancelSlot) bool {
        if (shared) |s| if (s.isAborted(cancel_epoch)) return true;
        if (cancel_slot) |slot| if (slot.isAborted()) return true;
        return false;
    }

    fn fetchLive(
        self: *HttpClient,
        out_alloc: Allocator,
        video: Video,
        deadline: u64,
        shared: ?*const protocol.SharedState,
        cancel_epoch: ?u32,
        cancel_slot: ?*CancelSlot,
        close_incomplete: *bool,
    ) !Metadata {
        const wide = std.unicode.utf8ToUtf16LeStringLiteral;
        if (self.session == null) {
            self.session = http.WinHttpOpen(wide("ChatPalette"), http.WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY, null, null, http.WINHTTP_FLAG_ASYNC);
            if (self.session == null) return error.HttpOpenFailed;
        }
        const rem_ms = protocol.remainingMs(deadline, protocol.nowMs());
        if (rem_ms == 0) return error.ResolveDeadlineExceeded;
        const timeouts = splitPhaseTimeouts(rem_ms);

        if (self.conn == null) {
            self.conn = http.WinHttpConnect(self.session, wide("www.youtube.com"), http.INTERNET_DEFAULT_HTTPS_PORT, 0);
            if (self.conn == null) return error.HttpConnectionFailed;
        }

        var path_buf: [112]u8 = undefined;
        const uri = try std.fmt.bufPrint(&path_buf, "/oembed?format=json&url=https%3A%2F%2Fwww.youtube.com%2Fwatch%3Fv%3D{s}", .{&video});
        var uri_wide: [113]u16 = undefined;
        for (uri, 0..) |ch, i| uri_wide[i] = ch;
        uri_wide[uri.len] = 0;

        const op = try AsyncOp.create(self.allocator);
        defer op.release();

        const req = http.WinHttpOpenRequest(self.conn, wide("GET"), uri_wide[0..uri.len :0], null, null, null, http.WINHTTP_FLAG_SECURE) orelse return error.HttpRequestFailed;
        var redirect: u32 = http.WINHTTP_OPTION_REDIRECT_POLICY_NEVER;
        var ctx_val: usize = @intFromPtr(op);
        if (http.WinHttpSetTimeouts(req, timeouts.resolve, timeouts.connect, timeouts.send, timeouts.receive) == 0 or
            http.WinHttpSetOption(req, http.WINHTTP_OPTION_REDIRECT_POLICY, &redirect, @sizeOf(u32)) == 0 or
            http.WinHttpSetOption(req, http.WINHTTP_OPTION_CONTEXT_VALUE, &ctx_val, @sizeOf(usize)) == 0)
        {
            _ = http.WinHttpCloseHandle(req);
            return error.HttpSetupFailed;
        }
        const cb_flags: u32 = http.WINHTTP_CALLBACK_STATUS_SENDREQUEST_COMPLETE |
            http.WINHTTP_CALLBACK_STATUS_HEADERS_AVAILABLE |
            http.WINHTTP_CALLBACK_STATUS_READ_COMPLETE |
            http.WINHTTP_CALLBACK_STATUS_REQUEST_ERROR |
            http.WINHTTP_CALLBACK_STATUS_HANDLE_CLOSING;
        // Retain a second reference owned by the WinHTTP callback until `HANDLE_CLOSING`.
        op.retain();
        if (http.WinHttpSetStatusCallback(req, AsyncOp.callback, cb_flags, 0) == http.WINHTTP_INVALID_STATUS_CALLBACK) {
            op.release();
            _ = http.WinHttpCloseHandle(req);
            return error.HttpSetupFailed;
        }
        defer {
            if (http.WinHttpCloseHandle(req) != 0) {
                const cancel_close_cap_ms: u64 = @max(@as(u64, 50), spec_constants.worker_quit_cancel_ms / 2);
                const close_wait_ms: u64 = if (isCancelled(shared, cancel_epoch, cancel_slot))
                    @min(cancel_close_cap_ms, spec_constants.worker_shutdown_wait_ms)
                else
                    @min(@max(cancel_close_cap_ms, protocol.remainingMs(deadline, protocol.nowMs())), spec_constants.worker_shutdown_wait_ms);
                if (!op.waitClosedBounded(close_wait_ms)) close_incomplete.* = true;
            } else {
                op.release();
            }
        }
        if (cancel_slot) |slot| {
            if (!slot.attach(op)) return error.WorkerRequestCancelled;
        }
        defer if (cancel_slot) |slot| slot.detach(op);

        if (isCancelled(shared, cancel_epoch, cancel_slot)) return error.WorkerRequestCancelled;
        op.resetStep();
        if (http.WinHttpSendRequest(req, null, 0, null, 0, 0, ctx_val) == 0) {
            return if (core.GetLastError() == http.ERROR_WINHTTP_TIMEOUT) error.ResolveDeadlineExceeded else error.HttpRequestFailed;
        }
        const send_res = try op.waitStep(deadline, shared, cancel_epoch);
        if (send_res.status != http.WINHTTP_CALLBACK_STATUS_SENDREQUEST_COMPLETE) {
            return if (send_res.win_err == http.ERROR_WINHTTP_TIMEOUT) error.ResolveDeadlineExceeded else error.HttpRequestFailed;
        }

        if (isCancelled(shared, cancel_epoch, cancel_slot)) return error.WorkerRequestCancelled;
        op.resetStep();
        if (http.WinHttpReceiveResponse(req, null) == 0) {
            return if (core.GetLastError() == http.ERROR_WINHTTP_TIMEOUT) error.ResolveDeadlineExceeded else error.HttpRequestFailed;
        }
        const hdr_res = try op.waitStep(deadline, shared, cancel_epoch);
        if (hdr_res.status != http.WINHTTP_CALLBACK_STATUS_HEADERS_AVAILABLE) {
            return if (hdr_res.win_err == http.ERROR_WINHTTP_TIMEOUT) error.ResolveDeadlineExceeded else error.HttpRequestFailed;
        }

        var status: u32 = 0;
        var status_size: u32 = @sizeOf(u32);
        if (http.WinHttpQueryHeaders(req, http.WINHTTP_QUERY_STATUS_CODE | http.WINHTTP_QUERY_FLAG_NUMBER, null, &status, &status_size, null) == 0) {
            return error.HttpResponseFailed;
        }
        if (status != 200) return error.MetadataUnavailable;

        var body_stack = std.heap.stackFallback(8 * 1024, self.allocator);
        const body_alloc = body_stack.get();
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(body_alloc);
        while (true) {
            if (isCancelled(shared, cancel_epoch, cancel_slot)) return error.WorkerRequestCancelled;
            const read_rem = protocol.remainingMs(deadline, protocol.nowMs());
            if (read_rem == 0) return error.ResolveDeadlineExceeded;
            const recv_ms: i32 = @intCast(@min(read_rem, oembed_timeout_ms));
            _ = http.WinHttpSetTimeouts(req, timeouts.resolve, timeouts.connect, timeouts.send, recv_ms);
            op.resetStep();
            if (http.WinHttpReadData(req, &op.chunk, op.chunk.len, null) == 0) {
                return if (core.GetLastError() == http.ERROR_WINHTTP_TIMEOUT) error.ResolveDeadlineExceeded else error.HttpReadFailed;
            }
            const read_res = try op.waitStep(deadline, shared, cancel_epoch);
            if (read_res.status != http.WINHTTP_CALLBACK_STATUS_READ_COMPLETE) {
                return if (read_res.win_err == http.ERROR_WINHTTP_TIMEOUT) error.ResolveDeadlineExceeded else error.HttpReadFailed;
            }
            const got = read_res.bytes_read;
            if (got == 0) break;
            if (got > op.chunk.len) return error.HttpReadFailed;
            if (body.items.len + got > max_response_bytes) return error.MetadataTooLarge;
            try body.appendSlice(body_alloc, op.chunk[0..got]);
        }
        return parseMetadata(out_alloc, body.items);
    }
};

pub fn parseMetadata(allocator: Allocator, json: []const u8) !Metadata {
    var stack = std.heap.stackFallback(4096, allocator);
    var arena = std.heap.ArenaAllocator.init(stack.get());
    defer arena.deinit();
    const scratch = arena.allocator();
    const payload = std.json.parseFromSliceLeaky(struct {
        author_name: []const u8,
        author_url: []const u8,
    }, scratch, json, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidMetadata,
    };
    if (payload.author_name.len == 0) return error.MissingAuthor;
    if (!std.unicode.utf8ValidateSlice(payload.author_name) or std.mem.indexOfScalar(u8, payload.author_name, 0) != null)
        return error.InvalidMetadata;
    const key = try domain.youtube.channelKey(scratch, payload.author_url);
    const author = try allocator.dupe(u8, payload.author_name);
    errdefer allocator.free(author);
    return .{ .author = author, .channel = try allocator.dupe(u8, key) };
}

test "async WinHTTP handle close delivers HANDLE_CLOSING callback without network" {
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    const session = http.WinHttpOpen(wide("ChatPaletteTest"), http.WINHTTP_ACCESS_TYPE_NO_PROXY, null, null, http.WINHTTP_FLAG_ASYNC) orelse return error.HttpOpenFailed;
    defer _ = http.WinHttpCloseHandle(session);
    const conn = http.WinHttpConnect(session, wide("127.0.0.1"), http.INTERNET_DEFAULT_HTTPS_PORT, 0) orelse return error.HttpConnectionFailed;
    defer _ = http.WinHttpCloseHandle(conn);
    const op = try AsyncOp.create(std.testing.allocator);
    defer op.release();
    const req = http.WinHttpOpenRequest(conn, wide("GET"), wide("/"), null, null, null, http.WINHTTP_FLAG_SECURE) orelse return error.HttpRequestFailed;
    var ctx_val: usize = @intFromPtr(op);
    try std.testing.expect(http.WinHttpSetOption(req, http.WINHTTP_OPTION_CONTEXT_VALUE, &ctx_val, @sizeOf(usize)) != 0);
    const cb_flags: u32 = http.WINHTTP_CALLBACK_STATUS_SENDREQUEST_COMPLETE |
        http.WINHTTP_CALLBACK_STATUS_HEADERS_AVAILABLE |
        http.WINHTTP_CALLBACK_STATUS_READ_COMPLETE |
        http.WINHTTP_CALLBACK_STATUS_REQUEST_ERROR |
        http.WINHTTP_CALLBACK_STATUS_HANDLE_CLOSING;
    op.retain();
    try std.testing.expect(http.WinHttpSetStatusCallback(req, AsyncOp.callback, cb_flags, 0) != http.WINHTTP_INVALID_STATUS_CALLBACK);
    try std.testing.expect(http.WinHttpCloseHandle(req) != 0);
    try std.testing.expect(op.waitClosedBounded(spec_constants.worker_shutdown_wait_ms));
    try std.testing.expect(op.closing_done);
}
