const std = @import("std");
const builtin = @import("builtin");
const domain = @import("domain");
const win = @import("windows.zig");
const sdk = win.sdk;
const Video = @import("uia.zig").Video;
const resolution = @import("resolve_deadline");
const channelKey = domain.youtube.channelKey;

pub const Metadata = struct {
    author: []const u8,
    channel: []const u8,

    fn deinit(self: Metadata, allocator: std.mem.Allocator) void {
        allocator.free(self.author);
        allocator.free(self.channel);
    }
};

const Entry = struct {
    fetched_at: i64,
    last_used: i64,
    result: anyerror!Metadata,
};
const Fetch = *const fn (std.mem.Allocator, Video, u64) anyerror!Metadata;
const Clock = *const fn () i64;

fn monotonicMillis() i64 {
    return @intCast(resolution.now());
}

pub const Cache = struct {
    allocator: std.mem.Allocator,
    entries: std.AutoHashMapUnmanaged(Video, Entry) = .empty,
    sessions: HttpSessions = .{},
    fetch: ?Fetch = null,
    clock: Clock = monotonicMillis,

    pub fn deinit(self: *Cache) void {
        var it = self.entries.valueIterator();
        while (it.next()) |entry| {
            if (entry.result) |value| value.deinit(self.allocator) else |_| {}
        }
        self.entries.deinit(self.allocator);
        self.sessions.deinit();
    }

    fn isExpired(entry: Entry, now_ms: i64) bool {
        const available = if (entry.result) |_| true else |_| false;
        const lifetime: i64 = if (available) 12 * 60 * 60 * 1000 else 5 * 1000;
        return now_ms < entry.fetched_at or now_ms - entry.fetched_at >= lifetime;
    }

    pub fn resolve(self: *Cache, video: Video, deadline: u64, target: anytype) !?Metadata {
        try resolution.check(deadline);
        const now_ms = self.clock();
        if (self.entries.getPtr(video)) |entry| {
            if (!isExpired(entry.*, now_ms)) {
                entry.last_used = now_ms;
                const current = try target.confirm(true);
                try resolution.check(deadline);
                if (!current) return null;
                return try entry.result;
            }
            self.remove(video);
        }

        const value = if (self.fetch) |custom_fetch|
            custom_fetch(self.allocator, video, deadline)
        else
            fetchMetadata(self.allocator, &self.sessions, video, deadline);
        if (value) |_| {} else |failure| switch (failure) {
            error.ResolveDeadlineExceeded,
            error.OutOfMemory,
            error.HttpOpenFailed,
            error.HttpSetupFailed,
            error.HttpConnectionFailed,
            error.HttpRequestFailed,
            error.HttpReadFailed,
            => return failure,
            else => {},
        }
        errdefer if (value) |meta| meta.deinit(self.allocator) else |_| {};
        try resolution.check(deadline);
        const current = try target.confirm(false);
        try resolution.check(deadline);
        if (!current) {
            if (value) |meta| meta.deinit(self.allocator) else |_| {}
            return null;
        }
        if (self.entries.count() >= 128) {
            self.pruneBeforeInsert(self.clock());
        }
        try resolution.check(deadline);
        const stored_at = self.clock();
        try self.entries.put(self.allocator, video, .{ .fetched_at = stored_at, .last_used = stored_at, .result = value });
        // From this point the cache owns the successful fetch.
        return if (value) |meta| meta else |failure| failure;
    }

    fn pruneBeforeInsert(self: *Cache, now_ms: i64) void {
        var expired: [128]Video = undefined;
        var expired_len: usize = 0;
        var lru_victim: ?Video = null;
        var lru_time: i64 = std.math.maxInt(i64);
        var it = self.entries.iterator();
        while (it.next()) |item| {
            const entry = item.value_ptr.*;
            if (isExpired(entry, now_ms)) {
                if (expired_len < expired.len) {
                    expired[expired_len] = item.key_ptr.*;
                    expired_len += 1;
                }
                continue;
            }
            if (lru_victim == null or entry.last_used < lru_time) {
                lru_victim = item.key_ptr.*;
                lru_time = entry.last_used;
            }
        }
        for (expired[0..expired_len]) |id| self.remove(id);
        if (self.entries.count() >= 128) {
            if (lru_victim) |victim| self.remove(victim);
        }
    }

    fn remove(self: *Cache, video: Video) void {
        if (self.entries.fetchRemove(video)) |removed| {
            if (removed.value.result) |meta| meta.deinit(self.allocator) else |_| {}
        }
    }
};

fn copyMetadata(allocator: std.mem.Allocator, json: []const u8) !Metadata {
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
    const key = try channelKey(scratch, payload.author_url);
    const author = try allocator.dupe(u8, payload.author_name);
    errdefer allocator.free(author);
    return .{ .author = author, .channel = try allocator.dupe(u8, key) };
}

var test_live_request_states: if (builtin.is_test) std.atomic.Value(usize) else void = if (builtin.is_test) .init(0) else {};

const RequestState = struct {
    allocator: std.mem.Allocator,
    event: sdk.HANDLE,
    refs: std.atomic.Value(u32) = .init(1),
    completion: std.atomic.Value(u32) = .init(0),
    read_count: std.atomic.Value(u32) = .init(0),
    chunk: [4096]u8 = undefined,

    fn create(allocator: std.mem.Allocator) !*RequestState {
        const state = try allocator.create(RequestState);
        errdefer allocator.destroy(state);
        state.* = .{
            .allocator = allocator,
            .event = sdk.CreateEventW(null, 0, 0, null) orelse return error.HttpSetupFailed,
        };
        if (builtin.is_test) _ = test_live_request_states.fetchAdd(1, .monotonic);
        return state;
    }

    fn release(self: *RequestState) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        _ = sdk.CloseHandle(self.event);
        const allocator = self.allocator;
        allocator.destroy(self);
        if (builtin.is_test) _ = test_live_request_states.fetchSub(1, .release);
    }

    fn register(self: *RequestState, request: sdk.HINTERNET) !void {
        var context = @intFromPtr(self);
        if (sdk.WinHttpSetOption(request, sdk.WINHTTP_OPTION_CONTEXT_VALUE, &context, @sizeOf(usize)) == sdk.FALSE)
            return error.HttpSetupFailed;
        _ = self.refs.fetchAdd(1, .monotonic);
        errdefer self.release();
        const flags = sdk.WINHTTP_CALLBACK_FLAG_SENDREQUEST_COMPLETE | sdk.WINHTTP_CALLBACK_FLAG_HEADERS_AVAILABLE |
            sdk.WINHTTP_CALLBACK_FLAG_READ_COMPLETE | sdk.WINHTTP_CALLBACK_FLAG_REQUEST_ERROR | sdk.WINHTTP_CALLBACK_FLAG_HANDLES;
        const previous = sdk.WinHttpSetStatusCallback(request, callback, flags, 0);
        if (@intFromPtr(previous) == std.math.maxInt(usize)) return error.HttpSetupFailed;
    }

    fn callback(_: sdk.HINTERNET, context: sdk.DWORD_PTR, status: sdk.DWORD, _: sdk.LPVOID, size: sdk.DWORD) callconv(.winapi) void {
        if (context == 0) return;
        const self: *RequestState = @ptrFromInt(context);
        _ = self.refs.fetchAdd(1, .monotonic);
        defer self.release();
        switch (status) {
            // WinHTTP may call back after WinHttpCloseHandle returns.
            sdk.WINHTTP_CALLBACK_STATUS_HANDLE_CLOSING => self.release(),
            sdk.WINHTTP_CALLBACK_STATUS_SENDREQUEST_COMPLETE,
            sdk.WINHTTP_CALLBACK_STATUS_HEADERS_AVAILABLE,
            sdk.WINHTTP_CALLBACK_STATUS_READ_COMPLETE,
            sdk.WINHTTP_CALLBACK_STATUS_REQUEST_ERROR,
            => {
                self.read_count.store(size, .monotonic);
                self.completion.store(status, .release);
                _ = sdk.SetEvent(self.event);
            },
            else => {},
        }
    }

    fn awaitCompletion(self: *RequestState, expected: u32, deadline: u64, failure: anyerror) !void {
        while (true) {
            const remaining = resolution.remaining(deadline, resolution.now());
            if (remaining == 0) return error.ResolveDeadlineExceeded;
            const state = sdk.WaitForSingleObject(self.event, @intCast(@min(remaining, resolution.total_ms)));
            if (state == sdk.WAIT_TIMEOUT) continue;
            try resolution.check(deadline);
            if (state != sdk.WAIT_OBJECT_0 or self.completion.load(.acquire) != expected) return failure;
            return;
        }
    }
};

fn fetchMetadata(allocator: std.mem.Allocator, sessions: *HttpSessions, video: Video, deadline: u64) !Metadata {
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    var path: [112]u8 = undefined;
    const uri = try std.fmt.bufPrint(&path, "/oembed?format=json&url=https%3A%2F%2Fwww.youtube.com%2Fwatch%3Fv%3D{s}", .{&video});
    var uri_wide: [113]u16 = undefined;
    for (uri, 0..) |ch, i| uri_wide[i] = ch;
    uri_wide[uri.len] = 0;
    return fetchHttp(allocator, sessions, wide("www.youtube.com"), sdk.INTERNET_DEFAULT_HTTPS_PORT, uri_wide[0..uri.len :0], sdk.WINHTTP_FLAG_SECURE, sdk.WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY, deadline);
}

const youtube_host = std.unicode.utf8ToUtf16LeStringLiteral("www.youtube.com");

const HttpSessions = struct {
    auto_proxy: win.WinHttpHandle = .{},
    no_proxy: win.WinHttpHandle = .{},
    youtube_conn: win.WinHttpHandle = .{},

    const Acquired = struct {
        session: sdk.HINTERNET,
        conn: sdk.HINTERNET,
        owned_session: win.WinHttpHandle = .{},
        owned_conn: win.WinHttpHandle = .{},

        fn deinit(self: *Acquired) void {
            self.owned_conn.deinit();
            self.owned_session.deinit();
        }
    };

    fn acquireSession(self: *HttpSessions, proxy: u32) !struct { handle: sdk.HINTERNET, owned: win.WinHttpHandle = .{} } {
        const slot: ?*win.WinHttpHandle = switch (proxy) {
            sdk.WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY => &self.auto_proxy,
            sdk.WINHTTP_ACCESS_TYPE_NO_PROXY => &self.no_proxy,
            else => null,
        };
        if (slot) |cached| {
            if (cached.get()) |session| return .{ .handle = session };
        }
        var session = win.WinHttpHandle.fromOwned(sdk.WinHttpOpen(std.unicode.utf8ToUtf16LeStringLiteral("ChatPalette"), proxy, null, null, sdk.WINHTTP_FLAG_ASYNC));
        if (session.get() == null) return error.HttpOpenFailed;
        errdefer session.deinit();
        const http_timeout_ms: i32 = @intCast(resolution.total_ms / 2);
        if (sdk.WinHttpSetTimeouts(session.get().?, http_timeout_ms, http_timeout_ms, http_timeout_ms, http_timeout_ms) == sdk.FALSE) return error.HttpSetupFailed;
        if (slot) |cached| {
            cached.* = session;
            return .{ .handle = cached.get().? };
        }
        return .{ .handle = session.get().?, .owned = session };
    }

    fn acquireConnection(self: *HttpSessions, proxy: u32, host: [:0]const u16, port: u16) !Acquired {
        var session = try self.acquireSession(proxy);
        errdefer session.owned.deinit();
        const cache_youtube = proxy == sdk.WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY and
            port == sdk.INTERNET_DEFAULT_HTTPS_PORT and
            std.mem.eql(u16, host, youtube_host);
        if (cache_youtube) {
            if (self.youtube_conn.get()) |conn| {
                return .{ .session = session.handle, .conn = conn };
            }
        }
        var conn = win.WinHttpHandle.fromOwned(sdk.WinHttpConnect(session.handle, host, port, 0));
        if (conn.get() == null) return error.HttpConnectionFailed;
        if (cache_youtube) {
            self.youtube_conn = conn;
            return .{ .session = session.handle, .conn = self.youtube_conn.get().? };
        }
        return .{ .session = session.handle, .conn = conn.get().?, .owned_session = session.owned, .owned_conn = conn };
    }

    fn resetOnError(self: *HttpSessions, proxy: u32, host: [:0]const u16, port: u16) void {
        const is_youtube = proxy == sdk.WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY and
            port == sdk.INTERNET_DEFAULT_HTTPS_PORT and
            std.mem.eql(u16, host, youtube_host);
        // Transient network errors only drop the cached connection handle, preserving the WinHTTP session & proxy cache.
        if (is_youtube) {
            self.youtube_conn.deinit();
        }
    }

    fn deinit(self: *HttpSessions) void {
        self.youtube_conn.deinit();
        self.auto_proxy.deinit();
        self.no_proxy.deinit();
    }
};

fn fetchHttp(allocator: std.mem.Allocator, sessions: *HttpSessions, host: [:0]const u16, port: u16, path: [*:0]const u16, flags: u32, proxy: u32, deadline: u64) !Metadata {
    try resolution.check(deadline);
    var acquired = try sessions.acquireConnection(proxy, host, port);
    var connection_broken = false;
    defer {
        acquired.deinit();
        if (connection_broken) sessions.resetOnError(proxy, host, port);
    }
    const state = try RequestState.create(allocator);
    defer state.release();
    var request = win.WinHttpHandle.fromOwned(sdk.WinHttpOpenRequest(acquired.conn, std.unicode.utf8ToUtf16LeStringLiteral("GET"), path, null, null, null, flags));
    if (request.get() == null) {
        connection_broken = true;
        return error.HttpRequestFailed;
    }
    defer request.deinit();
    const req_handle = request.get().?;
    // Keep the request on the known HTTPS origin, which is also the only
    // oEmbed destination exposed by the UI.
    var redirect: u32 = sdk.WINHTTP_OPTION_REDIRECT_POLICY_NEVER;
    if (sdk.WinHttpSetOption(req_handle, sdk.WINHTTP_OPTION_REDIRECT_POLICY, &redirect, @sizeOf(u32)) == sdk.FALSE)
        return error.HttpSetupFailed;
    try state.register(req_handle);
    try resolution.check(deadline);
    if (sdk.WinHttpSendRequest(req_handle, null, 0, null, 0, 0, @intFromPtr(state)) == sdk.FALSE) {
        connection_broken = true;
        return error.HttpRequestFailed;
    }
    state.awaitCompletion(sdk.WINHTTP_CALLBACK_STATUS_SENDREQUEST_COMPLETE, deadline, error.HttpRequestFailed) catch |err| {
        if (err == error.HttpRequestFailed or err == error.ResolveDeadlineExceeded) connection_broken = true;
        return err;
    };
    if (sdk.WinHttpReceiveResponse(req_handle, null) == sdk.FALSE) {
        connection_broken = true;
        return error.HttpRequestFailed;
    }
    state.awaitCompletion(sdk.WINHTTP_CALLBACK_STATUS_HEADERS_AVAILABLE, deadline, error.HttpRequestFailed) catch |err| {
        if (err == error.HttpRequestFailed or err == error.ResolveDeadlineExceeded) connection_broken = true;
        return err;
    };
    var status: u32 = 0;
    var status_size: u32 = @sizeOf(u32);
    if (sdk.WinHttpQueryHeaders(req_handle, sdk.WINHTTP_QUERY_STATUS_CODE | sdk.WINHTTP_QUERY_FLAG_NUMBER, null, &status, &status_size, null) == sdk.FALSE or
        status != 200) return error.HttpResponseFailed;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);
    try body.ensureTotalCapacity(allocator, 2048);
    while (true) {
        try resolution.check(deadline);
        if (sdk.WinHttpReadData(req_handle, &state.chunk, state.chunk.len, null) == sdk.FALSE) {
            connection_broken = true;
            return error.HttpReadFailed;
        }
        state.awaitCompletion(sdk.WINHTTP_CALLBACK_STATUS_READ_COMPLETE, deadline, error.HttpReadFailed) catch |err| {
            if (err == error.HttpReadFailed or err == error.ResolveDeadlineExceeded) connection_broken = true;
            return err;
        };
        const count = state.read_count.load(.monotonic);
        if (count == 0) break;
        if (body.items.len + count > 256 * 1024) return error.MetadataTooLarge;
        try body.appendSlice(allocator, state.chunk[0..count]);
    }
    try resolution.check(deadline);
    return copyMetadata(allocator, body.items);
}

test "channel links are bound to HTTPS YouTube and the known path types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const temp = arena.allocator();
    try std.testing.expectEqualStrings("/@日本語", try channelKey(temp, "https://www.youtube.com/@%E6%97%A5%E6%9C%AC%E8%AA%9E/"));
    try std.testing.expectError(error.InvalidChannel, channelKey(temp, "https://www.youtube.com.example.com/@name"));
    try std.testing.expectError(error.InvalidChannel, channelKey(temp, "https://youtube.com/channel/foo%2fbar"));
    try std.testing.expectError(error.InvalidChannel, channelKey(temp, "https://youtube.com/@%ff"));
    try std.testing.expectError(error.InvalidChannel, channelKey(temp, "http://youtube.com/@name"));
    try std.testing.expectError(error.InvalidMetadata, copyMetadata(temp, "{\"author_name\":\"a\\u0000b\",\"author_url\":\"https://youtube.com/@name\"}"));
}

const Counter = struct {
    var requests: usize = 0;
    var now: i64 = 0;
    var timed_out: bool = false;

    fn clock() i64 {
        return now;
    }

    fn fetch(allocator: std.mem.Allocator, video: Video, _: u64) !Metadata {
        requests += 1;
        if (timed_out) return error.ResolveDeadlineExceeded;
        if (video[0] == 'F') return error.HttpResponseFailed;
        return copyMetadata(allocator, "{\"author_name\":\"作者\",\"author_url\":\"https://youtube.com/@name\"}");
    }
};

const TestTarget = struct {
    valid: bool = true,

    pub fn confirm(self: TestTarget, _: bool) !bool {
        return self.valid;
    }
};

test "successful and failed oEmbed requests have independent TTLs" {
    var cache: Cache = .{ .allocator = std.testing.allocator, .fetch = Counter.fetch, .clock = Counter.clock };
    defer cache.deinit();
    Counter.requests = 0;
    Counter.now = 0;
    const good = "Successful1".*;
    const bad = "FailedVideo".*;
    const deadline = resolution.now() + resolution.total_ms;
    _ = try cache.resolve(good, deadline, TestTarget{});
    try std.testing.expectError(error.HttpResponseFailed, cache.resolve(bad, deadline, TestTarget{}));
    Counter.now = 4999;
    _ = try cache.resolve(good, deadline, TestTarget{});
    try std.testing.expectError(error.HttpResponseFailed, cache.resolve(bad, deadline, TestTarget{}));
    try std.testing.expectEqual(@as(usize, 2), Counter.requests);
    Counter.now = 5000;
    try std.testing.expectError(error.HttpResponseFailed, cache.resolve(bad, deadline, TestTarget{}));
    Counter.now = 12 * 60 * 60 * 1000;
    _ = try cache.resolve(good, deadline, TestTarget{});
    try std.testing.expectEqual(@as(usize, 4), Counter.requests);
}

test "deadline expiration and obsolete targets do not publish cached metadata" {
    var cache: Cache = .{ .allocator = std.testing.allocator, .fetch = Counter.fetch, .clock = Counter.clock };
    defer cache.deinit();
    Counter.requests = 0;
    Counter.timed_out = true;
    defer Counter.timed_out = false;
    const video = "Successful1".*;
    const deadline = resolution.now() + resolution.total_ms;
    try std.testing.expectError(error.ResolveDeadlineExceeded, cache.resolve(video, 0, TestTarget{}));
    try std.testing.expectEqual(@as(usize, 0), Counter.requests);
    try std.testing.expectError(error.ResolveDeadlineExceeded, cache.resolve(video, deadline, TestTarget{}));
    Counter.timed_out = false;
    try std.testing.expectEqual(@as(?Metadata, null), try cache.resolve(video, deadline, TestTarget{ .valid = false }));
    try std.testing.expectEqual(@as(usize, 0), cache.entries.count());
    try std.testing.expect((try cache.resolve(video, deadline, TestTarget{})) != null);
    try std.testing.expectEqual(@as(usize, 3), Counter.requests);
}

test "WinHTTP cancels a slow streaming response and can fetch again" {
    const Fixture = struct {
        const sockets = std.os.windows.ws2_32;
        const body = "{\"author_name\":\"Test\",\"author_url\":\"https://youtube.com/@name\"}";
        const header = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{body.len});

        fn waitReadable(stream: std.net.Stream) !void {
            var fds = [_]std.posix.pollfd{.{ .fd = stream.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&fds, 5000) == 0) return error.FixtureTimeout;
        }

        fn send(stream: std.net.Stream, bytes: []const u8) !void {
            var remaining = bytes;
            while (remaining.len != 0) {
                const sent = sockets.send(stream.handle, remaining.ptr, @intCast(remaining.len), 0);
                if (sent <= 0) return error.FixtureSendFailed;
                remaining = remaining[@intCast(sent)..];
            }
        }

        fn handle(server: *std.net.Server, slow: bool) !void {
            try waitReadable(server.stream);
            const stream = (try server.accept()).stream;
            defer stream.close();
            try waitReadable(stream);
            var request: [2048]u8 = undefined;
            if (sockets.recv(stream.handle, &request, request.len, 0) <= 0) return error.FixtureRequestMissing;
            if (slow) std.Thread.sleep(250 * std.time.ns_per_ms);
            try send(stream, header);
            if (!slow) return send(stream, body);
            for (body[0..12], 0..) |_, i| {
                send(stream, body[i..][0..1]) catch break;
                std.Thread.sleep(100 * std.time.ns_per_ms);
            }
        }

        fn run(server: *std.net.Server, failure: *?anyerror) void {
            handle(server, true) catch |err| {
                failure.* = err;
                return;
            };
            handle(server, false) catch |err| {
                failure.* = err;
            };
        }
    };
    var server = try (try std.net.Address.parseIp4("127.0.0.1", 0)).listen(.{});
    defer server.deinit();
    const port = server.listen_address.getPort();
    var failure: ?anyerror = null;
    const host = std.unicode.utf8ToUtf16LeStringLiteral("127.0.0.1");
    const path = std.unicode.utf8ToUtf16LeStringLiteral("/oembed");
    const alloc = std.testing.allocator;
    var sessions: HttpSessions = .{};
    defer sessions.deinit();
    const thread = try std.Thread.spawn(.{}, Fixture.run, .{ &server, &failure });
    {
        defer thread.join();
        const start = resolution.now();
        try std.testing.expectError(error.ResolveDeadlineExceeded, fetchHttp(alloc, &sessions, host, port, path, 0, sdk.WINHTTP_ACCESS_TYPE_NO_PROXY, start + 750));
        try std.testing.expect(resolution.now() - start < 1750);
        const meta = try fetchHttp(alloc, &sessions, host, port, path, 0, sdk.WINHTTP_ACCESS_TYPE_NO_PROXY, resolution.now() + 5000);
        defer meta.deinit(alloc);
        try std.testing.expectEqualStrings("Test", meta.author);
        try std.testing.expectEqualStrings("/@name", meta.channel);
    }
    sessions.deinit();
    const wait_deadline = resolution.now() + 2000;
    while (test_live_request_states.load(.acquire) != 0 and resolution.now() < wait_deadline) {
        std.Thread.sleep(1 * std.time.ns_per_ms);
    }
    try std.testing.expectEqual(@as(usize, 0), test_live_request_states.load(.acquire));
    if (failure) |err| return err;
}

test "copyMetadata normalizes malformed JSON errors to error.InvalidMetadata" {
    try std.testing.expectError(error.InvalidMetadata, copyMetadata(std.testing.allocator, "{not-json"));
    try std.testing.expectError(error.InvalidMetadata, copyMetadata(std.testing.allocator, "{\"author_name\":\"OnlyName\"}"));
}
