const std = @import("std");
const domain = @import("domain");
const channel = @import("input_channel");
const win = @import("win_abi_core");

const input_marker = channel.input_marker;
pub const Cancellation = channel.Cancellation;
pub const Authorization = channel.Authorization;
pub const Payload = channel.Payload;
pub const PayloadView = channel.PayloadView;

const modifiers = [_]u16{ win.VK_LSHIFT, win.VK_RSHIFT, win.VK_LMENU, win.VK_RMENU, win.VK_LCONTROL, win.VK_RCONTROL };

fn down(vk: u16) bool {
    return win.GetAsyncKeyState(vk) < 0;
}

fn key(vk: u16, scan: u16, flags: win.DWORD) win.INPUT {
    var result = std.mem.zeroes(win.INPUT);
    result.type = win.INPUT_KEYBOARD;
    result.u.ki = .{ .wVk = vk, .wScan = scan, .dwFlags = flags, .time = 0, .dwExtraInfo = input_marker };
    return result;
}

fn virtualKey(vk: u16, released: bool) win.INPUT {
    const extended: win.DWORD = switch (vk) {
        win.VK_RMENU, win.VK_RCONTROL => win.KEYEVENTF_EXTENDEDKEY,
        else => 0,
    };
    return key(vk, 0, extended | if (released) @as(win.DWORD, win.KEYEVENTF_KEYUP) else 0);
}

pub const Effect = union(enum) { enter, clear, insert: []const u8 };

fn pendingKeyRelease(events: []const win.INPUT, sent: usize) ?win.INPUT {
    if (sent == 0 or sent >= events.len) return null;
    // Effects emit adjacent down/up pairs. Modifier restoration is handled separately.
    const pressed = events[sent - 1].u.ki;
    const remaining = events[sent].u.ki;
    if (std.mem.indexOfScalar(u16, &modifiers, pressed.wVk) != null) return null;
    if (pressed.dwFlags & win.KEYEVENTF_KEYUP != 0 or
        remaining.dwFlags != (pressed.dwFlags | win.KEYEVENTF_KEYUP) or
        pressed.wVk != remaining.wVk or pressed.wScan != remaining.wScan) return null;
    return events[sent];
}

pub const Batch = struct {
    effect: Effect,
    event_count: usize,

    const max_send_chunk = 4096;

    pub fn prepare(effect: Effect) !Batch {
        const event_count: usize = switch (effect) {
            .enter => 2,
            .clear => 6,
            .insert => |text| blk: {
                const exact_units = try domain.text.validateInputTextUnits(text);
                break :blk 2 + exact_units * 2;
            },
        };
        return .{ .effect = effect, .event_count = event_count };
    }

    const ChunkStream = struct {
        effect: Effect,
        physical: [modifiers.len]bool,
        phase: enum { prefix, body, suffix, done } = .prefix,
        text_pos: usize = 0,
        ime_emitted: bool = false,

        fn nextChunk(self: *ChunkStream, buf: []win.INPUT) []win.INPUT {
            std.debug.assert(buf.len >= modifiers.len + 6);
            var n: usize = 0;

            if (self.phase == .prefix) {
                for (modifiers, self.physical) |vk, held| {
                    if (!held) continue;
                    buf[n] = virtualKey(vk, true);
                    n += 1;
                }
                self.phase = .body;
            }

            if (self.phase == .body) {
                switch (self.effect) {
                    .enter => {
                        if (n + 2 <= buf.len) {
                            buf[n] = virtualKey(win.VK_RETURN, false);
                            buf[n + 1] = virtualKey(win.VK_RETURN, true);
                            n += 2;
                            self.phase = .suffix;
                        }
                    },
                    .clear => {
                        if (n + 6 <= buf.len) {
                            buf[n + 0] = virtualKey(win.VK_LCONTROL, false);
                            buf[n + 1] = virtualKey('A', false);
                            buf[n + 2] = virtualKey('A', true);
                            buf[n + 3] = virtualKey(win.VK_LCONTROL, true);
                            buf[n + 4] = virtualKey(win.VK_BACK, false);
                            buf[n + 5] = virtualKey(win.VK_BACK, true);
                            n += 6;
                            self.phase = .suffix;
                        }
                    },
                    .insert => |text| {
                        if (!self.ime_emitted) {
                            if (n + 2 > buf.len) return buf[0..n];
                            buf[n] = virtualKey(win.VK_IME_OFF, false);
                            buf[n + 1] = virtualKey(win.VK_IME_OFF, true);
                            n += 2;
                            self.ime_emitted = true;
                        }
                        while (self.text_pos < text.len) {
                            const b = text[self.text_pos];
                            if (b < 0x80) {
                                if (n + 2 > buf.len) return buf[0..n];
                                const unit: u16 = b;
                                buf[n] = key(0, unit, win.KEYEVENTF_UNICODE);
                                buf[n + 1] = key(0, unit, win.KEYEVENTF_UNICODE | win.KEYEVENTF_KEYUP);
                                n += 2;
                                self.text_pos += 1;
                                continue;
                            }
                            const seq_len = std.unicode.utf8ByteSequenceLength(b) catch unreachable;
                            const cp = std.unicode.utf8Decode(text[self.text_pos .. self.text_pos + seq_len]) catch unreachable;
                            const needed: usize = if (cp <= 0xffff) 2 else 4;
                            // Keep down/up pairs and UTF-16 high/low surrogate pairs intact in a single chunk.
                            if (n + needed > buf.len) return buf[0..n];
                            if (cp <= 0xffff) {
                                const unit: u16 = @intCast(cp);
                                buf[n] = key(0, unit, win.KEYEVENTF_UNICODE);
                                buf[n + 1] = key(0, unit, win.KEYEVENTF_UNICODE | win.KEYEVENTF_KEYUP);
                                n += 2;
                            } else {
                                const adjusted = cp - 0x10000;
                                const high: u16 = @intCast(0xd800 + (adjusted >> 10));
                                const low: u16 = @intCast(0xdc00 + (adjusted & 0x3ff));
                                buf[n + 0] = key(0, high, win.KEYEVENTF_UNICODE);
                                buf[n + 1] = key(0, high, win.KEYEVENTF_UNICODE | win.KEYEVENTF_KEYUP);
                                buf[n + 2] = key(0, low, win.KEYEVENTF_UNICODE);
                                buf[n + 3] = key(0, low, win.KEYEVENTF_UNICODE | win.KEYEVENTF_KEYUP);
                                n += 4;
                            }
                            self.text_pos += seq_len;
                        }
                        self.phase = .suffix;
                    },
                }
            }

            if (self.phase == .suffix) {
                var suffix_len: usize = 0;
                for (self.physical) |held| suffix_len += @intFromBool(held);
                if (n + suffix_len <= buf.len) {
                    var i = modifiers.len;
                    while (i > 0) {
                        i -= 1;
                        if (self.physical[i]) {
                            buf[n] = virtualKey(modifiers[i], false);
                            n += 1;
                        }
                    }
                    self.phase = .done;
                }
            }

            return buf[0..n];
        }
    };

    fn streamWithModifiers(self: Batch, physical: [modifiers.len]bool) ChunkStream {
        return .{ .effect = self.effect, .physical = physical };
    }

    fn restoreModifiers(physical: [modifiers.len]bool, pending_release: ?win.INPUT) void {
        var recovery: [modifiers.len + 1]win.INPUT = undefined;
        var n: usize = 0;
        if (pending_release) |release_event| {
            recovery[n] = release_event;
            n += 1;
        }
        for (modifiers, physical) |vk, was_down| {
            if (was_down == down(vk)) continue;
            recovery[n] = virtualKey(vk, !was_down);
            n += 1;
        }
        if (n != 0) _ = win.SendInput(@intCast(n), &recovery, @sizeOf(win.INPUT));
    }

    fn sendSlice(events: []win.INPUT, physical: [modifiers.len]bool) !void {
        const sent = win.SendInput(@intCast(events.len), events.ptr, @sizeOf(win.INPUT));
        if (sent == events.len) return;
        // Release a key already pressed by the partial batch and restore the modifiers without replaying an effect.
        restoreModifiers(physical, pendingKeyRelease(events, sent));
        return error.InputOutcomeUnknown;
    }

    pub fn send(self: Batch, allocator: std.mem.Allocator, target: win.HWND, authorization: ?Authorization) !void {
        const Noop = struct {
            fn call(_: void) void {}
        };
        return self.sendNotifying(allocator, target, authorization, {}, Noop.call);
    }

    /// Two-phase keyboard delivery: allocates buffers and verifies foreground/cancellation BEFORE
    /// calling `beforeFirstSend(ctx)` (which transitions the caller to `.unknown`), so OOM or
    /// pre-send cancellation never misreports an uncertain outcome.
    pub fn sendNotifying(
        self: Batch,
        allocator: std.mem.Allocator,
        target: win.HWND,
        authorization: ?Authorization,
        ctx: anytype,
        comptime beforeFirstSend: fn (@TypeOf(ctx)) void,
    ) !void {
        if (target == null or win.GetForegroundWindow() != target) return error.ForegroundChanged;
        if (authorization) |permit| if (!permit.live()) return error.InputCancelled;
        var physical: [modifiers.len]bool = undefined;
        var prefix_len: usize = 0;
        for (modifiers, &physical) |vk, *was_down| {
            was_down.* = down(vk);
            prefix_len += @intFromBool(was_down.*);
        }

        const total_events = self.event_count + prefix_len * 2;
        const buf_len = @max(modifiers.len + 6, @min(max_send_chunk, total_events));
        var small_buf: [512]win.INPUT = undefined;
        var heap_buf: ?[]win.INPUT = null;
        defer if (heap_buf) |buf| allocator.free(buf);
        const chunk_buf: []win.INPUT = if (buf_len <= small_buf.len)
            small_buf[0..buf_len]
        else blk: {
            const allocated = try allocator.alloc(win.INPUT, buf_len);
            heap_buf = allocated;
            break :blk allocated;
        };

        var stream = self.streamWithModifiers(physical);
        var first_chunk = true;
        while (stream.phase != .done) {
            const events = stream.nextChunk(chunk_buf);
            if (events.len == 0) break;
            if (first_chunk) {
                if (win.GetForegroundWindow() != target) return error.ForegroundChanged;
                if (authorization) |permit| if (!permit.live()) return error.InputCancelled;
                beforeFirstSend(ctx);
                first_chunk = false;
            } else {
                if (win.GetForegroundWindow() != target) {
                    restoreModifiers(physical, null);
                    return error.InputOutcomeUnknown;
                }
                if (authorization) |permit| if (!permit.live()) {
                    restoreModifiers(physical, null);
                    return error.InputOutcomeUnknown;
                };
            }
            try sendSlice(events, physical);
        }
    }
};

pub fn insert(allocator: std.mem.Allocator, target: win.HWND, value: []const u8) !void {
    const batch = try Batch.prepare(.{ .insert = value });
    try batch.send(allocator, target, null);
}

fn enter(allocator: std.mem.Allocator, target: win.HWND, authorization: Authorization) !void {
    const batch = try Batch.prepare(.enter);
    try batch.send(allocator, target, authorization);
}

fn clear(allocator: std.mem.Allocator, target: win.HWND) !void {
    const batch = try Batch.prepare(.clear);
    try batch.send(allocator, target, null);
}

test "literal input queues IME off, UTF-16 units, and restoration of held modifiers" {
    const batch = try Batch.prepare(.{ .insert = "あ👏" });
    var stream = batch.streamWithModifiers(.{ false, false, false, true, true, false });
    var buf: [32]win.INPUT = undefined;
    const events = stream.nextChunk(&buf);
    try std.testing.expectEqual(.done, stream.phase);

    const k = win.KEYEVENTF_KEYUP;
    const u = win.KEYEVENTF_UNICODE;
    const e = win.KEYEVENTF_EXTENDEDKEY;
    const expected = [_]struct { vk: u16, scan: u16, flags: win.DWORD }{
        .{ .vk = win.VK_RMENU, .scan = 0, .flags = e | k },
        .{ .vk = win.VK_LCONTROL, .scan = 0, .flags = k },
        .{ .vk = win.VK_IME_OFF, .scan = 0, .flags = 0 },
        .{ .vk = win.VK_IME_OFF, .scan = 0, .flags = k },
        .{ .vk = 0, .scan = 0x3042, .flags = u },
        .{ .vk = 0, .scan = 0x3042, .flags = u | k },
        .{ .vk = 0, .scan = 0xd83d, .flags = u },
        .{ .vk = 0, .scan = 0xd83d, .flags = u | k },
        .{ .vk = 0, .scan = 0xdc4f, .flags = u },
        .{ .vk = 0, .scan = 0xdc4f, .flags = u | k },
        .{ .vk = win.VK_LCONTROL, .scan = 0, .flags = 0 },
        .{ .vk = win.VK_RMENU, .scan = 0, .flags = e },
    };
    try std.testing.expectEqual(expected.len, events.len);
    for (expected, events) |want, actual| {
        try std.testing.expectEqual(@as(win.DWORD, win.INPUT_KEYBOARD), actual.type);
        const key_event = actual.u.ki;
        try std.testing.expectEqual(want.vk, key_event.wVk);
        try std.testing.expectEqual(want.scan, key_event.wScan);
        try std.testing.expectEqual(want.flags, key_event.dwFlags);
        try std.testing.expectEqual(input_marker, key_event.dwExtraInfo);
    }
}

test "input rejects editing characters and targets without foreground ownership before sending" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "a\x00b", "a\x08b", "a\tb", "a\nb", "a\rb", "a\x1Bb", "a\x7Fb", "a\u{0085}b", "a\u{009F}b" }) |value|
        try std.testing.expectError(error.TextContainsEditingKey, insert(allocator, null, value));
    try std.testing.expectError(error.ForegroundChanged, insert(allocator, null, "text"));
    try std.testing.expectError(error.ForegroundChanged, enter(allocator, null, .{ .cancellation = null, .pipe = null }));
    try std.testing.expectError(error.ForegroundChanged, clear(allocator, null));
}

test "input channel tests are referenced" {
    std.testing.refAllDecls(channel);
}

test "partial keyboard batches release an unmatched effect key without replaying it" {
    var buf: [32]win.INPUT = undefined;

    const enter_batch = try Batch.prepare(.enter);
    var enter_stream = enter_batch.streamWithModifiers(@splat(false));
    const enter_events = enter_stream.nextChunk(&buf);
    try std.testing.expect(pendingKeyRelease(enter_events, 0) == null);
    try std.testing.expect(pendingKeyRelease(enter_events, enter_events.len) == null);
    try std.testing.expectEqual(@as(u16, win.VK_RETURN), pendingKeyRelease(enter_events, 1).?.u.ki.wVk);
    try std.testing.expectEqual(@as(win.DWORD, win.KEYEVENTF_KEYUP), pendingKeyRelease(enter_events, 1).?.u.ki.dwFlags);

    const clear_batch = try Batch.prepare(.clear);
    var clear_stream = clear_batch.streamWithModifiers(@splat(false));
    const clear_events = clear_stream.nextChunk(&buf);
    try std.testing.expect(pendingKeyRelease(clear_events, 1) == null);
    try std.testing.expectEqual(@as(u16, 'A'), pendingKeyRelease(clear_events, 2).?.u.ki.wVk);
    try std.testing.expect(pendingKeyRelease(clear_events, 3) == null);
    try std.testing.expectEqual(@as(u16, win.VK_BACK), pendingKeyRelease(clear_events, 5).?.u.ki.wVk);
}

test "streaming chunks keep down/up pairs and UTF-16 surrogate pairs intact with odd held modifiers" {
    const allocator = std.testing.allocator;
    // 1 held modifier + 2 IME_OFF + 2045*2 BMP = 4093 events, then "👏" needs 4 events (4093 + 4 > 4096).
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    try text.appendNTimes(allocator, 'a', 2045);
    try text.appendSlice(allocator, "👏");
    try text.appendNTimes(allocator, 'b', 10);

    const batch = try Batch.prepare(.{ .insert = text.items });
    const physical = [modifiers.len]bool{ true, false, false, false, false, false };
    var stream = batch.streamWithModifiers(physical);

    const chunk_buf = try allocator.alloc(win.INPUT, Batch.max_send_chunk);
    defer allocator.free(chunk_buf);

    const first = stream.nextChunk(chunk_buf);
    try std.testing.expectEqual(@as(usize, 4093), first.len);
    try std.testing.expect(stream.phase != .done);

    const second = stream.nextChunk(chunk_buf);
    try std.testing.expectEqual(.done, stream.phase);
    try std.testing.expectEqual(@as(usize, 4 + 20 + 1), second.len);
    try std.testing.expectEqual(@as(u16, 0xd83d), second[0].u.ki.wScan);
    try std.testing.expectEqual(@as(u16, 0xdc4f), second[2].u.ki.wScan);
    try std.testing.expectEqual(@as(u16, win.VK_LSHIFT), second[second.len - 1].u.ki.wVk);
    try std.testing.expectEqual(@as(win.DWORD, 0), second[second.len - 1].u.ki.dwFlags);
}
