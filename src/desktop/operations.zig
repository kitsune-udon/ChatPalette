const std = @import("std");
const domain = @import("domain");
const worker_frame = @import("worker").protocol;
const shortcuts = @import("shortcuts.zig");
const model = @import("storage");

pub const VideoId = domain.youtube.VideoId;
pub const PageToken = worker_frame.PageToken;

/// Strongly-typed shortcut queue generation token (cannot be confused with `ReactionGen`).
pub const QueueGen = enum(u64) {
    initial = 0,
    _,

    pub fn next(self: QueueGen) QueueGen {
        return @enumFromInt(@intFromEnum(self) +% 1);
    }
};

pub fn pageToken(value: []const u8) ?PageToken {
    return worker_frame.pageToken(value);
}

pub fn videoId(value: []const u8) ?VideoId {
    return domain.youtube.videoId(value);
}

pub const InputPlan = struct {
    lease: ?model.Snapshot.LibraryLease = null,
    scope: []const u8,
    id: []const u8,
    text: []const u8,
    channel: []const u8,
    settings_revision: u64,
    captured_snapshot_version: ?u64 = null,

    pub fn captureSnapshot(snapshot: *model.Snapshot, settings_revision: u64, scope: []const u8, item: model.Item) !InputPlan {
        const lease = snapshot.acquireLease();
        errdefer lease.release();
        var leased_scope: []const u8 = "";
        var leased_channel: []const u8 = "";
        const items: []const model.Item = if (scope.len != 0) blk: {
            const profile = lease.findProfile(scope) orelse return error.ProfileChanged;
            leased_scope = profile.id;
            leased_channel = profile.channel;
            break :blk profile.items;
        } else lease.sharedItems();
        const idx = model.findItemId(items, item.id) orelse return error.ItemMissing;
        const leased_item = items[idx];
        if (!std.mem.eql(u8, leased_item.text, item.text)) return error.ItemMissing;
        return .{
            .lease = lease,
            .scope = leased_scope,
            .id = leased_item.id,
            .text = leased_item.text,
            .channel = leased_channel,
            .settings_revision = settings_revision,
            .captured_snapshot_version = snapshot.version,
        };
    }

    pub fn take(self: *InputPlan) InputPlan {
        const out = self.*;
        self.lease = null;
        return out;
    }

    pub fn deinit(self: *InputPlan) void {
        if (self.lease) |lease| {
            lease.release();
            self.lease = null;
        }
    }

    pub fn currentSnapshot(self: *const InputPlan, snapshot: *const model.Snapshot, settings_revision: u64) bool {
        return settings_revision == self.settings_revision and self.itemCurrentSnapshot(snapshot);
    }

    pub fn itemCurrentSnapshot(self: *const InputPlan, snapshot: *const model.Snapshot) bool {
        if (self.captured_snapshot_version != null and self.captured_snapshot_version.? == snapshot.version) {
            if (self.scope.len != 0) {
                const prefs = snapshot.data.preferences;
                if (!prefs.auto_mode and !std.mem.eql(u8, self.scope, prefs.input_profile_id)) return false;
            }
            return true;
        }
        return self.itemCurrent(snapshot.data);
    }

    pub fn itemCurrent(self: *const InputPlan, data: model.Data) bool {
        const items: []const model.Item = if (self.scope.len != 0) blk: {
            const idx = data.findProfileIndex(self.scope) orelse return false;
            const profile = data.profiles[idx];
            if (!std.mem.eql(u8, self.channel, profile.channel)) return false;
            if (!data.preferences.auto_mode and !std.mem.eql(u8, self.scope, data.preferences.input_profile_id)) return false;
            break :blk profile.items;
        } else data.shared_items;
        const idx = model.findItemId(items, self.id) orelse return false;
        const item = items[idx];
        return std.mem.eql(u8, self.text, item.text);
    }
};

pub const FocusProof = struct {
    text: [64]u8 = undefined,
    len: usize = 0,

    pub fn save(self: *FocusProof, token: []const u8) bool {
        self.len = 0;
        if (token.len == 0 or token.len > self.text.len or !domain.text.isAsciiHex(token)) return false;
        @memcpy(self.text[0..token.len], token);
        self.len = token.len;
        return true;
    }

    pub fn take(self: *FocusProof, buffer: *[64]u8) []const u8 {
        const token = buffer[0..self.len];
        @memcpy(token, self.text[0..self.len]);
        self.len = 0;
        return token;
    }
};

pub const Command = struct {
    event: shortcuts.Event,
    generation: QueueGen,
    /// The library revision at acceptance, used by the palette shortcut.
    library: u64,
    slot: ?SlotSource = null,

    pub fn release(self: Command) void {
        if (self.slot) |source| source.library.release();
    }
};

pub const SlotSource = struct {
    pub const Scope = union(enum) {
        shared,
        automatic,
        manual: []const u8,

        pub fn current(self: Scope, preferences: model.Preferences) bool {
            return switch (self) {
                .shared => true,
                .automatic => preferences.auto_mode,
                .manual => |id| !preferences.auto_mode and std.mem.eql(u8, preferences.input_profile_id, id),
            };
        }
    };

    library: model.Snapshot.LibraryLease,
    scope: Scope,
};

pub const Queue = struct {
    pub const capacity: usize = 32;
    const mask: usize = capacity - 1;

    ring: [capacity]Command = undefined,
    head: usize = 0,
    len: usize = 0,
    queued_reaction_count: u32 = 0,
    generation: QueueGen = .initial,
    target: usize = 0,
    video: ?VideoId = null,
    page: ?PageToken = null,
    focus: FocusProof = .{},
    active: bool = false,
    active_generation: QueueGen = .initial,

    pub fn deinit(self: *Queue) void {
        self.cancel();
    }

    pub fn pendingLen(self: Queue) usize {
        return self.len;
    }

    pub fn pendingAt(self: Queue, idx: usize) Command {
        std.debug.assert(idx < self.len);
        return self.ring[(self.head + idx) & mask];
    }

    pub fn busy(self: Queue) bool {
        return self.active or self.len > 0;
    }

    pub fn hasQueuedReaction(self: Queue) bool {
        return self.queued_reaction_count > 0;
    }

    pub fn enqueue(self: *Queue, event: shortcuts.Event, library: u64, operation_video: ?VideoId) !void {
        try self.enqueueWithSlot(event, library, operation_video, null);
    }

    pub fn enqueueShortcut(self: *Queue, snapshot: *model.Snapshot, library_revision: u64, event: shortcuts.Event, video: ?VideoId) !void {
        const scope: SlotSource.Scope = switch (event.action) {
            .shared1, .shared2 => .shared,
            .profile1, .profile2 => scope: {
                const data = snapshot.data;
                if (data.preferences.auto_mode) break :scope .automatic;
                const selected = data.findProfile(data.preferences.input_profile_id);
                break :scope .{ .manual = if (selected) |profile| profile.id else "" };
            },
            else => return self.enqueue(event, library_revision, video),
        };
        const library = snapshot.acquireLease();
        errdefer library.release();
        try self.enqueueWithSlot(event, library_revision, video, .{
            .library = library,
            .scope = scope,
        });
    }

    /// On success the queue owns the slot source until the operation finishes or is discarded.
    fn enqueueWithSlot(self: *Queue, event: shortcuts.Event, library: u64, operation_video: ?VideoId, source: ?SlotSource) !void {
        if (self.target != 0 and self.target != event.window) self.cancel();
        if (self.len >= capacity) return error.QueueFull;
        self.ring[(self.head + self.len) & mask] = .{ .event = event, .generation = self.generation, .library = library, .slot = source };
        self.len += 1;
        if (event.action == .reaction) self.queued_reaction_count += 1;
        self.target = event.window;
        if (self.video == null) self.video = operation_video;
    }

    pub fn next(self: *Queue) ?Command {
        if (self.active or self.len == 0) return null;
        const command = self.ring[self.head];
        self.head = (self.head + 1) & mask;
        self.len -= 1;
        self.active = true;
        self.active_generation = command.generation;
        if (command.event.action == .reaction and self.queued_reaction_count > 0) self.queued_reaction_count -= 1;
        return command;
    }

    pub fn nextTicket(self: *Queue) ?QueueTicket {
        const command = self.next() orelse return null;
        return QueueTicket.init(self, command);
    }

    pub fn accepts(self: Queue, command: Command, foreground: usize) bool {
        return self.active and command.generation == self.generation and command.event.window == foreground and
            self.target == foreground and foreground != 0;
    }

    fn bindVideoForGeneration(self: *Queue, generation: QueueGen, actual: VideoId) bool {
        if (!self.active or self.generation != generation) return false;
        if (self.video) |bound| return std.mem.eql(u8, &bound, &actual);
        self.video = actual;
        return true;
    }

    fn bindPageForGeneration(self: *Queue, generation: QueueGen, actual: PageToken) bool {
        if (!self.active or self.generation != generation) return false;
        if (self.page) |bound| return std.mem.eql(u8, &bound, &actual);
        self.page = actual;
        return true;
    }

    /// Binds video/page context for a non-shortcut (e.g. palette) operation targeting the current queue target.
    pub fn bindTargetContext(self: *Queue, target: usize, actual_video: VideoId, actual_page: PageToken) void {
        if (target == 0 or self.target != target) return;
        if (self.video == null) self.video = actual_video;
        if (self.page == null) self.page = actual_page;
    }

    pub fn finish(self: *Queue, command: Command, succeeded: bool) void {
        command.release();
        if (self.active and self.active_generation == command.generation) {
            self.active = false;
        }
        if (command.generation != self.generation) return;
        if (!succeeded or self.len == 0) self.cancel();
    }

    pub fn cancel(self: *Queue) void {
        self.generation = self.generation.next();
        for (0..self.len) |i| {
            self.ring[(self.head + i) & mask].release();
        }
        self.head = 0;
        self.len = 0;
        self.queued_reaction_count = 0;
        self.target = 0;
        self.video = null;
        self.page = null;
        self.focus.len = 0;
    }
};

/// RAII ownership handle for an active dequeued `Command`.
/// Guarantees `queue.finish(command, false)` runs on `deinit()` unless explicitly
/// settled via `finish(succeeded)` or moved via `take()`.
/// Also gates generation-scoped mutations (`bindVideo`, `bindPage`) so superseded
/// replies can never pollute a cancelled or successor queue generation.
pub const QueueTicket = struct {
    queue: ?*Queue = null,
    command: Command = undefined,

    pub fn init(queue: *Queue, command: Command) QueueTicket {
        return .{ .queue = queue, .command = command };
    }

    pub fn isActive(self: QueueTicket) bool {
        return self.queue != null;
    }

    pub fn isCurrent(self: QueueTicket) bool {
        const q = self.queue orelse return false;
        return q.active and q.generation == self.command.generation;
    }

    pub fn bindVideo(self: *const QueueTicket, actual: VideoId) bool {
        const q = self.queue orelse return false;
        return q.bindVideoForGeneration(self.command.generation, actual);
    }

    pub fn bindPage(self: *const QueueTicket, actual: PageToken) bool {
        const q = self.queue orelse return false;
        return q.bindPageForGeneration(self.command.generation, actual);
    }

    pub fn finish(self: *QueueTicket, succeeded: bool) void {
        if (self.queue) |q| {
            const cmd = self.command;
            self.queue = null;
            q.finish(cmd, succeeded);
        }
    }

    pub fn take(self: *QueueTicket) QueueTicket {
        const out = self.*;
        self.queue = null;
        return out;
    }

    pub fn deinit(self: *QueueTicket) void {
        self.finish(false);
    }
};

test "QueueTicket RAII releases queue.active and LibraryLease on drop unless moved or finished" {
    const allocator = std.testing.allocator;
    var queue: Queue = .{};
    defer queue.deinit();
    {
        var snap = try model.Snapshot.clone(allocator, .{
            .shared_items = &.{.{ .id = "q1", .name = "N", .text = "T", .slot = 1 }},
        });
        defer snap.deinit();
        try queue.enqueueShortcut(&snap, 1, .{ .action = .shared1, .window = 10 }, null);
    }
    {
        var ticket = queue.nextTicket() orelse return error.TestUnexpectedResult;
        defer ticket.deinit();
        try std.testing.expect(queue.active and ticket.isActive());
        var moved = ticket.take();
        defer moved.deinit();
        try std.testing.expect(!ticket.isActive() and moved.isActive() and queue.active);
    }
    // Both `moved.deinit()` and `ticket.deinit()` ran; queue.active and LibraryLease must be released cleanly.
    try std.testing.expect(!queue.active);
}

test "cancelling queued slots keeps only the running command's library alive" {
    const allocator = std.testing.allocator;
    var queue: Queue = .{};
    defer queue.deinit();
    {
        var snapshot = try model.Snapshot.clone(allocator, .{
            .shared_items = &.{.{ .id = "admitted", .name = "item", .text = "original", .slot = 1 }},
        });
        defer snapshot.deinit();
        for (0..2) |_| {
            try queue.enqueueShortcut(&snapshot, 1, .{ .action = .shared1, .window = 2 }, null);
        }
    }

    const running = queue.next() orelse return error.MissingSlotCommand;
    defer queue.finish(running, false);
    try queue.enqueue(.{ .action = .chat_focus, .window = 3 }, 2, null);
    try std.testing.expectEqual(@as(usize, 1), queue.pendingLen());
    try std.testing.expect(running.slot.?.scope == .shared);
    try std.testing.expectEqualStrings("original", running.slot.?.library.sharedItems()[0].text);
    try std.testing.expect(!queue.accepts(running, 2));
}

test "queued input retains its tab proof and a new generation may bind another tab" {
    var queue: Queue = .{};
    defer queue.deinit();
    const first = pageToken("0123456789abcdef0123456789abcdef").?;
    const second = pageToken("abcdef0123456789abcdef0123456789").?;
    try std.testing.expect(pageToken("bind") == null);
    try std.testing.expect(pageToken("x123456789abcdef0123456789abcdef") == null);
    try queue.enqueue(.{ .action = .shared1, .window = 2 }, 1, null);
    try queue.enqueue(.{ .action = .chat_send, .window = 2 }, 1, null);
    var running = queue.nextTicket().?;
    try std.testing.expect(running.bindPage(first));
    try std.testing.expect(!running.bindPage(second));
    running.finish(true);
    var stale = queue.nextTicket().?;
    try std.testing.expectEqual(first, queue.page.?);
    stale.finish(false);
    try std.testing.expect(queue.page == null);
    try queue.enqueue(.{ .action = .chat_send, .window = 2 }, 1, null);
    var next_ticket = queue.nextTicket().?;
    defer next_ticket.deinit();
    try std.testing.expect(next_ticket.bindPage(second));
}

test "a window change discards old page proofs and preserves the waiting successor" {
    var queue: Queue = .{};
    defer queue.deinit();
    try queue.enqueue(.{ .action = .chat_clear, .window = 23 }, 1, null);
    var old = queue.nextTicket().?;
    try std.testing.expect(old.bindVideo("ZigTest0001".*));
    try std.testing.expect(old.bindPage(pageToken("0123456789abcdef0123456789abcdef").?));
    try std.testing.expect(queue.focus.save("a1b2c3"));
    try queue.enqueue(.{ .action = .chat_focus, .window = 23 }, 1, null);

    try queue.enqueue(.{ .action = .chat_send, .window = 24 }, 1, null);
    try std.testing.expect(!queue.accepts(old.command, 23));
    try std.testing.expect(!old.isCurrent());
    // Stale ticket cannot pollute the cancelled/successor generation with old video/page proofs.
    try std.testing.expect(!old.bindVideo("ZigTest0001".*));
    try std.testing.expect(!old.bindPage(pageToken("0123456789abcdef0123456789abcdef").?));
    try std.testing.expect(queue.next() == null);
    try std.testing.expect(queue.video == null and queue.page == null and queue.focus.len == 0);

    old.finish(false);
    var successor = queue.nextTicket().?;
    try std.testing.expectEqual(shortcuts.Action.chat_send, successor.command.event.action);
    try std.testing.expect(queue.accepts(successor.command, 24));
    try std.testing.expect(successor.bindVideo("ZigTest0002".*));
    try std.testing.expect(successor.bindPage(pageToken("abcdef0123456789abcdef0123456789").?));
    successor.finish(true);
    try std.testing.expect(!queue.busy());
}

test "stale generation finish cannot clear active flag of an already-running successor" {
    var queue: Queue = .{};
    defer queue.deinit();
    try queue.enqueue(.{ .action = .chat_focus, .window = 10 }, 1, null);
    const stale_cmd = queue.next().?;
    queue.cancel();
    // Manually settle gen-0 so gen-1 starts, then verify a late gen-0 finish leaves gen-1 active.
    queue.finish(stale_cmd, false);
    try queue.enqueue(.{ .action = .chat_send, .window = 11 }, 1, null);
    var active_ticket = queue.nextTicket().?;
    defer active_ticket.deinit();
    try std.testing.expect(queue.active);
    queue.finish(.{ .event = .{ .action = .chat_focus, .window = 10 }, .generation = stale_cmd.generation, .library = 1 }, false);
    try std.testing.expect(queue.active);
    try std.testing.expect(queue.accepts(active_ticket.command, 11));
}

pub const Reaction = struct {
    target: usize,
    video: VideoId,
    page: PageToken,
    kind: u8,
    count: u32,
    interval: u32,
    due_ns: u64 = 0,
    phase_anchor_ns: u64 = 0,
    completed: u32 = 0,
    started_ns: u64 = 0,
    first_acknowledged_start_ns: u64 = 0,
    last_acknowledged_start_ns: u64 = 0,
    stop_requested: bool = false,
    awaiting_worker: bool = false,

    pub fn stop(self: *Reaction) void {
        self.stop_requested = true;
    }

    fn phaseBase(self: Reaction, now_ns: u64) u64 {
        const interval_ns = @as(u64, self.interval) * std.time.ns_per_ms;
        if (self.completed == 0 or interval_ns == 0 or now_ns < self.due_ns) return now_ns;
        // Compensate small timer wakeup jitter without shortening intervals into catch-up bursts after slow requests.
        const max_phase_drift = @min(interval_ns / 4, 25 * std.time.ns_per_ms);
        return if (now_ns - self.due_ns <= max_phase_drift) self.due_ns else now_ns;
    }

    pub fn begin(self: *Reaction, now_ns: u64) bool {
        if (self.stop_requested or self.awaiting_worker or self.completed >= self.count or now_ns < self.due_ns) return false;
        self.awaiting_worker = true;
        self.phase_anchor_ns = self.phaseBase(now_ns);
        self.markSendStart(now_ns);
        return true;
    }

    pub fn markSendStart(self: *Reaction, now_ns: u64) void {
        self.started_ns = now_ns;
        const interval_ns = @as(u64, self.interval) * std.time.ns_per_ms;
        if (self.completed == 0 or interval_ns == 0) {
            self.phase_anchor_ns = now_ns;
            self.due_ns = now_ns + interval_ns;
            return;
        }
        const phase_next = self.phase_anchor_ns + interval_ns;
        self.due_ns = if (now_ns >= phase_next) now_ns + interval_ns else phase_next;
    }

    pub fn remainingNs(self: Reaction, now_ns: u64) u64 {
        return self.due_ns -| now_ns;
    }

    pub fn remainingMs(self: Reaction, now_ns: u64) u32 {
        const remaining = self.remainingNs(now_ns);
        return @intCast(std.math.divCeil(u64, remaining, std.time.ns_per_ms) catch unreachable);
    }

    /// Count the acknowledged operation even when stop was requested during the request.
    pub fn acknowledge(self: *Reaction, operated: bool) bool {
        self.awaiting_worker = false;
        if (operated) {
            if (self.completed == 0) self.first_acknowledged_start_ns = self.started_ns;
            self.last_acknowledged_start_ns = self.started_ns;
            self.completed += 1;
        }
        return operated and !self.stop_requested and self.completed < self.count;
    }

    pub fn meanStartIntervalMs(self: Reaction) ?u64 {
        if (self.completed < 2) return null;
        const intervals: u64 = self.completed - 1;
        const elapsed = self.last_acknowledged_start_ns - self.first_acknowledged_start_ns;
        const divisor = intervals * std.time.ns_per_ms;
        return (elapsed + divisor / 2) / divisor;
    }

    pub fn succeeded(self: Reaction) bool {
        return !self.stop_requested and self.completed == self.count;
    }
};

test "the queue binds the video to one target and discards only the stale session" {
    var queue: Queue = .{};
    defer queue.deinit();
    try queue.enqueue(.{ .action = .chat_focus, .window = 23 }, 7, null);
    try queue.enqueue(.{ .action = .shared1, .window = 23 }, 7, null);
    var first = queue.nextTicket().?;
    try std.testing.expect(queue.accepts(first.command, 23) and !queue.accepts(first.command, 24));
    try std.testing.expect(first.bindVideo("ZigTest0001".*));
    try std.testing.expect(!first.bindVideo("ZigTest0002".*));
    try std.testing.expect(queue.focus.save("a1b2c3"));
    first.finish(true);
    var old = queue.nextTicket().?;
    try std.testing.expectEqual(shortcuts.Action.shared1, old.command.event.action);
    var token: [64]u8 = undefined;
    try std.testing.expectEqualStrings("a1b2c3", queue.focus.take(&token));
    try std.testing.expectEqualStrings("", queue.focus.take(&token));
    queue.cancel();
    try queue.enqueue(.{ .action = .shared2, .window = 24 }, 8, null);
    try std.testing.expect(!queue.accepts(old.command, 24));
    try std.testing.expect(!old.bindVideo("ZigTest0001".*));
    old.finish(false);
    try std.testing.expectEqual(shortcuts.Action.shared2, queue.next().?.event.action);
}

test "a quick reaction keeps its video and queue until it reaches a terminal result" {
    const video = "ZigTest0001".*;
    var queue: Queue = .{};
    defer queue.deinit();

    try queue.enqueue(.{ .action = .reaction, .window = 23 }, 7, null);
    var ticket = queue.nextTicket().?;
    try std.testing.expect(ticket.bindVideo(video));
    var job: Reaction = .{ .target = 23, .video = video, .page = @splat(0), .kind = 1, .count = 2, .interval = 0 };
    try queue.enqueue(.{ .action = .shared1, .window = 23 }, 7, video);
    try std.testing.expect(queue.next() == null);
    try std.testing.expect(job.begin(0) and job.acknowledge(true));
    try std.testing.expect(!job.succeeded());
    try std.testing.expect(queue.next() == null);
    try std.testing.expect(job.begin(1) and !job.acknowledge(true));
    ticket.finish(job.succeeded());
    var following = queue.nextTicket().?;
    try std.testing.expectEqual(shortcuts.Action.shared1, following.command.event.action);
    try std.testing.expect(!following.bindVideo("ZigTest0002".*));
    following.finish(false);
    try std.testing.expect(!queue.busy());
}

test "a failed quick reaction clears its own generation and preserves a replacement" {
    const video = "ZigTest0001".*;
    var queue: Queue = .{};
    defer queue.deinit();

    try queue.enqueue(.{ .action = .reaction, .window = 23 }, 7, video);
    var failed = queue.nextTicket().?;
    try queue.enqueue(.{ .action = .shared1, .window = 23 }, 7, video);
    failed.finish(false);
    try std.testing.expect(!queue.busy());

    try queue.enqueue(.{ .action = .reaction, .window = 23 }, 7, video);
    var stale = queue.nextTicket().?;
    try queue.enqueue(.{ .action = .shared2, .window = 24 }, 7, "ZigTest0002".*);
    try std.testing.expect(!queue.accepts(stale.command, 23));
    stale.finish(false);
    var successor = queue.nextTicket().?;
    defer successor.deinit();
    try std.testing.expectEqual(shortcuts.Action.shared2, successor.command.event.action);
    try std.testing.expect(!successor.bindVideo(video));
    try std.testing.expect(successor.bindVideo("ZigTest0002".*));
}

test "reaction intervals count from request start and stop retains the in-flight result" {
    const ms = std.time.ns_per_ms;
    var reaction: Reaction = .{ .target = 23, .video = "ZigTest0001".*, .page = @splat(0), .kind = 1, .count = 10, .interval = 200, .due_ns = 3000 * ms };
    try std.testing.expect(!reaction.begin(3000 * ms - 1));
    try std.testing.expect(reaction.begin(3000 * ms));
    try std.testing.expect(!reaction.begin(3200 * ms));
    try std.testing.expect(reaction.acknowledge(true));
    try std.testing.expectEqual(@as(u32, 1), reaction.remainingMs(3200 * ms - 1));
    try std.testing.expect(!reaction.begin(3200 * ms - 1));
    try std.testing.expect(reaction.begin(3200 * ms));
    reaction.stop();
    try std.testing.expect(!reaction.acknowledge(true));
    try std.testing.expectEqual(@as(u32, 2), reaction.completed);
    try std.testing.expect(!reaction.begin(3400 * ms));
    reaction.count = reaction.completed;
    try std.testing.expect(!reaction.succeeded());
}

test "reaction timing excludes registration synchronization and unacknowledged attempts" {
    const ms = std.time.ns_per_ms;
    var reaction: Reaction = .{ .target = 23, .video = "ZigTest0001".*, .page = @splat(0), .kind = 1, .count = 10, .interval = 200 };
    try std.testing.expect(reaction.begin(0));
    reaction.markSendStart(150 * ms);
    try std.testing.expect(reaction.acknowledge(true));
    try std.testing.expectEqual(null, reaction.meanStartIntervalMs());
    try std.testing.expect(!reaction.begin(349 * ms));
    try std.testing.expect(reaction.begin(350 * ms));
    reaction.markSendStart(350 * ms + ms / 2);
    try std.testing.expect(reaction.acknowledge(true));
    try std.testing.expectEqual(@as(u32, 0), reaction.remainingMs(600 * ms));
    try std.testing.expect(reaction.begin(600 * ms));
    reaction.markSendStart(600 * ms);
    try std.testing.expect(!reaction.acknowledge(false));
    try std.testing.expectEqual(@as(?u64, 201), reaction.meanStartIntervalMs());
}

test "reaction scheduling compensates small timer jitter without catch-up bursts after overruns" {
    const ms = std.time.ns_per_ms;
    var reaction: Reaction = .{ .target = 23, .video = "ZigTest0001".*, .page = @splat(0), .kind = 1, .count = 10, .interval = 200 };
    // Send 1 starts at 0 ms -> target 200 ms.
    try std.testing.expect(reaction.begin(0));
    reaction.markSendStart(0);
    try std.testing.expect(reaction.acknowledge(true));
    try std.testing.expectEqual(@as(u64, 200 * ms), reaction.due_ns);

    // Send 2 wakes 6 ms late (timer jitter) -> phase stays locked at 400 ms instead of drifting to 406 ms.
    try std.testing.expect(reaction.begin(206 * ms));
    reaction.markSendStart(206 * ms);
    try std.testing.expect(reaction.acknowledge(true));
    try std.testing.expectEqual(@as(u64, 400 * ms), reaction.due_ns);

    // Send 3 wakes 4 ms late -> phase stays locked at 600 ms.
    try std.testing.expect(reaction.begin(404 * ms));
    reaction.markSendStart(404 * ms);
    try std.testing.expect(reaction.acknowledge(true));
    try std.testing.expectEqual(@as(u64, 600 * ms), reaction.due_ns);
    // Average across sends 1..3 is 202 ms (not 205 ms from accumulated drift).
    try std.testing.expectEqual(@as(?u64, 202), reaction.meanStartIntervalMs());

    // Send 4 is delayed by 40 ms (> max_phase_drift of 25 ms, e.g. slow worker) -> re-anchors without burst catch-up.
    try std.testing.expect(reaction.begin(640 * ms));
    reaction.markSendStart(640 * ms);
    try std.testing.expect(reaction.acknowledge(true));
    try std.testing.expectEqual(@as(u64, 840 * ms), reaction.due_ns);
}
