//! Pure leaf fixed-capacity LRU cache with compact slot reuse, MRU promotion, and predicate pruning.
const std = @import("std");

pub fn FixedLru(comptime T: type, comptime cap: usize) type {
    comptime {
        if (cap == 0) @compileError("FixedLru capacity must be positive");
    }
    return struct {
        const Self = @This();

        items: [cap]T = undefined,
        len: usize = 0,

        pub fn slice(self: *const Self) []const T {
            return self.items[0..self.len];
        }

        pub fn sliceMut(self: *Self) []T {
            return self.items[0..self.len];
        }

        /// Promotes the entry at `index` to the most-recently-used position (`len - 1`).
        pub fn promote(self: *Self, index: usize) *T {
            std.debug.assert(index < self.len);
            if (index + 1 < self.len) {
                const hit = self.items[index];
                std.mem.copyForwards(T, self.items[index .. self.len - 1], self.items[index + 1 .. self.len]);
                self.items[self.len - 1] = hit;
            }
            return &self.items[self.len - 1];
        }

        /// Removes the entry at `index`, invoking `onRemove` before compacting.
        pub fn removeAt(self: *Self, index: usize, ctx: anytype, comptime onRemove: fn (@TypeOf(ctx), *T) void) void {
            std.debug.assert(index < self.len);
            onRemove(ctx, &self.items[index]);
            self.len -= 1;
            if (index < self.len) {
                std.mem.copyForwards(T, self.items[index..self.len], self.items[index + 1 .. self.len + 1]);
            }
        }

        /// Appends a new MRU entry, evicting the LRU entry (index 0) via `onEvict` if full.
        pub fn push(self: *Self, value: T, ctx: anytype, comptime onEvict: fn (@TypeOf(ctx), *T) void) *T {
            if (self.len == cap) {
                self.removeAt(0, ctx, onEvict);
            }
            self.items[self.len] = value;
            self.len += 1;
            return &self.items[self.len - 1];
        }

        /// Removes all entries for which `keep` returns false, calling `onRemove` on each removed entry.
        pub fn prune(
            self: *Self,
            ctx: anytype,
            comptime keep: fn (@TypeOf(ctx), *const T) bool,
            comptime onRemove: fn (@TypeOf(ctx), *T) void,
        ) void {
            var i: usize = 0;
            while (i < self.len) {
                if (!keep(ctx, &self.items[i])) {
                    self.removeAt(i, ctx, onRemove);
                    continue;
                }
                i += 1;
            }
        }

        pub const ScanAction = enum {
            skip,
            hit,
            remove,
            remove_and_stop,
            stop,
        };

        /// Scans from MRU (`len - 1`) to LRU (`0`) so steady-state hits match on the first slot
        /// with zero `memmove` and zero stale-entry checks.
        pub fn scanMru(
            self: *Self,
            ctx: anytype,
            comptime visit: fn (@TypeOf(ctx), *T) ScanAction,
            comptime onRemove: fn (@TypeOf(ctx), *T) void,
        ) ?*T {
            var i = self.len;
            while (i > 0) {
                i -= 1;
                switch (visit(ctx, &self.items[i])) {
                    .hit => return self.promote(i),
                    .remove => self.removeAt(i, ctx, onRemove),
                    .remove_and_stop => {
                        self.removeAt(i, ctx, onRemove);
                        return null;
                    },
                    .stop => return null,
                    .skip => {},
                }
            }
            return null;
        }

        /// Clears all active entries, calling `onRemove` on each.
        pub fn clear(self: *Self, ctx: anytype, comptime onRemove: fn (@TypeOf(ctx), *T) void) void {
            for (self.items[0..self.len]) |*item| onRemove(ctx, item);
            self.len = 0;
        }
    };
}

test "FixedLru maintains LRU order, reuses removed slots, and prunes dead entries" {
    const t = std.testing;
    const Entry = struct { id: usize, alive: bool = true };
    const Hooks = struct {
        evicted: [8]usize = undefined,
        count: usize = 0,
        fn onRemove(self: *@This(), entry: *Entry) void {
            self.evicted[self.count] = entry.id;
            self.count += 1;
        }
        fn isAlive(_: *@This(), entry: *const Entry) bool {
            return entry.alive;
        }
    };

    var lru: FixedLru(Entry, 3) = .{};
    var hooks: Hooks = .{};
    _ = lru.push(.{ .id = 1 }, &hooks, Hooks.onRemove);
    _ = lru.push(.{ .id = 2 }, &hooks, Hooks.onRemove);
    _ = lru.push(.{ .id = 3 }, &hooks, Hooks.onRemove);
    try t.expectEqual(@as(usize, 0), hooks.count);

    // Promote 1 to MRU -> order becomes [2, 3, 1].
    try t.expectEqual(@as(usize, 1), lru.promote(0).id);
    try t.expectEqual(@as(usize, 2), lru.slice()[0].id);
    try t.expectEqual(@as(usize, 3), lru.slice()[1].id);
    try t.expectEqual(@as(usize, 1), lru.slice()[2].id);

    // Pushing 4 evicts LRU (2) -> order becomes [3, 1, 4].
    _ = lru.push(.{ .id = 4 }, &hooks, Hooks.onRemove);
    try t.expectEqual(@as(usize, 1), hooks.count);
    try t.expectEqual(@as(usize, 2), hooks.evicted[0]);
    try t.expectEqual(@as(usize, 3), lru.slice()[0].id);

    // Mark 1 dead and prune -> order becomes [3, 4], freeing a slot for 5 without eviction.
    lru.sliceMut()[1].alive = false;
    lru.prune(&hooks, Hooks.isAlive, Hooks.onRemove);
    try t.expectEqual(@as(usize, 2), lru.len);
    try t.expectEqual(@as(usize, 1), hooks.evicted[1]);

    _ = lru.push(.{ .id = 5 }, &hooks, Hooks.onRemove);
    try t.expectEqual(@as(usize, 3), lru.len);
    try t.expectEqual(@as(usize, 2), hooks.count);
    try t.expectEqual(@as(usize, 5), lru.slice()[2].id);

    lru.clear(&hooks, Hooks.onRemove);
    try t.expectEqual(@as(usize, 0), lru.len);
    try t.expectEqual(@as(usize, 5), hooks.count);
}

test "FixedLru.scanMru visits MRU first with 1 check on hot hit and stops immediately on remove_and_stop" {
    const t = std.testing;
    const Entry = struct { id: usize };
    const ScanCtx = struct {
        target: usize,
        stop_on_match: bool = false,
        visits: usize = 0,
        removed: usize = 0,
        fn visit(self: *@This(), entry: *Entry) FixedLru(Entry, 4).ScanAction {
            self.visits += 1;
            if (entry.id == self.target) return if (self.stop_on_match) .remove_and_stop else .hit;
            return .skip;
        }
        fn onRemove(self: *@This(), _: *Entry) void {
            self.removed += 1;
        }
    };
    var lru: FixedLru(Entry, 4) = .{};
    const noop = struct {
        fn call(_: void, _: *Entry) void {}
    }.call;
    _ = lru.push(.{ .id = 10 }, {}, noop);
    _ = lru.push(.{ .id = 20 }, {}, noop);
    _ = lru.push(.{ .id = 30 }, {}, noop);

    var hot: ScanCtx = .{ .target = 30 };
    try t.expectEqual(@as(usize, 30), lru.scanMru(&hot, ScanCtx.visit, ScanCtx.onRemove).?.id);
    try t.expectEqual(@as(usize, 1), hot.visits);

    var stop: ScanCtx = .{ .target = 20, .stop_on_match = true };
    try t.expect(lru.scanMru(&stop, ScanCtx.visit, ScanCtx.onRemove) == null);
    try t.expectEqual(@as(usize, 2), stop.visits); // Visited 30, then 20, stopped before 10.
    try t.expectEqual(@as(usize, 1), stop.removed);
    try t.expectEqual(@as(usize, 2), lru.len);
}
