//! Consolidated Win32 extern declarations and version queries shared across `tools/` modules.
//! Shared kernel32/user32/job-object declarations are re-exported from `win_abi_core`.
const win = std.os.windows;
const std = @import("std");
const core = @import("win_abi_core");

pub const JOBOBJECT_BASIC_ACCOUNTING_INFORMATION = core.JOBOBJECT_BASIC_ACCOUNTING_INFORMATION;
pub const JOBOBJECT_EXTENDED_LIMIT_INFORMATION = core.JOBOBJECT_EXTENDED_LIMIT_INFORMATION;
pub const JobObjectBasicAccountingInformation = core.JobObjectBasicAccountingInformation;
pub const JobObjectExtendedLimitInformation = core.JobObjectExtendedLimitInformation;
pub const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = core.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;

pub extern "user32" fn EnumWindows(*const fn (?win.HANDLE, isize) callconv(.winapi) win.BOOL, isize) callconv(.winapi) win.BOOL;
pub const IsWindowVisible = core.IsWindowVisible;
pub const GetWindowThreadProcessId = core.GetWindowThreadProcessId;

pub extern "version" fn GetFileVersionInfoSizeW(win.LPCWSTR, *u32) callconv(.winapi) u32;
pub extern "version" fn GetFileVersionInfoW(win.LPCWSTR, u32, u32, *anyopaque) callconv(.winapi) win.BOOL;
pub extern "version" fn VerQueryValueW(*const anyopaque, win.LPCWSTR, *?*anyopaque, *u32) callconv(.winapi) win.BOOL;

pub const CreateMutexW = core.CreateMutexW;
pub extern "kernel32" fn MoveFileExW([*:0]const u16, [*:0]const u16, win.DWORD) callconv(.winapi) win.BOOL;
pub const QueryFullProcessImageNameW = core.QueryFullProcessImageNameW;

pub const CreateJobObjectW = core.CreateJobObjectW;
pub const SetInformationJobObject = core.SetInformationJobObject;
pub const QueryInformationJobObject = core.QueryInformationJobObject;
pub const AssignProcessToJobObject = core.AssignProcessToJobObject;
pub const TerminateJobObject = core.TerminateJobObject;
pub const ResumeThread = core.ResumeThread;

pub const FixedFileInfo = extern struct {
    signature: u32,
    structure_version: u32,
    file_version_msb: u32,
    file_version_lsb: u32,
};

comptime {
    if (@sizeOf(FixedFileInfo) != 16) @compileError("FixedFileInfo ABI size mismatch");
    if (@offsetOf(FixedFileInfo, "signature") != 0 or
        @offsetOf(FixedFileInfo, "structure_version") != 4 or
        @offsetOf(FixedFileInfo, "file_version_msb") != 8 or
        @offsetOf(FixedFileInfo, "file_version_lsb") != 12)
        @compileError("FixedFileInfo ABI offset mismatch");
}

pub fn executableVersion(alloc: std.mem.Allocator, path: []const u8) ![]const u8 {
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(alloc, path);
    defer alloc.free(wide);
    return versionFromPath(alloc, wide);
}

pub fn versionFromPath(alloc: std.mem.Allocator, path: win.LPCWSTR) ![]const u8 {
    var unused: u32 = 0;
    const needed = GetFileVersionInfoSizeW(path, &unused);
    if (needed == 0 or needed > 1024 * 1024) return error.BrowserVersionUnavailable;
    const data = try alloc.alloc(u8, needed);
    defer alloc.free(data);
    if (GetFileVersionInfoW(path, 0, needed, data.ptr) == 0) return error.BrowserVersionUnavailable;
    var raw: ?*anyopaque = null;
    var size: u32 = 0;
    if (VerQueryValueW(data.ptr, std.unicode.utf8ToUtf16LeStringLiteral("\\"), &raw, &size) == 0 or
        size < @sizeOf(FixedFileInfo)) return error.BrowserVersionUnavailable;
    const value: *align(1) const FixedFileInfo = @ptrCast(raw orelse return error.BrowserVersionUnavailable);
    if (value.signature != 0xfeef04bd) return error.BrowserVersionUnavailable;
    return std.fmt.allocPrint(alloc, "{d}.{d}.{d}.{d}", .{
        value.file_version_msb >> 16,
        value.file_version_msb & 0xffff,
        value.file_version_lsb >> 16,
        value.file_version_lsb & 0xffff,
    });
}

test "win32 FixedFileInfo layout and executableVersion handle valid system DLL and missing files" {
    const t = std.testing;
    try t.expectEqual(@as(usize, 16), @sizeOf(FixedFileInfo));
    try t.expectError(error.BrowserVersionUnavailable, executableVersion(t.allocator, "C:\\nonexistent_chatpalette_probe_0000.exe"));
    const ver = try executableVersion(t.allocator, "C:\\Windows\\System32\\kernel32.dll");
    defer t.allocator.free(ver);
    var dot_count: usize = 0;
    for (ver) |ch| {
        if (ch == '.') dot_count += 1;
    }
    try t.expectEqual(@as(usize, 3), dot_count);
}
