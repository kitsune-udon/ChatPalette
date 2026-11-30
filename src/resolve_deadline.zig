const std = @import("std");
const spec_constants = @import("spec_constants");
const win_abi_core = @import("win_abi_core");

pub const total_ms = spec_constants.worker_default_deadline_ms;
pub const reply_reserve_ms = spec_constants.resolve_reply_reserve_ms;

/// Both processes use the Windows uptime clock, including time spent in transit.
pub fn now() u64 {
    return win_abi_core.GetTickCount64();
}

pub fn remaining(deadline: u64, current: u64) u64 {
    return deadline -| current;
}

pub fn check(deadline: u64) error{ResolveDeadlineExceeded}!void {
    if (remaining(deadline, now()) == 0) return error.ResolveDeadlineExceeded;
}

test "resolution shares one budget across startup, worker work and reply" {
    const started = 100;
    const hard_deadline = started + total_ms;
    const work_deadline = hard_deadline - reply_reserve_ms;
    try std.testing.expectEqual(@as(u64, 4250), remaining(work_deadline, started + 3000));
    try std.testing.expectEqual(@as(u64, 1), remaining(work_deadline, work_deadline - 1));
    try std.testing.expectEqual(@as(u64, 0), remaining(work_deadline, work_deadline));
    try std.testing.expectEqual(@as(u64, reply_reserve_ms), remaining(hard_deadline, work_deadline));
    try std.testing.expectEqual(@as(u64, 0), remaining(hard_deadline, hard_deadline + 1));
}
