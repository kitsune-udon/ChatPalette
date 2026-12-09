//! Zero-cost-in-Release runtime lock-order enforcement (`OrderedMutex(level)`).
//!
//! Hierarchy contract (verified 1-to-1 against `docs/developer/architecture.md` by `check-arch`):
//! - `level == 0`: independent leaf lock (must never be nested with any other lock on the same thread).
//! - `level in 1..7`: strict ascending hierarchy (may only be acquired while holding strictly lower levels `< level`).
//!
//! In `Debug` and test builds, a thread-local bitmask asserts the lock order on every `lock()`,
//! `unlock()`, `wait()`, and `timedWait()`. In `ReleaseSafe` / `ReleaseFast` / `ReleaseSmall`,
//! `OrderedMutex(level)` compiles down to a bare `std.Thread.Mutex` with zero extra fields or overhead.
const std = @import("std");
const builtin = @import("builtin");

pub const track_lock_order: bool = builtin.is_test or builtin.mode == .Debug;

const ThreadLockState = struct {
    /// Bit `1 << level` is set for each currently held hierarchical lock (`level` in 1..7).
    mask: u8 = 0,
    /// Number of currently held independent leaf locks (`level == 0`).
    leaf: u8 = 0,
};

threadlocal var tls_lock_state: ThreadLockState = .{};

fn validateAcquire(state: ThreadLockState, comptime level: u8) bool {
    if (level == 0) {
        return state.mask == 0 and state.leaf == 0;
    }
    const bit: u8 = @as(u8, 1) << @intCast(level);
    return state.leaf == 0 and state.mask < bit;
}

fn acquireLevel(comptime level: u8) void {
    if (!track_lock_order) return;
    if (!validateAcquire(tls_lock_state, level)) {
        if (level == 0) {
            std.debug.panic(
                "OrderedMutex(0) leaf lock violation: acquired while holding mask=0x{x} leaf={d}",
                .{ tls_lock_state.mask, tls_lock_state.leaf },
            );
        }
        std.debug.panic(
            "OrderedMutex({d}) hierarchy violation: acquired while holding mask=0x{x} leaf={d}",
            .{ level, tls_lock_state.mask, tls_lock_state.leaf },
        );
    }
    if (level == 0) {
        tls_lock_state.leaf += 1;
    } else {
        tls_lock_state.mask |= @as(u8, 1) << @intCast(level);
    }
}

fn releaseLevel(comptime level: u8) void {
    if (!track_lock_order) return;
    if (level == 0) {
        if (tls_lock_state.leaf == 0) {
            std.debug.panic("OrderedMutex(0) unlocked without being held", .{});
        }
        tls_lock_state.leaf -= 1;
        return;
    }
    const bit: u8 = @as(u8, 1) << @intCast(level);
    if ((tls_lock_state.mask & bit) == 0) {
        std.debug.panic("OrderedMutex({d}) unlocked without being held (mask=0x{x})", .{ level, tls_lock_state.mask });
    }
    tls_lock_state.mask &= ~bit;
}

/// Returns a mutex wrapper enforcing lock-acquisition level `level` (`0` = independent leaf, `1..7` = strict ascending order).
pub fn OrderedMutex(comptime level: u8) type {
    comptime {
        if (level > 7) @compileError("OrderedMutex level must be in 0..7");
    }
    return struct {
        const Self = @This();
        pub const lock_level: u8 = level;

        inner: std.Thread.Mutex = .{},

        pub fn lock(self: *Self) void {
            if (track_lock_order) acquireLevel(level);
            self.inner.lock();
        }

        pub fn unlock(self: *Self) void {
            self.inner.unlock();
            if (track_lock_order) releaseLevel(level);
        }

        pub fn wait(self: *Self, cond: *std.Thread.Condition) void {
            if (track_lock_order) releaseLevel(level);
            defer if (track_lock_order) acquireLevel(level);
            cond.wait(&self.inner);
        }

        pub fn timedWait(self: *Self, cond: *std.Thread.Condition, timeout_ns: u64) error{Timeout}!void {
            if (track_lock_order) releaseLevel(level);
            defer if (track_lock_order) acquireLevel(level);
            return cond.timedWait(&self.inner, timeout_ns);
        }
    };
}

test "OrderedMutex has zero struct overhead and validates ascending and leaf lock rules" {
    try std.testing.expectEqual(@sizeOf(std.Thread.Mutex), @sizeOf(OrderedMutex(0)));
    try std.testing.expectEqual(@sizeOf(std.Thread.Mutex), @sizeOf(OrderedMutex(1)));
    try std.testing.expectEqual(@sizeOf(std.Thread.Mutex), @sizeOf(OrderedMutex(7)));

    // Pure rule checks for valid and invalid acquisitions.
    const empty: ThreadLockState = .{};
    try std.testing.expect(validateAcquire(empty, 0));
    try std.testing.expect(validateAcquire(empty, 1));
    try std.testing.expect(validateAcquire(empty, 4));

    const holding_leaf: ThreadLockState = .{ .leaf = 1 };
    try std.testing.expect(!validateAcquire(holding_leaf, 0));
    try std.testing.expect(!validateAcquire(holding_leaf, 1));
    try std.testing.expect(!validateAcquire(holding_leaf, 4));

    const holding_l2: ThreadLockState = .{ .mask = @as(u8, 1) << 2 };
    try std.testing.expect(!validateAcquire(holding_l2, 0));
    try std.testing.expect(!validateAcquire(holding_l2, 1));
    try std.testing.expect(!validateAcquire(holding_l2, 2));
    try std.testing.expect(validateAcquire(holding_l2, 3));
    try std.testing.expect(validateAcquire(holding_l2, 4));

    // Live ascending nesting, leaf acquisition, and timedWait release/reacquire.
    var m1: OrderedMutex(1) = .{};
    var m2: OrderedMutex(2) = .{};
    var m3: OrderedMutex(3) = .{};
    var m4: OrderedMutex(4) = .{};
    var leaf: OrderedMutex(0) = .{};
    var cond: std.Thread.Condition = .{};

    m1.lock();
    {
        defer m1.unlock();
        m2.lock();
        {
            defer m2.unlock();
            m3.lock();
            {
                defer m3.unlock();
                m4.lock();
                defer m4.unlock();
                try std.testing.expectEqual(@as(u8, 0b0001_1110), tls_lock_state.mask);
            }
        }
    }
    try std.testing.expectEqual(@as(u8, 0), tls_lock_state.mask);
    try std.testing.expectEqual(@as(u8, 0), tls_lock_state.leaf);

    leaf.lock();
    try std.testing.expectEqual(@as(u8, 1), tls_lock_state.leaf);
    leaf.unlock();
    try std.testing.expectEqual(@as(u8, 0), tls_lock_state.leaf);

    m2.lock();
    try std.testing.expectError(error.Timeout, m2.timedWait(&cond, 1 * std.time.ns_per_ms));
    try std.testing.expectEqual(@as(u8, 1 << 2), tls_lock_state.mask);
    m2.unlock();
    try std.testing.expectEqual(@as(u8, 0), tls_lock_state.mask);
}
