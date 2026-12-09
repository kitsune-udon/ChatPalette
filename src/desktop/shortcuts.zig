const std = @import("std");
const domain = @import("domain").shortcuts;
const win = @import("desktop_win").api;

pub const Action = domain.Action;
pub const action_count = domain.action_count;
pub const default_keys = domain.default_keys;
pub const ctrl = domain.ctrl;
pub const alt = domain.alt;
pub const shift = domain.shift;
pub const windows: u8 = 8;
pub const Chord = domain.Chord;
pub const Bindings = domain.Bindings;
pub const Parsed = domain.Parsed;
pub const Inspection = domain.Inspection;
pub const parse = domain.parse;
pub const validate = domain.validate;
pub const inspect = domain.inspect;

pub fn virtualKey(key: domain.Key) u8 {
    return switch (key) {
        .alphanumeric => |character| character,
        .function => |number| @intCast(win.VK_F1 + number - 1),
        .escape => win.VK_ESCAPE,
    };
}

pub fn matches(chord: Chord, vk: u8, modifiers: u8) bool {
    return virtualKey(chord.key) == vk and chord.modifiers == modifiers;
}

pub fn label(chord: ?Chord, buffer: []u8) []const u8 {
    const value = chord orelse return "未割当";
    if (value.key == .escape) return "Esc";
    var writer = std.Io.Writer.fixed(buffer);
    if (value.modifiers & ctrl != 0) writer.writeAll("Ctrl+") catch unreachable;
    if (value.modifiers & alt != 0) writer.writeAll("Alt+") catch unreachable;
    if (value.modifiers & shift != 0) writer.writeAll("Shift+") catch unreachable;
    switch (value.key) {
        .alphanumeric => |character| writer.writeByte(character) catch unreachable,
        .function => |number| writer.print("F{d}", .{number}) catch unreachable,
        .escape => unreachable,
    }
    return writer.buffered();
}

pub fn slotText(out: []u8, shortcut_keys: [action_count][]const u8, profile: bool, slot: u8) []const u8 {
    if (slot == 0 or slot > 2) return "";
    const first: Action = if (profile) .profile1 else .shared1;
    const key = shortcut_keys[@intFromEnum(first) + slot - 1];
    if (key.len == 0) return "無効";
    const chord = (parse(key) catch return key).?;
    if (chord.key == .escape) return key;
    return label(chord, out);
}

pub const Event = struct {
    action: Action,
    window: usize,
};
pub const Decision = struct {
    consume: bool = false,
    event: ?Event = null,
};
const HeldEntry = struct {
    vk: u8,
    event: Event,
};

/// The main key owns its release even if modifiers are released first.
/// Uses 256-bit sets plus a small active-chord array (~500 B vs 8.5 KiB sparse `[256]Held`).
pub const Tracker = struct {
    const max_pending_events = 16;

    bindings: Bindings = @splat(null),
    bound_vks: std.StaticBitSet(256) = std.StaticBitSet(256).initEmpty(),
    captured_vks: std.StaticBitSet(256) = std.StaticBitSet(256).initEmpty(),
    held_events: [max_pending_events]HeldEntry = undefined,
    held_len: u8 = 0,

    pub fn init(bindings: Bindings) Tracker {
        var tracker: Tracker = .{ .bindings = bindings };
        tracker.rebuildBoundVks();
        return tracker;
    }

    fn rebuildBoundVks(self: *Tracker) void {
        self.bound_vks = std.StaticBitSet(256).initEmpty();
        for (self.bindings) |binding| {
            if (binding) |chord| self.bound_vks.set(virtualKey(chord.key));
        }
    }

    pub fn replace(self: *Tracker, bindings: Bindings) void {
        self.bindings = bindings;
        self.rebuildBoundVks();
        self.held_len = 0;
    }

    pub fn clearCaptured(self: *Tracker) void {
        self.captured_vks = std.StaticBitSet(256).initEmpty();
        self.held_len = 0;
    }

    /// Reconciles captured keys whose physical KEYUP was lost (e.g., focus moved to an elevated/UAC window).
    pub fn reconcileReleased(self: *Tracker, isDown: *const fn (u8) bool) void {
        if (self.captured_vks.count() == 0) return;
        const snapshot = self.captured_vks;
        var it = snapshot.iterator(.{});
        while (it.next()) |bit| {
            const vk: u8 = @intCast(bit);
            if (!isDown(vk)) {
                self.captured_vks.unset(vk);
                _ = self.takeHeldEvent(vk);
            }
        }
    }

    pub fn isBoundVk(self: *const Tracker, vk: u8) bool {
        return self.bound_vks.isSet(vk);
    }

    pub fn isCaptured(self: *const Tracker, vk: u8) bool {
        return self.captured_vks.isSet(vk);
    }

    fn takeHeldEvent(self: *Tracker, vk: u8) ?Event {
        for (self.held_events[0..self.held_len], 0..) |entry, i| {
            if (entry.vk == vk) {
                const last = self.held_len - 1;
                if (i != last) self.held_events[i] = self.held_events[last];
                self.held_len = last;
                return entry.event;
            }
        }
        return null;
    }

    fn putHeldEvent(self: *Tracker, vk: u8, event: Event) bool {
        for (self.held_events[0..self.held_len]) |*entry| {
            if (entry.vk == vk) {
                entry.event = event;
                return true;
            }
        }
        if (self.held_len >= max_pending_events) return false;
        self.held_events[self.held_len] = .{ .vk = vk, .event = event };
        self.held_len += 1;
        return true;
    }

    pub fn key(self: *Tracker, vk: u8, released: bool, modifiers: u8, window: usize, browser: bool, stoppable: bool) Decision {
        const matched: ?Action = if (released) null else for (self.bindings, 0..) |binding, i| {
            if (binding) |chord| if (matches(chord, vk, modifiers)) break @enumFromInt(i);
        } else null;
        return self.keyMatched(vk, released, matched, window, browser, stoppable);
    }

    pub fn keyMatched(self: *Tracker, vk: u8, released: bool, matched_action: ?Action, window: usize, browser: bool, stoppable: bool) Decision {
        if (released) {
            const was_captured = self.captured_vks.isSet(vk);
            if (!was_captured) return .{};
            self.captured_vks.unset(vk);
            return .{ .consume = true, .event = self.takeHeldEvent(vk) };
        }
        if (self.captured_vks.isSet(vk)) return .{ .consume = true };
        const action = matched_action orelse return .{};
        if (action == .stop) {
            if (!stoppable) return .{};
            self.captured_vks.set(vk);
            return .{ .consume = true, .event = .{ .action = action, .window = window } };
        }
        if (action != .palette and !browser) return .{};
        if (!self.putHeldEvent(vk, .{ .action = action, .window = window })) return .{};
        self.captured_vks.set(vk);
        return .{ .consume = true };
    }
};

test "keys run in release order, repeats are swallowed, and stop fires on press" {
    var tracker = Tracker.init(try validate(default_keys));
    const mods = ctrl | alt;
    try std.testing.expect(!tracker.key('F', false, mods, 10, false, false).consume);
    try std.testing.expect(tracker.key('F', false, mods, 20, true, false).consume);
    try std.testing.expectEqual(@as(?Event, null), tracker.key('F', false, mods, 20, true, false).event);
    try std.testing.expect(tracker.key('3', false, mods, 20, true, false).consume);
    try std.testing.expectEqual(Event{ .action = .shared1, .window = 20 }, tracker.key('3', true, mods, 20, true, false).event.?);
    try std.testing.expectEqual(Event{ .action = .chat_focus, .window = 20 }, tracker.key('F', true, 0, 30, false, false).event.?);
    try std.testing.expect(!tracker.key(0x1B, false, 0, 20, true, false).consume);
    try std.testing.expectEqual(Action.stop, tracker.key(0x1B, false, 0, 20, true, true).event.?.action);
    try std.testing.expectEqual(@as(?Event, null), tracker.key(0x1B, true, 0, 20, true, true).event);
}

test "remapping does not leak the release of a swallowed key" {
    var tracker = Tracker.init(try validate(default_keys));
    _ = tracker.key('F', false, ctrl | alt, 20, true, false);
    tracker.replace(try validate(default_keys));
    const release = tracker.key('F', true, ctrl | alt, 20, true, false);
    try std.testing.expect(release.consume and release.event == null);
}

test "bound_vks tracks active bindings across init and replace" {
    var tracker = Tracker.init(try validate(default_keys));
    try std.testing.expect(tracker.isBoundVk('F'));
    try std.testing.expect(tracker.isBoundVk(win.VK_ESCAPE));
    try std.testing.expect(!tracker.isBoundVk('Z'));
    var updated = default_keys;
    updated[@intFromEnum(Action.chat_focus)] = "^!z";
    tracker.replace(try validate(updated));
    try std.testing.expect(!tracker.isBoundVk('F'));
    try std.testing.expect(tracker.isBoundVk('Z'));
    try std.testing.expect(@sizeOf(Tracker) < 1024);
}

test "reconcileReleased drops orphaned captured keys while keeping physically held ones" {
    var tracker = Tracker.init(try validate(default_keys));
    const mods = ctrl | alt;
    try std.testing.expect(tracker.key('F', false, mods, 20, true, false).consume);
    try std.testing.expect(tracker.key('3', false, mods, 20, true, false).consume);
    tracker.reconcileReleased(struct {
        fn isDown(vk: u8) bool {
            return vk == '3';
        }
    }.isDown);
    try std.testing.expect(!tracker.isCaptured('F'));
    try std.testing.expect(tracker.isCaptured('3'));
    // Uncaptured 'F' is no longer swallowed and does not fire stale event.
    try std.testing.expect(!tracker.key('F', false, 0, 20, true, false).consume);
    // Still-held '3' fires normally on release.
    try std.testing.expectEqual(Event{ .action = .shared1, .window = 20 }, tracker.key('3', true, 0, 20, true, false).event.?);

    // Overflowing `held_events` fails open without consuming or setting `captured_vks`.
    var full = Tracker.init(try validate(default_keys));
    for (0..Tracker.max_pending_events) |i| {
        const vk: u8 = @intCast('A' + i);
        try std.testing.expect(full.keyMatched(vk, false, .chat_focus, 20, true, false).consume);
    }
    const overflow = full.keyMatched('Z', false, .chat_focus, 20, true, false);
    try std.testing.expect(!overflow.consume and !full.isCaptured('Z'));
}
