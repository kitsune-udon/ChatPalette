//! Pure leaf Worker wait budget supporting monotonic deadlines and immediate cancellation wakeups.
const std = @import("std");
const spec_constants = @import("spec_constants");
const resolve_deadline = @import("resolve_deadline");
const input_channel = @import("input_channel");
const win = @import("win_abi_core");

pub const default_cold_document_wait_ms: u64 = spec_constants.cold_document_wait_ms;
pub const default_cold_document_poll_ms: u64 = spec_constants.cold_document_poll_ms;

pub const WaitBudget = struct {
    resolve_deadline: ?u64 = null,
    permit: ?*const input_channel.Authorization = null,
    max_wait_ms: u64 = default_cold_document_wait_ms,
    poll_ms: u64 = default_cold_document_poll_ms,
    timer: ?std.time.Timer = null,

    pub const SleepStatus = enum { continued, timed_out, cancelled };

    pub fn start(self: *WaitBudget) !void {
        self.timer = try std.time.Timer.start();
    }

    pub fn checkBeforeStep(self: *const WaitBudget) SleepStatus {
        if (self.permit) |auth| {
            if (!auth.live()) return .cancelled;
        }
        if (self.resolve_deadline) |deadline| {
            if (resolve_deadline.now() >= deadline) return .timed_out;
        }
        return .continued;
    }

    pub fn sleepNext(self: *WaitBudget) SleepStatus {
        if (self.permit) |auth| {
            if (!auth.live()) return .cancelled;
        }
        if (self.max_wait_ms == 0) return .timed_out;
        if (self.timer == null) {
            self.timer = std.time.Timer.start() catch return .timed_out;
        }
        const elapsed_ns = self.timer.?.read();
        const limit_ns = self.max_wait_ms *| std.time.ns_per_ms;
        if (elapsed_ns >= limit_ns) return .timed_out;
        var remaining_ms = std.math.divCeil(u64, limit_ns - elapsed_ns, std.time.ns_per_ms) catch 1;
        if (self.resolve_deadline) |deadline| {
            const now = resolve_deadline.now();
            if (now >= deadline) return .timed_out;
            remaining_ms = @min(remaining_ms, deadline - now);
        }
        if (remaining_ms == 0) return .timed_out;
        const step_ms = @max(@as(u64, 1), @min(self.poll_ms, remaining_ms));
        if (self.permit) |auth| {
            const wait_ms: win.DWORD = @intCast(@min(step_ms, @as(u64, std.math.maxInt(win.DWORD) - 1)));
            const wait_res = win.WaitForSingleObject(auth.cancellation, wait_ms);
            if (wait_res == win.WAIT_OBJECT_0 or wait_res == win.WAIT_FAILED or !auth.live()) return .cancelled;
            return .continued;
        }
        std.Thread.sleep(step_ms *| std.time.ns_per_ms);
        return .continued;
    }
};

test "WaitBudget enforces zero wait, resolve_deadline expiry, lazy timer start, and immediate cancellation" {
    const t = std.testing;
    // Zero wait expires immediately without sleeping.
    var zero_budget: WaitBudget = .{ .max_wait_ms = 0, .poll_ms = 1 };
    try zero_budget.start();
    try t.expectEqual(WaitBudget.SleepStatus.timed_out, zero_budget.sleepNext());

    // Unstarted WaitBudget lazily initializes its timer instead of looping forever.
    var lazy_budget: WaitBudget = .{ .max_wait_ms = 8, .poll_ms = 3 };
    var lazy_ticks: usize = 0;
    while (lazy_budget.sleepNext() == .continued) {
        lazy_ticks += 1;
        if (lazy_ticks > 20) break;
    }
    try t.expect(lazy_budget.timer != null);
    try t.expect(lazy_ticks >= 1 and lazy_ticks <= 20);

    // Already-expired resolve_deadline stops waiting immediately.
    var expired_budget: WaitBudget = .{
        .resolve_deadline = resolve_deadline.now(),
        .max_wait_ms = 500,
        .poll_ms = 25,
    };
    try expired_budget.start();
    try t.expectEqual(WaitBudget.SleepStatus.timed_out, expired_budget.checkBeforeStep());
    try t.expectEqual(WaitBudget.SleepStatus.timed_out, expired_budget.sleepNext());

    // Short wait continues at least once and then expires within budget.
    var short_budget: WaitBudget = .{ .max_wait_ms = 12, .poll_ms = 4 };
    try short_budget.start();
    var ticks: usize = 0;
    while (short_budget.sleepNext() == .continued) {
        ticks += 1;
        if (ticks > 20) break;
    }
    try t.expect(ticks >= 1 and ticks <= 20);

    // Signalled cancellation wakes immediately and reports .cancelled, even with huge poll_ms.
    var cancel = try input_channel.Cancellation.create();
    defer cancel.close();
    cancel.cancel();
    var auth: input_channel.Authorization = .{ .cancellation = cancel.handle, .pipe = null };
    var cancel_budget: WaitBudget = .{ .permit = &auth, .max_wait_ms = std.math.maxInt(u64), .poll_ms = std.math.maxInt(u64) };
    try cancel_budget.start();
    try t.expectEqual(WaitBudget.SleepStatus.cancelled, cancel_budget.checkBeforeStep());
    try t.expectEqual(WaitBudget.SleepStatus.cancelled, cancel_budget.sleepNext());
}
