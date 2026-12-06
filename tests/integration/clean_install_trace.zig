const std = @import("std");
const windows = @import("desktop_win");
const files = @import("tool_support").files;
const core = windows.core;
const win = windows.api;
const dbg = @import("test_win_abi.zig");
const allocator = windows.heap;

pub const Owned = struct { handle: win.HANDLE, pid: u32 };
pub const Creation = struct { pid: u32, image: []const u8 };

pub const Trace = struct {
    exe: [:0]const u16,
    command: [:0]u16,
    cwd: [:0]const u16,
    job: win.HANDLE,
    ready: win.HANDLE = null,
    thread: ?std.Thread = null,
    finished: std.atomic.Value(bool) = .init(false),
    first: anyerror!Owned = error.DesktopTraceNotStarted,
    outcome: anyerror!void = error.DesktopTraceNotStarted,
    creations: std.ArrayList(Creation) = .empty,

    pub fn start(self: *Trace) !Owned {
        self.ready = dbg.CreateEventW(null, 1, 0, null) orelse return error.CannotCreateTraceSignal;
        self.thread = try std.Thread.spawn(.{}, Trace.run, .{self});
        if (core.WaitForSingleObject(self.ready, 8000) != core.WAIT_OBJECT_0) {
            _ = core.TerminateJobObject(self.job, 124);
            self.finished.store(true, .release);
            if (self.thread) |thread| thread.join();
            self.thread = null;
            return error.DesktopTraceStartTimedOut;
        }
        return self.first;
    }

    pub fn deinit(self: *Trace) void {
        if (self.thread != null) {
            _ = core.TerminateJobObject(self.job, 124);
            _ = self.finish() catch &.{};
        }
        if (self.first) |launched| {
            _ = core.CloseHandle(launched.handle);
        } else |_| {}
        for (self.creations.items) |created| allocator.free(created.image);
        self.creations.deinit(allocator);
        if (self.ready != null) _ = core.CloseHandle(self.ready);
    }

    pub fn finish(self: *Trace) ![]const Creation {
        self.finished.store(true, .release);
        if (self.thread) |thread| thread.join();
        self.thread = null;
        try self.outcome;
        return self.creations.items;
    }

    fn run(self: *Trace) void {
        self.first = self.launch();
        _ = dbg.SetEvent(self.ready);
        _ = self.first catch |err| {
            self.outcome = err;
            return;
        };
        self.outcome = self.readEvents();
    }

    fn launch(self: *Trace) !Owned {
        var startup = std.mem.zeroes(core.STARTUPINFOW);
        startup.cb = @sizeOf(core.STARTUPINFOW);
        startup.dwFlags = core.STARTF_USESTDHANDLES;
        startup.hStdInput = dbg.GetStdHandle(dbg.STD_INPUT_HANDLE);
        startup.hStdOutput = dbg.GetStdHandle(dbg.STD_OUTPUT_HANDLE);
        startup.hStdError = dbg.GetStdHandle(dbg.STD_ERROR_HANDLE);
        var info: core.PROCESS_INFORMATION = undefined;
        const flags = core.CREATE_NO_WINDOW | core.CREATE_SUSPENDED | dbg.DEBUG_PROCESS;
        if (core.CreateProcessW(self.exe, self.command, null, null, 1, flags, null, self.cwd, &startup, &info) == 0)
            return error.CannotLaunchTracedExecutable;
        defer _ = core.CloseHandle(info.hThread);
        errdefer {
            _ = core.TerminateProcess(info.hProcess, 125);
            _ = core.CloseHandle(info.hProcess);
        }
        if (core.AssignProcessToJobObject(self.job, info.hProcess) == 0 or core.ResumeThread(info.hThread) == std.math.maxInt(u32))
            return error.CannotStartTracedExecutable;
        return .{ .handle = info.hProcess, .pid = info.dwProcessId };
    }

    fn readEvents(self: *Trace) !void {
        var first_error: ?anyerror = null;
        while (true) {
            var event: dbg.DEBUG_EVENT = undefined;
            if (dbg.WaitForDebugEvent(&event, 75) == 0) {
                const failure = win.GetLastError();
                if (failure != dbg.ERROR_SEM_TIMEOUT) return error.CannotReadDesktopDebugEvent;
                if (self.finished.load(.acquire)) break;
                continue;
            }
            const code: win.DWORD = switch (event.dwDebugEventCode) {
                dbg.CREATE_PROCESS_DEBUG_EVENT => result: {
                    self.record(event.dwProcessId, event.u.CreateProcessInfo.hProcess, event.u.CreateProcessInfo.hFile) catch |failure| {
                        if (first_error == null) first_error = failure;
                    };
                    if (event.u.CreateProcessInfo.hFile != null) _ = core.CloseHandle(event.u.CreateProcessInfo.hFile);
                    break :result dbg.DBG_CONTINUE;
                },
                dbg.LOAD_DLL_DEBUG_EVENT => result: {
                    if (event.u.LoadDll.hFile != null) _ = core.CloseHandle(event.u.LoadDll.hFile);
                    break :result dbg.DBG_CONTINUE;
                },
                dbg.EXCEPTION_DEBUG_EVENT => switch (event.u.Exception.ExceptionRecord.ExceptionCode) {
                    dbg.EXCEPTION_BREAKPOINT, dbg.EXCEPTION_SINGLE_STEP => dbg.DBG_CONTINUE,
                    else => dbg.DBG_EXCEPTION_NOT_HANDLED,
                },
                else => dbg.DBG_CONTINUE,
            };
            if (dbg.ContinueDebugEvent(event.dwProcessId, event.dwThreadId, code) == 0)
                return error.CannotContinueTracedProcess;
        }
        if (first_error) |failure| return failure;
    }

    fn record(self: *Trace, pid: u32, process: win.HANDLE, file: win.HANDLE) !void {
        if (self.creations.items.len >= 64) return error.TooManyTracedProcesses;
        const path = if (process) |proc_h|
            if (files.queryProcessImageW(allocator, @ptrCast(proc_h))) |wide_img| blk: {
                defer allocator.free(wide_img);
                break :blk try std.unicode.utf16LeToUtf8Alloc(allocator, wide_img);
            } else |_| try imagePathFromFile(file)
        else
            try imagePathFromFile(file);
        errdefer allocator.free(path);
        try self.creations.append(allocator, .{ .pid = pid, .image = path });
    }

    fn imagePathFromFile(file: win.HANDLE) ![]u8 {
        if (file == null) return error.TracedImagePathUnavailable;
        const buffer = try allocator.alloc(u16, 32768);
        defer allocator.free(buffer);
        const length = dbg.GetFinalPathNameByHandleW(file, buffer.ptr, @intCast(buffer.len), 0);
        if (length == 0 or length >= buffer.len) return error.TracedImagePathUnavailable;
        return std.unicode.utf16LeToUtf8Alloc(allocator, buffer[0..length]);
    }
};
