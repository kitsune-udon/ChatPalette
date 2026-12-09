const std = @import("std");
const domain = @import("domain");
const protocol = @import("protocol.zig");
const win = @import("win_abi_core");

const input_marker = protocol.input_marker;
const ime_settle_ms: u32 = 12;

const modifiers = [_]u16{ win.VK_LSHIFT, win.VK_RSHIFT, win.VK_LMENU, win.VK_RMENU, win.VK_LCONTROL, win.VK_RCONTROL };
const tracked_mod_mask: u8 = (1 << modifiers.len) - 1;
const alt_mask: u8 = protocol.mod_bit_lmenu | protocol.mod_bit_rmenu;
const ctrl_mask: u8 = protocol.mod_bit_lcontrol | protocol.mod_bit_rcontrol;
const win_mask: u8 = protocol.mod_bit_lwin | protocol.mod_bit_rwin;
const alt_left_idx: usize = 2;
comptime {
    if (protocol.modifier_vks.len < modifiers.len) @compileError("protocol.modifier_vks shorter than keyboard.modifiers");
    for (modifiers, 0..) |vk, i| {
        if (protocol.modifier_vks[i] != vk) @compileError("keyboard.modifiers bit order diverges from protocol.modifier_vks");
    }
}

fn modBit(i: usize) u8 {
    return @as(u8, 1) << @intCast(i);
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

    const prefix_capacity = modifiers.len + 6;

    pub fn prepare(effect: Effect) !Batch {
        const event_count: usize = switch (effect) {
            .enter => 2,
            .clear => 6,
            .insert => |text| blk: {
                const exact_units = try domain.text.validateInputTextUnits(text);
                break :blk exact_units * 2;
            },
        };
        return .{ .effect = effect, .event_count = event_count };
    }

    fn buildPrefix(effect: Effect, physical_mask: u8, buf: *[prefix_capacity]win.INPUT) []win.INPUT {
        var n: usize = 0;
        const mask_with_ctrl = (physical_mask & (alt_mask | win_mask)) != 0 and (physical_mask & ctrl_mask) == 0;
        if (mask_with_ctrl) {
            for (0..alt_left_idx) |i| {
                if ((physical_mask & modBit(i)) == 0) continue;
                buf[n] = virtualKey(modifiers[i], true);
                n += 1;
            }
            buf[n] = virtualKey(win.VK_LCONTROL, false);
            n += 1;
        }
        if ((physical_mask & protocol.mod_bit_lwin) != 0) {
            buf[n] = key(win.VK_LWIN, 0, win.KEYEVENTF_EXTENDEDKEY | win.KEYEVENTF_KEYUP);
            n += 1;
        }
        if ((physical_mask & protocol.mod_bit_rwin) != 0) {
            buf[n] = key(win.VK_RWIN, 0, win.KEYEVENTF_EXTENDEDKEY | win.KEYEVENTF_KEYUP);
            n += 1;
        }
        const start_idx: usize = if (mask_with_ctrl) alt_left_idx else 0;
        for (start_idx..modifiers.len) |i| {
            if ((physical_mask & modBit(i)) == 0) continue;
            buf[n] = virtualKey(modifiers[i], true);
            n += 1;
        }
        if (mask_with_ctrl) {
            buf[n] = virtualKey(win.VK_LCONTROL, true);
            n += 1;
        }
        if (effect == .insert) {
            buf[n] = virtualKey(win.VK_IME_OFF, false);
            buf[n + 1] = virtualKey(win.VK_IME_OFF, true);
            n += 2;
        }
        return buf[0..n];
    }

    // Re-engage Shift first (avoids Windows Ctrl+Shift layout switch), then Ctrl before Alt
    // so re-pressing Ctrl+Alt never delivers a bare Alt keydown to Chromium/Win32 menu bars.
    const press_order = [_]usize{ 0, 1, 4, 5, 2, 3 };

    fn buildSuffix(physical_mask: u8, live_mask: u8, buf: *[modifiers.len]win.INPUT) []win.INPUT {
        const held = physical_mask & live_mask & tracked_mod_mask;
        if (held == 0) return buf[0..0];
        var n: usize = 0;
        for (press_order) |i| {
            if ((held & modBit(i)) == 0) continue;
            buf[n] = virtualKey(modifiers[i], false);
            n += 1;
        }
        return buf[0..n];
    }

    const BodyStream = struct {
        effect: Effect,
        text_pos: usize = 0,
        done: bool = false,

        fn nextChunk(self: *BodyStream, buf: []win.INPUT) []win.INPUT {
            std.debug.assert(buf.len >= 6);
            if (self.done) return buf[0..0];
            var n: usize = 0;
            switch (self.effect) {
                .enter => {
                    buf[0] = virtualKey(win.VK_RETURN, false);
                    buf[1] = virtualKey(win.VK_RETURN, true);
                    n = 2;
                    self.done = true;
                },
                .clear => {
                    buf[0] = virtualKey(win.VK_LCONTROL, false);
                    buf[1] = virtualKey('A', false);
                    buf[2] = virtualKey('A', true);
                    buf[3] = virtualKey(win.VK_LCONTROL, true);
                    buf[4] = virtualKey(win.VK_BACK, false);
                    buf[5] = virtualKey(win.VK_BACK, true);
                    n = 6;
                    self.done = true;
                },
                .insert => |text| {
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
                    self.done = true;
                },
            }
            return buf[0..n];
        }
    };

    fn bodyStream(self: Batch) BodyStream {
        return .{ .effect = self.effect };
    }

    fn pendingBatchCtrlRelease(events: []const win.INPUT, sent: usize) bool {
        var ctrl_depth: isize = 0;
        for (events[0..@min(sent, events.len)]) |ev| {
            if (ev.type != win.INPUT_KEYBOARD or ev.u.ki.wVk != win.VK_LCONTROL) continue;
            if (ev.u.ki.dwFlags & win.KEYEVENTF_KEYUP != 0) {
                ctrl_depth -= 1;
            } else {
                ctrl_depth += 1;
            }
        }
        return ctrl_depth > 0;
    }

    fn buildRestoreEvents(
        physical_mask: u8,
        live_mask: u8,
        current_down_mask: u8,
        pending_release: ?win.INPUT,
        force_lctrl_up: bool,
        buf: *[modifiers.len + 2]win.INPUT,
    ) []win.INPUT {
        const currently_held = live_mask & tracked_mod_mask;
        const want_repress = physical_mask & currently_held;
        var n: usize = 0;
        if (pending_release) |release_event| {
            buf[n] = release_event;
            n += 1;
        }
        for (modifiers, 0..) |vk, i| {
            const bit = modBit(i);
            // Never synthesize KEYUP for a modifier key the user is physically holding right now.
            if ((currently_held & bit) != 0) continue;
            if ((vk == win.VK_LCONTROL and force_lctrl_up) or (current_down_mask & bit) != 0) {
                buf[n] = virtualKey(vk, true);
                n += 1;
            }
        }
        for (press_order) |i| {
            const bit = modBit(i);
            if ((want_repress & bit) == 0 or (current_down_mask & bit) != 0) continue;
            buf[n] = virtualKey(modifiers[i], false);
            n += 1;
        }
        return buf[0..n];
    }

    fn buildLiftedReleases(restored_mask: u8, after_mask: u8, buf: *[modifiers.len]win.INPUT) []win.INPUT {
        const lifted = restored_mask & ~after_mask;
        var n: usize = 0;
        for (modifiers, 0..) |vk, i| {
            if ((lifted & modBit(i)) != 0) {
                buf[n] = virtualKey(vk, true);
                n += 1;
            }
        }
        return buf[0..n];
    }

    fn sentDownMask(events: []const win.INPUT, sent: usize) u8 {
        var mask: u8 = 0;
        for (events[0..@min(sent, events.len)]) |ev| {
            if (ev.type != win.INPUT_KEYBOARD or (ev.u.ki.dwFlags & win.KEYEVENTF_KEYUP) != 0) continue;
            mask |= protocol.modifierBitForVk(ev.u.ki.wVk);
        }
        return mask;
    }

    fn restoreLiveModifiers(
        physical_mask: u8,
        shared: ?*const protocol.SharedState,
        pending_release: ?win.INPUT,
        force_lctrl_up: bool,
        only_repress_held: bool,
    ) void {
        const live_mask: u8 = if (shared) |s| s.readModifiers() else 0;
        var restored_mask: u8 = 0;
        if (only_repress_held) {
            var suffix_buf: [modifiers.len]win.INPUT = undefined;
            const suffix = buildSuffix(physical_mask, live_mask, &suffix_buf);
            if (suffix.len == 0) return;
            const sent = win.SendInput(@intCast(suffix.len), suffix.ptr, @sizeOf(win.INPUT));
            restored_mask = sentDownMask(suffix, sent);
        } else {
            const current_down = protocol.maskFromAsyncKeyStateMasked(tracked_mod_mask);
            var recovery: [modifiers.len + 2]win.INPUT = undefined;
            const events = buildRestoreEvents(physical_mask, live_mask, current_down, pending_release, force_lctrl_up, &recovery);
            if (events.len == 0) return;
            const sent = win.SendInput(@intCast(events.len), events.ptr, @sizeOf(win.INPUT));
            restored_mask = sentDownMask(events, sent);
        }
        if (restored_mask != 0) {
            if (shared) |s| {
                const after_mask = s.readModifiers();
                var lifted_buf: [modifiers.len]win.INPUT = undefined;
                const lifted = buildLiftedReleases(restored_mask, after_mask, &lifted_buf);
                if (lifted.len > 0) {
                    _ = win.SendInput(@intCast(lifted.len), lifted.ptr, @sizeOf(win.INPUT));
                }
            }
        }
    }

    fn restoreModifiers(
        physical_mask: u8,
        shared: ?*const protocol.SharedState,
        pending_release: ?win.INPUT,
        force_lctrl_up: bool,
    ) void {
        restoreLiveModifiers(physical_mask, shared, pending_release, force_lctrl_up, false);
    }

    fn sendSlice(
        events: []win.INPUT,
        target: win.HWND,
        body_sent: bool,
        physical_mask: u8,
        shared: ?*const protocol.SharedState,
    ) !void {
        const sent = win.SendInput(@intCast(events.len), events.ptr, @sizeOf(win.INPUT));
        if (sent == events.len) return;
        restoreModifiers(physical_mask, shared, pendingKeyRelease(events, sent), pendingBatchCtrlRelease(events, sent));
        if (!body_sent and sent == 0) {
            if (win.GetForegroundWindow() != target) return error.ForegroundChanged;
            return error.SendInputFailed;
        }
        return error.InputOutcomeUnknown;
    }

    pub fn send(self: Batch, target: win.HWND) !void {
        const Noop = struct {
            fn call(_: void) void {}
        };
        return self.sendNotifying(target, .{}, {}, Noop.call);
    }

    pub fn sendNotifying(
        self: Batch,
        target: win.HWND,
        exec: protocol.ExecutionToken,
        ctx: anytype,
        comptime beforeFirstSend: fn (@TypeOf(ctx)) void,
    ) !void {
        const shared = exec.shared;
        if (target == null or win.GetForegroundWindow() != target) return error.ForegroundChanged;
        if (exec.abortReason()) |reason| return switch (reason) {
            .cancelled => error.InputCancelled,
            .deadline_exceeded => error.ResolveDeadlineExceeded,
        };
        if (self.event_count == 0) return;

        var stack_chunk: [256]win.INPUT = undefined;
        const buf_len = @max(@as(usize, 6), @min(stack_chunk.len, self.event_count));
        const chunk_buf: []win.INPUT = stack_chunk[0..buf_len];

        if (shared) |s| s.beginSendingInput();
        defer if (shared) |s| s.endSendingInput();

        // Snapshot physical modifiers AFTER entering sending-input mode so any modifier pressed
        // right before `beginSendingInput()` is captured and cleanly released in Phase 1.
        const physical_mask: u8 = protocol.maskFromAsyncKeyState() | (if (shared) |s| s.readModifiers() else 0);
        var prefix_buf: [prefix_capacity]win.INPUT = undefined;
        const prefix = buildPrefix(self.effect, physical_mask, &prefix_buf);

        // Phase 1: modifier release (with bare-Alt/Win Ctrl mask) + optional VK_IME_OFF.
        if (prefix.len > 0) {
            const sent_prefix = win.SendInput(@intCast(prefix.len), prefix.ptr, @sizeOf(win.INPUT));
            if (sent_prefix != prefix.len) {
                restoreModifiers(physical_mask, shared, pendingKeyRelease(prefix, sent_prefix), pendingBatchCtrlRelease(prefix, sent_prefix));
                if (win.GetForegroundWindow() != target) return error.ForegroundChanged;
                return error.SendInputFailed;
            }
            if (self.effect == .insert) {
                if (shared) |s| {
                    _ = s.waitForAbort(exec.cancel_epoch, ime_settle_ms);
                } else {
                    win.Sleep(ime_settle_ms);
                }
            }
            if (win.GetForegroundWindow() != target) {
                restoreModifiers(physical_mask, shared, null, false);
                return error.ForegroundChanged;
            }
            if (exec.abortReason()) |reason| {
                restoreModifiers(physical_mask, shared, null, false);
                return switch (reason) {
                    .cancelled => error.InputCancelled,
                    .deadline_exceeded => error.ResolveDeadlineExceeded,
                };
            }
        }

        var stream = self.bodyStream();
        var next_events = stream.nextChunk(chunk_buf);
        if (next_events.len == 0) {
            if (prefix.len > 0) restoreModifiers(physical_mask, shared, null, false);
            return;
        }

        beforeFirstSend(ctx);

        // Phase 2: stream body chunks with per-chunk foreground, cancellation & deadline re-checks.
        var body_sent = false;
        while (next_events.len > 0) {
            if (body_sent) {
                if (win.GetForegroundWindow() != target) {
                    restoreModifiers(physical_mask, shared, null, false);
                    return error.InputOutcomeUnknown;
                }
                if (exec.isAborted()) {
                    restoreModifiers(physical_mask, shared, null, false);
                    return error.InputOutcomeUnknown;
                }
            }
            try sendSlice(next_events, target, body_sent, physical_mask, shared);
            body_sent = true;
            next_events = if (stream.done) chunk_buf[0..0] else stream.nextChunk(chunk_buf);
        }

        // Phase 3: restore only modifiers still physically held in SharedState.
        restoreLiveModifiers(physical_mask, shared, null, false, true);
    }
};

pub fn insert(target: win.HWND, value: []const u8) !void {
    const batch = try Batch.prepare(.{ .insert = value });
    try batch.send(target);
}

test "keyboard three-phase literal input, masks, and restoration" {
    const batch = try Batch.prepare(.{ .insert = "あ👏" });
    const physical_mask: u8 = protocol.mod_bit_rmenu | protocol.mod_bit_lcontrol;
    var prefix_buf: [Batch.prefix_capacity]win.INPUT = undefined;
    const prefix = Batch.buildPrefix(batch.effect, physical_mask, &prefix_buf);

    var body_stream = batch.bodyStream();
    var body_buf: [32]win.INPUT = undefined;
    const body = body_stream.nextChunk(&body_buf);
    try std.testing.expect(body_stream.done);

    var suffix_buf: [modifiers.len]win.INPUT = undefined;
    const suffix_held = Batch.buildSuffix(physical_mask, physical_mask, &suffix_buf);
    var empty_suffix_buf: [modifiers.len]win.INPUT = undefined;
    const suffix_released = Batch.buildSuffix(physical_mask, 0, &empty_suffix_buf);
    try std.testing.expectEqual(@as(usize, 0), suffix_released.len);

    try std.testing.expectEqual(@as(usize, 4), prefix.len);
    try std.testing.expectEqual(@as(usize, 6), body.len);
    try std.testing.expectEqual(@as(usize, 2), suffix_held.len);
    try std.testing.expectEqual(input_marker, body[0].u.ki.dwExtraInfo);

    // Bare Alt mask
    var alt_buf: [Batch.prefix_capacity]win.INPUT = undefined;
    const alt_prefix = Batch.buildPrefix(.enter, protocol.mod_bit_lmenu, &alt_buf);
    try std.testing.expectEqual(@as(usize, 3), alt_prefix.len);
    try std.testing.expectEqual(@as(u16, win.VK_LCONTROL), alt_prefix[0].u.ki.wVk);
    try std.testing.expectEqual(@as(u16, win.VK_LMENU), alt_prefix[1].u.ki.wVk);
    try std.testing.expectEqual(@as(u16, win.VK_LCONTROL), alt_prefix[2].u.ki.wVk);

    // Editing key rejection & non-foreground rejection
    for ([_][]const u8{ "a\x00b", "a\x08b", "a\tb", "a\nb", "a\rb", "a\x1Bb", "a\x7Fb", "a\u{0085}b", "a\u{009F}b" }) |value|
        try std.testing.expectError(error.TextContainsEditingKey, insert(null, value));
    try std.testing.expectError(error.ForegroundChanged, insert(null, "text"));
    try std.testing.expectError(error.ForegroundChanged, (try Batch.prepare(.enter)).send(null));
    try std.testing.expectError(error.ForegroundChanged, (try Batch.prepare(.clear)).send(null));

    // Alt+Shift release order: LSHIFT up before synthetic LCONTROL down
    var as_buf: [Batch.prefix_capacity]win.INPUT = undefined;
    const as_prefix = Batch.buildPrefix(.{ .insert = "x" }, protocol.mod_bit_lshift | protocol.mod_bit_lmenu, &as_buf);
    try std.testing.expectEqual(@as(usize, 6), as_prefix.len);
    try std.testing.expectEqual(@as(u16, win.VK_LSHIFT), as_prefix[0].u.ki.wVk);
    try std.testing.expectEqual(@as(win.DWORD, win.KEYEVENTF_KEYUP), as_prefix[0].u.ki.dwFlags);
    try std.testing.expectEqual(@as(u16, win.VK_LCONTROL), as_prefix[1].u.ki.wVk);

    // Restore Pass 1 (key-up) before Pass 2 (key-down)
    var restore_buf: [modifiers.len + 2]win.INPUT = undefined;
    const restored = Batch.buildRestoreEvents(
        protocol.mod_bit_lshift,
        protocol.mod_bit_lshift,
        0,
        null,
        true,
        &restore_buf,
    );
    try std.testing.expectEqual(@as(usize, 2), restored.len);
    try std.testing.expectEqual(@as(u16, win.VK_LCONTROL), restored[0].u.ki.wVk);
    try std.testing.expectEqual(@as(u16, win.VK_LSHIFT), restored[1].u.ki.wVk);

    // Restore Pass 2 re-presses Shift -> Ctrl -> Alt (never bare Alt before Ctrl)
    const ca_mask = protocol.mod_bit_lshift | protocol.mod_bit_lmenu | protocol.mod_bit_lcontrol;
    const restored_ca = Batch.buildRestoreEvents(ca_mask, ca_mask, 0, null, false, &restore_buf);
    try std.testing.expectEqual(@as(usize, 3), restored_ca.len);
    try std.testing.expectEqual(@as(u16, win.VK_LSHIFT), restored_ca[0].u.ki.wVk);
    try std.testing.expectEqual(@as(u16, win.VK_LCONTROL), restored_ca[1].u.ki.wVk);
    try std.testing.expectEqual(@as(u16, win.VK_LMENU), restored_ca[2].u.ki.wVk);
}
