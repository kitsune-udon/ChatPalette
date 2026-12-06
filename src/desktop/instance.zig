const std = @import("std");
const ui_contract = @import("ui_contract");
const windows = @import("desktop_win");
const core = windows.core;
const win = windows.api;

pub const class_name = ui_contract.instance_class;
pub const recall = ui_contract.wm_instance_recall;
pub const present = ui_contract.wm_instance_present;
pub const Request = enum(usize) { quiet, reveal };
const session_name = windows.wide("Local\\ChatPalette.Desktop");

pub const Instance = struct {
    directory: win.HANDLE,
    session: win.HANDLE,
    window_name: [77:0]u16,

    pub fn acquire(directory: []const u8, request: ?Request) !?Instance {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(directory, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        var name: [77:0]u16 = @splat(0);
        const prefix = windows.wide("ChatPalette.");
        @memcpy(name[0..prefix.len], prefix);
        for (hex, name[prefix.len .. prefix.len + hex.len]) |ch, *unit| unit.* = ch;
        const local = try tryLock(&name) orelse {
            try requestExisting(&name, request orelse return error.InstanceAlreadyRunning);
            return null;
        };
        errdefer unlock(local);
        const session = try tryLock(session_name) orelse return error.OtherInstanceAlreadyRunning;
        return .{ .directory = local, .session = session, .window_name = name };
    }

    pub fn release(self: Instance) void {
        unlock(self.session);
        unlock(self.directory);
    }
};

fn tryLock(name: [:0]const u16) !?win.HANDLE {
    const mutex = core.CreateMutexW(null, 0, name) orelse return error.CreateInstanceMutex;
    switch (core.WaitForSingleObject(mutex, 0)) {
        core.WAIT_OBJECT_0, core.WAIT_ABANDONED => return mutex,
        else => |state| {
            _ = core.CloseHandle(mutex);
            if (state == core.WAIT_TIMEOUT) return null;
            return error.WaitForInstanceMutex;
        },
    }
}

fn unlock(mutex: win.HANDLE) void {
    _ = core.ReleaseMutex(mutex);
    _ = core.CloseHandle(mutex);
}

fn requestExisting(name: [:0]const u16, request: Request) !void {
    const started = win.GetTickCount64();
    while (win.GetTickCount64() - started < 3000) {
        if (core.FindWindowW(class_name, name)) |window| {
            if (request == .reveal) {
                var pid: win.DWORD = 0;
                if (win.GetWindowThreadProcessId(window, &pid) != 0) windows.allowProcessForeground(pid);
            }
            var response: win.DWORD_PTR = 0;
            if (win.SendMessageTimeoutW(window, recall, @intFromEnum(request), 0, win.SMTO_ABORTIFHUNG | win.SMTO_BLOCK, 300, &response) != 0 and response == 1)
                return;
        }
        std.Thread.sleep(25 * std.time.ns_per_ms);
    }
    return error.InstanceNotResponding;
}

pub fn restart(allocator: std.mem.Allocator, executable: [:0]const u16) !void {
    const wide = try allocator.allocSentinel(u16, executable.len + 2, 0);
    defer allocator.free(wide);
    wide[0] = '"';
    @memcpy(wide[1 .. 1 + executable.len], executable);
    wide[1 + executable.len] = '"';
    var startup = std.mem.zeroes(core.STARTUPINFOW);
    startup.cb = @sizeOf(core.STARTUPINFOW);
    var child: core.PROCESS_INFORMATION = undefined;
    if (core.CreateProcessW(executable, wide, null, null, 0, 0, null, null, &startup, &child) == 0) return error.RestartApplication;
    _ = core.CloseHandle(child.hThread);
    _ = core.CloseHandle(child.hProcess);
}
