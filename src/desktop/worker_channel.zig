//! Pure-Zig Win32 named-pipe + Overlapped-I/O + child-process channel core (`WorkerChannel`),
//! binary `Reply` value, and worker launch/pipe helpers shared by `AsyncClient` and tests.
const std = @import("std");
const spec_constants = @import("spec_constants");
const resolve_deadline = @import("resolve_deadline");
const frame = @import("worker_frame");
const allocator = std.heap.c_allocator;

/// Shared pure-Zig Win32 declarations (zero `@cImport` / `windows.h` dependency).
pub const win = @import("desktop_win").api;
const invalid_handle = win.INVALID_HANDLE_VALUE;

pub fn waitForProcess(handle: win.HANDLE, milliseconds: u32) win.DWORD {
    return win.WaitForSingleObject(handle, milliseconds);
}

pub const Mode = frame.Mode;
pub const worker_close_wait_ms: u32 = spec_constants.worker_close_wait_ms;
pub const worker_kill_wait_ms: u32 = spec_constants.worker_kill_wait_ms;
pub const Field = frame.Field;

pub const Reply = struct {
    pub const inline_capacity: usize = 512;

    const Range = struct {
        start: u32 = 0,
        len: u32 = 0,

        fn slice(self: Range, base: []const u8) []const u8 {
            return if (self.len == 0) "" else base[self.start .. self.start + self.len];
        }

        fn from(base: []const u8, sub: []const u8) Range {
            if (sub.len == 0) return .{};
            return .{
                .start = @intCast(@intFromPtr(sub.ptr) - @intFromPtr(base.ptr)),
                .len = @intCast(sub.len),
            };
        }
    };

    const Storage = union(enum) {
        inline_bytes: struct {
            buf: [inline_capacity]u8 = undefined,
            len: u16 = 0,
        },
        heap: struct {
            slice: []const u8,
            alloc: std.mem.Allocator,
        },
    };

    storage: Storage,
    seq_num: u64 = 0,
    window_num: usize = 0,
    state_kind: frame.State = .unavailable,
    has_page_token: bool = false,
    video_range: Range = .{},
    author_range: Range = .{},
    channel_range: Range = .{},
    detail_range: Range = .{},
    page_token_range: Range = .{},

    fn populateMeta(self: *Reply, base: []const u8, parsed: frame.ParsedReply) void {
        self.seq_num = parsed.seq_num;
        self.window_num = parsed.window_num;
        self.state_kind = parsed.state_kind;
        self.has_page_token = parsed.has_page_token;
        self.video_range = Range.from(base, parsed.video);
        self.author_range = Range.from(base, parsed.author);
        self.channel_range = Range.from(base, parsed.channel);
        self.detail_range = Range.from(base, parsed.detail);
        self.page_token_range = Range.from(base, parsed.page_token);
    }

    pub fn init(alloc: std.mem.Allocator, payload: []const u8) !Reply {
        const parsed = try frame.ParsedReply.parseStrict(payload);
        var reply: Reply = .{ .storage = .{ .heap = .{ .slice = payload, .alloc = alloc } } };
        reply.populateMeta(payload, parsed);
        return reply;
    }

    fn initFromSlice(alloc: std.mem.Allocator, body: []const u8) !Reply {
        if (body.len <= inline_capacity) {
            var reply: Reply = .{ .storage = .{ .inline_bytes = .{ .len = @intCast(body.len) } } };
            @memcpy(reply.storage.inline_bytes.buf[0..body.len], body);
            const slice = reply.storage.inline_bytes.buf[0..body.len];
            const parsed = try frame.ParsedReply.parseStrict(slice);
            reply.populateMeta(slice, parsed);
            return reply;
        }
        const owned = try alloc.dupe(u8, body);
        errdefer alloc.free(owned);
        const parsed = try frame.ParsedReply.parseStrict(owned);
        var reply: Reply = .{ .storage = .{ .heap = .{ .slice = owned, .alloc = alloc } } };
        reply.populateMeta(owned, parsed);
        return reply;
    }

    pub fn initBinary(
        alloc: std.mem.Allocator,
        seq: u64,
        hwnd: usize,
        state: frame.State,
        video_id: []const u8,
        author_name: []const u8,
        channel_url: []const u8,
        detail_text: []const u8,
        page_token: ?[]const u8,
    ) !Reply {
        const needed = frame.binaryReplyFrameLen(video_id, author_name, channel_url, detail_text, page_token);
        if (needed <= frame.header_bytes + inline_capacity) {
            var small_buf: [frame.header_bytes + inline_capacity]u8 = undefined;
            const framed = try frame.formatBinaryReplySlice(&small_buf, seq, hwnd, state, video_id, author_name, channel_url, detail_text, page_token);
            return initFromSlice(alloc, framed[frame.header_bytes..]);
        }
        const heap_buf = try alloc.create(frame.Buffer);
        defer alloc.destroy(heap_buf);
        const framed = try frame.formatBinaryReply(heap_buf, seq, hwnd, state, video_id, author_name, channel_url, detail_text, page_token);
        return initFromSlice(alloc, framed[frame.header_bytes..]);
    }

    pub fn deinit(self: *const Reply) void {
        switch (self.storage) {
            .inline_bytes => {},
            .heap => |h| h.alloc.free(h.slice),
        }
    }

    pub fn payloadBytes(self: *const Reply) []const u8 {
        return switch (self.storage) {
            .inline_bytes => |*b| b.buf[0..b.len],
            .heap => |h| h.slice,
        };
    }

    pub fn parsedView(self: *const Reply) frame.ParsedReply {
        const base = self.payloadBytes();
        return .{
            .seq_num = self.seq_num,
            .window_num = self.window_num,
            .state_kind = self.state_kind,
            .video = self.video_range.slice(base),
            .author = self.author_range.slice(base),
            .channel = self.channel_range.slice(base),
            .detail = self.detail_range.slice(base),
            .page_token = self.page_token_range.slice(base),
            .has_page_token = self.has_page_token,
        };
    }

    pub fn field(self: *const Reply, name: []const u8) []const u8 {
        return self.parsedView().lookup(name) orelse "";
    }

    pub fn is(self: *const Reply, state: []const u8) bool {
        return std.mem.eql(u8, self.state_kind.name(), state);
    }

    pub fn isState(self: *const Reply, expected: frame.State) bool {
        return self.state_kind == expected;
    }

    pub fn stateKind(self: *const Reply) frame.State {
        return self.state_kind;
    }

    pub fn video(self: *const Reply) []const u8 {
        return self.video_range.slice(self.payloadBytes());
    }

    pub fn author(self: *const Reply) []const u8 {
        return self.author_range.slice(self.payloadBytes());
    }

    pub fn channel(self: *const Reply) []const u8 {
        return self.channel_range.slice(self.payloadBytes());
    }

    pub fn detail(self: *const Reply) []const u8 {
        return self.detail_range.slice(self.payloadBytes());
    }

    pub fn pageToken(self: *const Reply) []const u8 {
        return self.page_token_range.slice(self.payloadBytes());
    }

    pub fn matches(self: *const Reply, seq: u64, hwnd: usize) bool {
        return self.seq_num == seq and self.window_num == hwnd;
    }
};

pub const Launch = struct {
    executable: [:0]const u16,
    arguments_before_pipe: []const u8 = "",
    working_directory: ?[:0]const u16 = null,
};

pub const StartupHandles = struct {
    pipe: win.HANDLE = null,
    signal: win.HANDLE = null,
    before_listen: ?*const fn ([]const u8) anyerror!void = null,
};

/// Shared named-pipe + Overlapped-I/O + child-process channel core used by both
/// `AsyncClient` (production) and test-only `worker_client_test_support.Client`.
pub const WorkerChannel = struct {
    pub const PipeState = enum {
        closed,
        connecting,
        connected_unverified,
        waiting_ready,
        ready,
    };

    pipe: win.HANDLE = null,
    ready_event: win.HANDLE = null,
    io_event: win.HANDLE = null,
    connect_ov: win.OVERLAPPED = std.mem.zeroes(win.OVERLAPPED),
    active_ov: ?*win.OVERLAPPED = null,
    pipe_state: PipeState = .closed,

    pub fn isRunning(process: win.HANDLE) bool {
        return process != null and win.WaitForSingleObject(process, 0) == win.WAIT_TIMEOUT;
    }

    pub fn hasLiveChannel(self: *const WorkerChannel, process: win.HANDLE) bool {
        return isRunning(process) and self.pipe != null;
    }

    pub fn readOverlappedResult(self: *const WorkerChannel, ov: *win.OVERLAPPED) !win.DWORD {
        var transferred: win.DWORD = 0;
        if (win.GetOverlappedResult(self.pipe, ov, &transferred, 0) == 0) {
            return switch (win.GetLastError()) {
                win.ERROR_BROKEN_PIPE => error.WorkerPipeClosed,
                else => error.WorkerIoFailed,
            };
        }
        return transferred;
    }

    pub fn closePipe(self: *WorkerChannel, close_io_event: bool) void {
        if (self.pipe) |pipe| {
            if (self.active_ov) |ov| {
                cancelPendingOverlapped(pipe, ov);
                self.active_ov = null;
            } else if (self.pipe_state == .connecting) {
                cancelPendingOverlapped(pipe, &self.connect_ov);
            }
            _ = win.CloseHandle(pipe);
        }
        self.active_ov = null;
        self.pipe = null;
        self.pipe_state = .closed;
        if (self.ready_event) |ev| _ = win.CloseHandle(ev);
        self.ready_event = null;
        if (close_io_event) {
            if (self.io_event) |ev| _ = win.CloseHandle(ev);
            self.io_event = null;
        }
    }

    pub fn startNamed(self: *WorkerChannel, process: *win.HANDLE, launch: Launch, name: []const u8, acquired: ?*StartupHandles) !void {
        const created_io_event = self.io_event == null;
        if (created_io_event) {
            self.io_event = win.CreateEventW(null, 1, 0, null) orelse return error.CreateWorkerSignal;
        }
        errdefer if (created_io_event and self.pipe == null) {
            if (self.io_event) |ev| _ = win.CloseHandle(ev);
            self.io_event = null;
        };
        const pipe = try createOverlappedPipe(name);
        self.pipe = pipe;
        self.pipe_state = .closed;
        errdefer self.closePipe(false);
        if (acquired) |record| {
            record.pipe = pipe;
            if (record.before_listen) |prepare| try prepare(name);
        }
        self.pipe_state = if (try startConnectOverlapped(pipe, &self.connect_ov, self.io_event))
            .connected_unverified
        else
            .connecting;
        var signal_buf: [256]u16 = undefined;
        const signal_w = try readyNameBuf(&signal_buf, name);
        win.SetLastError(0);
        self.ready_event = win.CreateEventW(null, 1, 0, signal_w);
        const signal_error = win.GetLastError();
        if (acquired) |record| record.signal = self.ready_event;
        if (self.ready_event == null or signal_error == win.ERROR_ALREADY_EXISTS) return error.CreateWorkerSignal;
        process.* = try spawnWorker(launch, name);
    }

    pub const StopExit = struct {
        state: win.DWORD,
        quit_posted: bool = false,
    };

    pub fn stopProcess(
        self: *WorkerChannel,
        process: *win.HANDLE,
        close_io_event: bool,
        max_wait_ms: ?u32,
        waiter: anytype,
    ) !StopExit {
        self.closePipe(close_io_event);
        if (process.* == null) return .{ .state = win.WAIT_OBJECT_0 };
        const close_wait = if (max_wait_ms) |cap| @min(worker_close_wait_ms, cap) else worker_close_wait_ms;
        const close_started = if (max_wait_ms != null) win.GetTickCount64() else 0;
        var exit = try waiter.waitProcess(process.*, close_wait, false);
        if (exit.state == win.WAIT_TIMEOUT) {
            if (process.*) |proc| _ = win.TerminateProcess(proc, 1);
            const kill_wait: u32 = if (max_wait_ms) |cap| blk: {
                const spent = win.GetTickCount64() -| close_started;
                const rem: u32 = @intCast(@min(@as(u64, cap) -| spent, std.math.maxInt(u32)));
                break :blk @min(worker_kill_wait_ms, rem);
            } else worker_kill_wait_ms;
            if (process.*) |proc| {
                const next = try waiter.waitProcess(proc, kill_wait, exit.quit_posted);
                exit.state = next.state;
                exit.quit_posted = exit.quit_posted or next.quit_posted;
            } else {
                exit.state = win.WAIT_OBJECT_0;
            }
        }
        if (exit.state != win.WAIT_OBJECT_0) return error.WorkerDidNotExit;
        if (process.*) |proc| _ = win.CloseHandle(proc);
        process.* = null;
        return exit;
    }

    pub fn recoverFailedRequest(
        self: *WorkerChannel,
        process: *win.HANDLE,
        close_io_event: bool,
        mode: Mode,
        failure: anyerror,
        ensured: bool,
        waiter: anytype,
    ) ?anyerror {
        if (mode == .resolve and failure == error.WorkerTimeout) {
            return self.abortTimedOutResolve(process, close_io_event);
        }
        if (failure == error.SessionEnded) {
            self.forceTerminate(process, close_io_event);
            return null;
        }
        if (ensured) {
            _ = self.stopProcess(process, close_io_event, null, waiter) catch |cleanup| {
                if (cleanup != error.SessionEnded and cleanup != error.QuitPosted) return cleanup;
            };
            return null;
        }
        if (failure == error.WorkerDidNotExit) return failure;
        return null;
    }

    pub fn abortTimedOutResolve(self: *WorkerChannel, process: *win.HANDLE, close_io_event: bool) ?anyerror {
        self.closePipe(close_io_event);
        const proc = process.* orelse return null;
        if (isRunning(proc) and win.TerminateProcess(proc, 1) == 0 and isRunning(proc)) {
            return error.WorkerDidNotExit;
        }
        if (!isRunning(proc)) {
            _ = win.CloseHandle(proc);
            process.* = null;
        }
        return null;
    }

    pub fn forceTerminate(self: *WorkerChannel, process: *win.HANDLE, close_io_event: bool) void {
        self.closePipe(close_io_event);
        if (process.*) |proc| {
            _ = win.TerminateProcess(proc, 1);
            _ = win.WaitForSingleObject(proc, 500);
            _ = win.CloseHandle(proc);
            process.* = null;
        }
    }

    fn connectOverlapped(
        self: *WorkerChannel,
        process: win.HANDLE,
        waiter: anytype,
        timer: *std.time.Timer,
        limit_ns: u64,
        deadline: ?u64,
    ) !void {
        if (self.pipe_state == .ready) return;
        const pipe = self.pipe orelse return error.WorkerExited;
        if (self.pipe_state == .connecting) {
            const rem = remainingMs(timer, limit_ns, deadline);
            if (rem == 0) {
                cancelPendingOverlapped(pipe, &self.connect_ov);
                self.pipe_state = .closed;
                return error.WorkerTimeout;
            }
            self.active_ov = &self.connect_ov;
            defer self.active_ov = null;
            _ = waiter.waitOverlapped(&self.connect_ov, rem) catch |err| {
                self.pipe_state = .closed;
                return switch (err) {
                    error.WorkerPipeClosed, error.WorkerIoFailed => error.ListenWorkerPipe,
                    else => err,
                };
            };
            self.pipe_state = .connected_unverified;
        }
        if (self.pipe_state == .connected_unverified) {
            var pid: win.ULONG = undefined;
            if (win.GetNamedPipeClientProcessId(pipe, &pid) == 0 or pid != win.GetProcessId(process))
                return error.WrongWorkerProcess;
            self.pipe_state = .waiting_ready;
        }
        if (self.pipe_state == .waiting_ready) {
            if (self.ready_event) |ready_ev| {
                const rem = remainingMs(timer, limit_ns, deadline);
                if (rem == 0) return error.WorkerTimeout;
                try waiter.waitReadyEvent(ready_ev, rem);
                _ = win.CloseHandle(ready_ev);
                self.ready_event = null;
            }
            self.pipe_state = .ready;
        }
    }

    fn writeAllOverlapped(
        self: *WorkerChannel,
        data: []const u8,
        waiter: anytype,
        timer: *std.time.Timer,
        limit_ns: u64,
        deadline: ?u64,
        may_have_arrived: *bool,
    ) !void {
        var offset: usize = 0;
        while (offset < data.len) {
            const rem = remainingMs(timer, limit_ns, deadline);
            if (rem == 0) return error.WorkerTimeout;
            _ = win.ResetEvent(self.io_event);
            var ov = std.mem.zeroes(win.OVERLAPPED);
            ov.hEvent = self.io_event;
            const ok = win.WriteFile(self.pipe, data[offset..].ptr, @intCast(data.len - offset), null, &ov);
            const written: win.DWORD = if (ok == 0) blk: {
                if (win.GetLastError() != win.ERROR_IO_PENDING) return error.WriteWorkerRequest;
                // Mark arrival possibility only once WriteFile has actually been accepted by the kernel.
                may_have_arrived.* = true;
                self.active_ov = &ov;
                defer self.active_ov = null;
                break :blk waiter.waitOverlapped(&ov, rem) catch |err| return switch (err) {
                    error.WorkerPipeClosed, error.WorkerIoFailed => error.WriteWorkerRequest,
                    else => err,
                };
            } else blk: {
                may_have_arrived.* = true;
                break :blk self.readOverlappedResult(&ov) catch |err| return switch (err) {
                    error.WorkerPipeClosed, error.WorkerIoFailed => error.WriteWorkerRequest,
                };
            };
            if (written == 0) return error.WriteWorkerRequest;
            offset += written;
        }
    }

    fn readSomeOverlapped(
        self: *WorkerChannel,
        buffer: []u8,
        waiter: anytype,
        timer: *std.time.Timer,
        limit_ns: u64,
        deadline: ?u64,
    ) !usize {
        const rem = remainingMs(timer, limit_ns, deadline);
        if (rem == 0) return error.WorkerTimeout;
        _ = win.ResetEvent(self.io_event);
        var ov = std.mem.zeroes(win.OVERLAPPED);
        ov.hEvent = self.io_event;
        const ok = win.ReadFile(self.pipe, buffer.ptr, @intCast(buffer.len), null, &ov);
        const got: win.DWORD = if (ok == 0) blk: {
            const err_code = win.GetLastError();
            if (err_code != win.ERROR_IO_PENDING) {
                return if (err_code == win.ERROR_BROKEN_PIPE) error.WorkerPipeClosed else error.ReadWorkerReply;
            }
            self.active_ov = &ov;
            defer self.active_ov = null;
            break :blk waiter.waitOverlapped(&ov, rem) catch |err| return switch (err) {
                error.WorkerIoFailed => error.ReadWorkerReply,
                else => err,
            };
        } else self.readOverlappedResult(&ov) catch |err| return switch (err) {
            error.WorkerIoFailed => error.ReadWorkerReply,
            error.WorkerPipeClosed => error.WorkerPipeClosed,
        };
        if (got == 0) return error.WorkerPipeClosed;
        return got;
    }

    fn readExactOverlapped(
        self: *WorkerChannel,
        buffer: []u8,
        waiter: anytype,
        timer: *std.time.Timer,
        limit_ns: u64,
        deadline: ?u64,
    ) !void {
        var offset: usize = 0;
        while (offset < buffer.len) {
            offset += try self.readSomeOverlapped(buffer[offset..], waiter, timer, limit_ns, deadline);
        }
    }

    /// Executes one 1-in-flight RPC exchange using a single-ReadFile lookahead buffer and writes the
    /// decoded `Reply` directly into `out` to avoid redundant 624-byte value copies across frames.
    pub fn exchangeInto(
        self: *WorkerChannel,
        alloc: std.mem.Allocator,
        process: win.HANDLE,
        waiter: anytype,
        sequence: u64,
        hwnd: usize,
        request_bytes: []const u8,
        timer: *std.time.Timer,
        limit_ns: u64,
        deadline: ?u64,
        may_have_arrived: *bool,
        out: *Reply,
    ) !void {
        if (!isRunning(process) or self.pipe == null or self.io_event == null) return error.WorkerExited;
        try self.connectOverlapped(process, waiter, timer, limit_ns, deadline);
        try self.writeAllOverlapped(request_bytes, waiter, timer, limit_ns, deadline, may_have_arrived);

        // Half-duplex 1-in-flight RPC: one ReadFile fetches header + inline body in a single syscall.
        var lookahead: [frame.header_bytes + Reply.inline_capacity]u8 = undefined;
        var got = try self.readSomeOverlapped(&lookahead, waiter, timer, limit_ns, deadline);
        if (got < frame.header_bytes) {
            try self.readExactOverlapped(lookahead[got..frame.header_bytes], waiter, timer, limit_ns, deadline);
            got = frame.header_bytes;
        }
        const size = frame.decodeLength(lookahead[0..frame.header_bytes]) orelse return error.InvalidWorkerFrame;
        const already_body = got - frame.header_bytes;
        if (already_body > size) return error.InvalidWorkerFrame;

        var heap_payload: ?[]u8 = null;
        errdefer if (heap_payload) |buf| alloc.free(buf);
        const payload: []u8 = if (size <= Reply.inline_capacity) blk: {
            out.* = .{ .storage = .{ .inline_bytes = .{ .len = @intCast(size) } } };
            break :blk out.storage.inline_bytes.buf[0..size];
        } else blk: {
            const allocated = try alloc.alloc(u8, size);
            heap_payload = allocated;
            break :blk allocated;
        };
        if (already_body > 0) @memcpy(payload[0..already_body], lookahead[frame.header_bytes..got]);
        if (already_body < size) {
            try self.readExactOverlapped(payload[already_body..size], waiter, timer, limit_ns, deadline);
        }
        if (deadline) |value| {
            if (resolve_deadline.remaining(value, resolve_deadline.now()) == 0) return error.WorkerTimeout;
        }
        const parsed = try frame.ParsedReply.parseStrict(payload);
        if (heap_payload) |buf| {
            out.* = .{ .storage = .{ .heap = .{ .slice = buf, .alloc = alloc } } };
            heap_payload = null;
        }
        out.populateMeta(payload, parsed);
        if (!out.matches(sequence, hwnd)) {
            if (out.storage == .heap) out.deinit();
            return error.MismatchedWorkerReply;
        }
    }

    pub fn exchange(
        self: *WorkerChannel,
        alloc: std.mem.Allocator,
        process: win.HANDLE,
        waiter: anytype,
        sequence: u64,
        hwnd: usize,
        request_bytes: []const u8,
        timer: *std.time.Timer,
        limit_ns: u64,
        deadline: ?u64,
        may_have_arrived: *bool,
    ) !Reply {
        var reply: Reply = undefined;
        try self.exchangeInto(alloc, process, waiter, sequence, hwnd, request_bytes, timer, limit_ns, deadline, may_have_arrived, &reply);
        return reply;
    }
};

pub fn cancelPendingOverlapped(pipe: win.HANDLE, ov: *win.OVERLAPPED) void {
    _ = win.CancelIoEx(pipe, ov);
    var ignored: win.DWORD = 0;
    _ = win.GetOverlappedResult(pipe, ov, &ignored, 1);
}

pub fn startConnectOverlapped(pipe: win.HANDLE, ov: *win.OVERLAPPED, io_event: win.HANDLE) !bool {
    _ = win.ResetEvent(io_event);
    ov.* = std.mem.zeroes(win.OVERLAPPED);
    ov.hEvent = io_event;
    if (win.ConnectNamedPipe(pipe, ov) != 0) return true;
    return switch (win.GetLastError()) {
        win.ERROR_PIPE_CONNECTED => true,
        win.ERROR_IO_PENDING => false,
        else => error.ListenWorkerPipe,
    };
}

pub fn remainingMs(timer: *std.time.Timer, limit_ns: u64, deadline: ?u64) u32 {
    if (deadline) |value| {
        const rem = resolve_deadline.remaining(value, resolve_deadline.now());
        return @intCast(@min(rem, std.math.maxInt(u32)));
    }
    const elapsed = timer.read();
    if (elapsed >= limit_ns) return 0;
    const rem = std.math.divCeil(u64, limit_ns - elapsed, std.time.ns_per_ms) catch 1;
    return @intCast(@min(rem, std.math.maxInt(u32)));
}

pub fn createOverlappedPipe(name: []const u8) !win.HANDLE {
    var path_buf: [256]u16 = undefined;
    const path_w = try pipePathBuf(&path_buf, name);
    const pipe = win.CreateNamedPipeW(
        path_w,
        win.PIPE_ACCESS_DUPLEX | win.FILE_FLAG_FIRST_PIPE_INSTANCE | win.FILE_FLAG_OVERLAPPED,
        win.PIPE_TYPE_BYTE | win.PIPE_READMODE_BYTE | win.PIPE_WAIT | win.PIPE_REJECT_REMOTE_CLIENTS,
        1,
        65536,
        65536,
        0,
        null,
    );
    if (pipe == invalid_handle or pipe == null) return error.CreateWorkerPipe;
    return pipe;
}

pub fn newPipeNameBuf(buf: *[64]u8) []const u8 {
    var bytes: [16]u8 = undefined;
    std.crypto.random.bytes(&bytes);
    // RFC 4122 UUID v4 format matching `{XXXXXXXX-XXXX-4XXX-YXXX-XXXXXXXXXXXX}`.
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = std.fmt.bytesToHex(bytes, .upper);
    return std.fmt.bufPrint(buf, "youtube-helper-{{{s}-{s}-{s}-{s}-{s}}}", .{
        hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32],
    }) catch unreachable;
}

pub fn newPipeName(alloc: std.mem.Allocator) ![]u8 {
    var buf: [64]u8 = undefined;
    return alloc.dupe(u8, newPipeNameBuf(&buf));
}

pub fn pipePathBuf(wide_buf: *[256]u16, name: []const u8) ![:0]u16 {
    var buffer: [256]u8 = undefined;
    const path = try frame.pipePath(&buffer, name);
    const len = try std.unicode.utf8ToUtf16Le(wide_buf[0 .. wide_buf.len - 1], path);
    wide_buf[len] = 0;
    return wide_buf[0..len :0];
}

pub fn pipePath(name: []const u8) ![:0]u16 {
    var wide_buf: [256]u16 = undefined;
    return allocator.dupeZ(u16, try pipePathBuf(&wide_buf, name));
}

pub fn readyNameBuf(wide_buf: *[256]u16, name: []const u8) ![:0]u16 {
    var buffer: [256]u8 = undefined;
    const signal = try frame.readyEventName(&buffer, name);
    const len = try std.unicode.utf8ToUtf16Le(wide_buf[0 .. wide_buf.len - 1], signal);
    wide_buf[len] = 0;
    return wide_buf[0..len :0];
}

pub fn readyName(alloc: std.mem.Allocator, name: []const u8) ![:0]u16 {
    var wide_buf: [256]u16 = undefined;
    return alloc.dupeZ(u16, try readyNameBuf(&wide_buf, name));
}

pub fn spawnWorker(launch: Launch, name: []const u8) !win.HANDLE {
    var stack = std.heap.stackFallback(2048, allocator);
    const scratch = stack.get();
    const tail_utf8 = try std.fmt.allocPrint(scratch, "\" {s} -PipeName {s}", .{ launch.arguments_before_pipe, name });
    defer scratch.free(tail_utf8);
    const tail_wide = try std.unicode.utf8ToUtf16LeAlloc(scratch, tail_utf8);
    defer scratch.free(tail_wide);
    const command = try scratch.allocSentinel(u16, 1 + launch.executable.len + tail_wide.len, 0);
    defer scratch.free(command);
    command[0] = '"';
    @memcpy(command[1 .. 1 + launch.executable.len], launch.executable);
    @memcpy(command[1 + launch.executable.len ..], tail_wide);
    var startup = std.mem.zeroes(win.STARTUPINFOW);
    startup.cb = @sizeOf(win.STARTUPINFOW);
    var child: win.PROCESS_INFORMATION = undefined;
    const directory = if (launch.working_directory) |cwd| cwd.ptr else null;
    if (win.CreateProcessW(launch.executable, command, null, null, 0, win.CREATE_NO_WINDOW, null, directory, &startup, &child) == 0)
        return error.StartWorker;
    _ = win.CloseHandle(child.hThread);
    return child.hProcess;
}

pub fn formatRequest(buffer: []u8, sequence: u64, hwnd: usize, mode: Mode, expected: []const u8, fields: []const Field, work_deadline: ?u64) ![]const u8 {
    return frame.formatBinaryFromFields(buffer, sequence, hwnd, mode, expected, fields, work_deadline);
}

test "host frames use CPB1 binary encoding, byte count and ownership checks" {
    var storage: frame.Buffer = undefined;
    const bytes = try formatRequest(&storage, 12, 84, .verify_chat, "ZigTest0001", &.{.{ .name = "FocusToken", .value = "once" }}, null);
    try std.testing.expectEqual(bytes.len - 4, std.mem.readInt(u32, bytes[0..4], .little));
    const parsed_req = try frame.ParsedRequest.parse(bytes[4..]);
    try std.testing.expectEqual(@as(u64, 12), parsed_req.seq_num);
    try std.testing.expectEqual(@as(usize, 84), parsed_req.hwnd);
    try std.testing.expectEqual(Mode.verify_chat, parsed_req.mode);
    try std.testing.expectEqualStrings("ZigTest0001", parsed_req.video);
    try std.testing.expectEqualStrings("once", parsed_req.token);

    const reply = try Reply.initBinary(std.testing.allocator, 12, 84, .ok, "ZigTest0001", "", "", "chat", null);
    defer reply.deinit();
    try std.testing.expect(reply.matches(12, 84) and reply.isState(.ok) and reply.is("ok"));
    try std.testing.expect(!reply.matches(12, 85));
    try std.testing.expectError(error.InvalidWorkerField, formatRequest(&storage, 12, 84, .reaction_send, "ZigTest0001\nState=ok", &.{}, null));
    const too_large = [_]u8{'x'} ** frame.max_body_bytes;
    try std.testing.expectError(error.InvalidWorkerRequestSize, formatRequest(&storage, 12, 84, .verify_input, "", &.{
        .{ .name = "PageToken", .value = &too_large },
    }, null));
    const resolve = try formatRequest(&storage, 13, 84, .resolve, "", &.{}, 1234);
    const parsed_resolve = try frame.ParsedRequest.parse(resolve[4..]);
    try std.testing.expectEqual(@as(u64, 13), parsed_resolve.seq_num);
    try std.testing.expectEqual(@as(?u64, 1234), parsed_resolve.resolve_deadline);
    try std.testing.expectError(error.InvalidWorkerField, formatRequest(&storage, 13, 84, .resolve, "", &.{.{ .name = "deadline", .value = "9000" }}, 1234));
}

test "V31 15B: writeAllOverlapped synchronous broken-pipe failure keeps may_have_arrived false" {
    var name_buf: [64]u8 = undefined;
    const name = newPipeNameBuf(&name_buf);
    var channel: WorkerChannel = .{};
    defer channel.closePipe(true);
    channel.io_event = win.CreateEventW(null, 1, 0, null) orelse return error.CreateWorkerSignal;
    channel.pipe = try createOverlappedPipe(name);
    channel.pipe_state = .ready;
    // No client connected -> WriteFile fails synchronously with ERROR_PIPE_LISTENING (not ERROR_IO_PENDING).
    var timer = try std.time.Timer.start();
    var may_have_arrived = false;
    const DummyWaiter = struct {
        pub fn waitOverlapped(_: @This(), _: *win.OVERLAPPED, _: u32) anyerror!win.DWORD {
            return error.WorkerIoFailed;
        }
    };
    try std.testing.expectError(
        error.WriteWorkerRequest,
        channel.writeAllOverlapped("abcd", DummyWaiter{}, &timer, 1000 * std.time.ns_per_ms, null, &may_have_arrived),
    );
    try std.testing.expect(!may_have_arrived);
}

test "V32 16B: connectOverlapped tracks active_ov so reentrant closePipe cancels connect_ov cleanly" {
    var name_buf: [64]u8 = undefined;
    const name = newPipeNameBuf(&name_buf);
    var channel: WorkerChannel = .{};
    defer channel.closePipe(true);
    channel.io_event = win.CreateEventW(null, 1, 0, null) orelse return error.CreateWorkerSignal;
    channel.pipe = try createOverlappedPipe(name);
    const connected = try startConnectOverlapped(channel.pipe, &channel.connect_ov, channel.io_event);
    try std.testing.expect(!connected);
    channel.pipe_state = .connecting;

    var timer = try std.time.Timer.start();
    const ReentrantWaiter = struct {
        ch: *WorkerChannel,
        saw_active_ov: bool = false,
        saw_connecting: bool = false,

        pub fn waitOverlapped(self: *@This(), ov: *win.OVERLAPPED, _: u32) anyerror!win.DWORD {
            self.saw_active_ov = self.ch.active_ov == ov;
            self.saw_connecting = self.ch.pipe_state == .connecting;
            // Simulate reentrant closePipe during message pump.
            self.ch.closePipe(false);
            return error.SessionEnded;
        }
        pub fn waitReadyEvent(_: *@This(), _: win.HANDLE, _: u32) anyerror!void {}
    };
    var waiter: ReentrantWaiter = .{ .ch = &channel };
    try std.testing.expectError(
        error.SessionEnded,
        channel.connectOverlapped(null, &waiter, &timer, 1000 * std.time.ns_per_ms, null),
    );
    try std.testing.expect(waiter.saw_active_ov);
    try std.testing.expect(waiter.saw_connecting);
    try std.testing.expectEqual(WorkerChannel.PipeState.closed, channel.pipe_state);
    try std.testing.expect(channel.active_ov == null);
    try std.testing.expect(channel.pipe == null);
}
