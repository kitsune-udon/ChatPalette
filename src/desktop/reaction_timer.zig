const std = @import("std");
const win = @import("desktop_win").api;

const create_waitable_timer_high_resolution: win.DWORD = 0x0000_0002;
const timer_access: win.DWORD = win.SYNCHRONIZE | 0x0002; // TIMER_MODIFY_STATE

pub const Timer = struct {
    pub const Kind = enum { preparation, send };

    first_id: win.UINT_PTR,
    next_id: win.UINT_PTR,
    armed: ?Armed = null,
    high_res: win.HANDLE = null,
    high_res_active: bool = false,

    const Armed = struct {
        id: win.UINT_PTR,
        kind: Kind,
    };

    pub fn init(first_id: win.UINT_PTR) Timer {
        return .{ .first_id = first_id, .next_id = first_id };
    }

    pub fn deinit(self: *Timer, window: win.HWND) void {
        self.cancel(window);
        if (self.high_res) |handle| {
            _ = win.CloseHandle(handle);
            self.high_res = null;
        }
    }

    fn ensureHighRes(self: *Timer) win.HANDLE {
        if (self.high_res) |handle| return handle;
        const created = win.CreateWaitableTimerExW(null, null, create_waitable_timer_high_resolution, timer_access) orelse
            win.CreateWaitableTimerExW(null, null, 0, timer_access);
        self.high_res = created;
        return created;
    }

    pub fn arm(self: *Timer, window: win.HWND, kind: Kind, wait_ms: u32) bool {
        return self.armNs(window, kind, @as(u64, wait_ms) * std.time.ns_per_ms);
    }

    pub fn armNs(self: *Timer, window: win.HWND, kind: Kind, wait_ns: u64) bool {
        self.cancel(window);
        // KillTimer does not remove a WM_TIMER that is already queued.
        const id = self.next_id;
        self.next_id = @max(self.first_id, id +% 1);

        var high_res_armed = false;
        if (kind == .send and wait_ns > 0) {
            if (self.ensureHighRes()) |handle| {
                const ticks: i64 = @intCast(@min(@as(u64, std.math.maxInt(i64)), @max(@as(u64, 1), wait_ns / 100)));
                var due: win.LARGE_INTEGER = .{ .QuadPart = -ticks };
                if (win.SetWaitableTimer(handle, &due, 0, null, null, 0) != 0) {
                    high_res_armed = true;
                }
            }
        }

        const wait_ms: u32 = @intCast(@min(@as(u64, std.math.maxInt(u32) / 2), std.math.divCeil(u64, wait_ns, std.time.ns_per_ms) catch unreachable));
        // Keep a backup WM_TIMER armed so modal loops and WM_TIMER-driven tests continue to work;
        // offset it behind the high-resolution waitable timer so it does not preempt precise wakeups.
        const backup_ms: u32 = if (high_res_armed) wait_ms +| 50 else @max(@as(u32, 1), wait_ms);
        if (win.SetTimer(window, id, backup_ms, null) == 0) {
            if (high_res_armed) _ = win.CancelWaitableTimer(self.high_res);
            return false;
        }
        self.high_res_active = high_res_armed;
        self.armed = .{ .id = id, .kind = kind };
        return true;
    }

    pub fn cancel(self: *Timer, window: win.HWND) void {
        if (self.high_res_active) {
            if (self.high_res) |handle| _ = win.CancelWaitableTimer(handle);
            self.high_res_active = false;
        }
        const timer = self.armed orelse return;
        self.armed = null;
        _ = win.KillTimer(window, timer.id);
    }

    pub fn matches(self: Timer, id: win.UINT_PTR) ?Kind {
        const timer = self.armed orelse return null;
        return if (timer.id == id) timer.kind else null;
    }

    pub fn waitHandle(self: Timer) ?win.HANDLE {
        return if (self.high_res_active) self.high_res else null;
    }

    pub fn consumeWaitable(self: *Timer, window: win.HWND) ?Kind {
        if (!self.high_res_active) return null;
        self.high_res_active = false;
        const timer = self.armed orelse return null;
        self.armed = null;
        if (window != null) _ = win.KillTimer(window, timer.id);
        return timer.kind;
    }

    /// Disarms only the signaled waitable timer handle without cancelling the backup `WM_TIMER`.
    pub fn disarmWaitableOnly(self: *Timer) void {
        if (!self.high_res_active) return;
        if (self.high_res) |handle| _ = win.CancelWaitableTimer(handle);
        self.high_res_active = false;
    }
};
