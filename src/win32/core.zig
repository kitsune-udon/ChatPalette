//! Shared pure-Zig Win64 core OS ABI declarations (zero `@cImport`).
//! Leaf module imported by `worker`, `desktop_win`, `tools`, and `tests/integration`.
//! Domain-specific ABI slices (`http`, `ui`, `uia`, `tools`) are lazily exposed as sub-namespaces
//! so only modules that reference a slice compile and link its DLLs.
//! All Win64 struct sizes and critical field offsets are verified at comptime against MinGW x86_64-windows-gnu.
const std = @import("std");

pub const http = @import("http.zig");
pub const ui = @import("ui.zig");
pub const uia = @import("uia.zig");
pub const tools = @import("tools.zig");
pub const sync = @import("sync.zig");

// ── Primitive Win32 scalar & type-safe opaque handle types ───────────────────
pub const BOOL = c_int;
pub const BYTE = u8;
pub const WORD = u16;
pub const DWORD = u32;
pub const ULONG = u32;
pub const UINT = u32;
pub const LONG = i32;
pub const SHORT = i16;
pub const USHORT = u16;
pub const WCHAR = u16;
pub const ATOM = u16;
pub const COLORREF = u32;
pub const HRESULT = i32;
pub const WPARAM = usize;
pub const LPARAM = isize;
pub const LRESULT = isize;
pub const UINT_PTR = usize;
pub const DWORD_PTR = usize;
pub const ULONG_PTR = usize;
pub const LONG_PTR = isize;
pub const SIZE_T = usize;
pub const LONGLONG = i64;
pub const ULONGLONG = u64;

pub const TRUE: BOOL = 1;
pub const FALSE: BOOL = 0;

pub const HANDLE = ?*anyopaque;
pub const HWND = ?*opaque {};
pub const HINSTANCE = ?*opaque {};
pub const HMODULE = HINSTANCE;
pub const LPCWSTR = ?[*:0]const u16;
pub const LPWSTR = ?[*:0]u16;
pub const LPCSTR = ?[*:0]const u8;
pub const LPVOID = ?*anyopaque;
pub const LPCVOID = ?*const anyopaque;
pub const FARPROC = *const fn () callconv(.winapi) isize;

pub const INVALID_HANDLE_VALUE: HANDLE = @ptrFromInt(std.math.maxInt(usize));
pub const INFINITE: DWORD = 0xFFFF_FFFF;

// ── Wait, error, file, pipe, process, and job constants ──────────────────────
pub const WAIT_OBJECT_0: DWORD = 0x0000_0000;
pub const WAIT_ABANDONED: DWORD = 0x0000_0080;
pub const WAIT_TIMEOUT: DWORD = 0x0000_0102;
pub const WAIT_FAILED: DWORD = 0xFFFF_FFFF;

pub const ERROR_FILE_NOT_FOUND: DWORD = 2;
pub const ERROR_PATH_NOT_FOUND: DWORD = 3;
pub const ERROR_ACCESS_DENIED: DWORD = 5;
pub const ERROR_SHARING_VIOLATION: DWORD = 32;
pub const ERROR_LOCK_VIOLATION: DWORD = 33;
pub const ERROR_FILE_EXISTS: DWORD = 80;
pub const ERROR_DISK_FULL: DWORD = 112;
pub const ERROR_INSUFFICIENT_BUFFER: DWORD = 122;
pub const ERROR_ALREADY_EXISTS: DWORD = 183;

pub const GENERIC_READ: DWORD = 0x8000_0000;
pub const GENERIC_WRITE: DWORD = 0x4000_0000;
pub const FILE_SHARE_READ: DWORD = 0x0000_0001;
pub const FILE_SHARE_WRITE: DWORD = 0x0000_0002;
pub const FILE_SHARE_DELETE: DWORD = 0x0000_0004;
pub const CREATE_NEW: DWORD = 1;
pub const CREATE_ALWAYS: DWORD = 2;
pub const OPEN_EXISTING: DWORD = 3;
pub const OPEN_ALWAYS: DWORD = 4;
pub const FILE_ATTRIBUTE_NORMAL: DWORD = 0x0000_0080;
pub const FILE_ATTRIBUTE_TEMPORARY: DWORD = 0x0000_0100;
pub const FILE_FLAG_DELETE_ON_CLOSE: DWORD = 0x0400_0000;
pub const LOCKFILE_FAIL_IMMEDIATELY: DWORD = 0x0000_0001;
pub const LOCKFILE_EXCLUSIVE_LOCK: DWORD = 0x0000_0002;
pub const MOVEFILE_REPLACE_EXISTING: DWORD = 0x0000_0001;
pub const MOVEFILE_WRITE_THROUGH: DWORD = 0x0000_0008;

pub const SYNCHRONIZE: DWORD = 0x0010_0000;

pub const PROCESS_QUERY_LIMITED_INFORMATION: DWORD = 0x1000;
pub const CREATE_SUSPENDED: DWORD = 0x0000_0004;
pub const CREATE_NO_WINDOW: DWORD = 0x0800_0000;
pub const STARTF_USESTDHANDLES: DWORD = 0x0000_0100;
pub const LOAD_LIBRARY_SEARCH_SYSTEM32: DWORD = 0x0000_0800;

pub const JobObjectBasicAccountingInformation: c_int = 1;
pub const JobObjectExtendedLimitInformation: c_int = 9;
pub const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: DWORD = 0x2000;

// ── Keyboard & SendInput constants ───────────────────────────────────────────
pub const INPUT_KEYBOARD: DWORD = 1;
pub const KEYEVENTF_EXTENDEDKEY: DWORD = 0x0001;
pub const KEYEVENTF_KEYUP: DWORD = 0x0002;
pub const KEYEVENTF_UNICODE: DWORD = 0x0004;

pub const VK_BACK: u16 = 0x08;
pub const VK_RETURN: u16 = 0x0D;
pub const VK_SHIFT: u16 = 0x10;
pub const VK_CONTROL: u16 = 0x11;
pub const VK_MENU: u16 = 0x12;
pub const VK_IME_OFF: u16 = 0x1A;
pub const VK_LWIN: u16 = 0x5B;
pub const VK_RWIN: u16 = 0x5C;
pub const VK_LSHIFT: u16 = 0xA0;
pub const VK_RSHIFT: u16 = 0xA1;
pub const VK_LCONTROL: u16 = 0xA2;
pub const VK_RCONTROL: u16 = 0xA3;
pub const VK_LMENU: u16 = 0xA4;
pub const VK_RMENU: u16 = 0xA5;

// ── Common HRESULT & COM init constants ──────────────────────────────────────
pub const S_OK: HRESULT = 0;
pub const E_NOTIMPL: HRESULT = @bitCast(@as(u32, 0x8000_4001));
pub const E_NOINTERFACE: HRESULT = @bitCast(@as(u32, 0x8000_4002));
pub const E_FAIL: HRESULT = @bitCast(@as(u32, 0x8000_4005));
pub const E_ACCESSDENIED: HRESULT = @bitCast(@as(u32, 0x8007_0005));
pub const E_INVALIDARG: HRESULT = @bitCast(@as(u32, 0x8007_0057));
pub const E_OUTOFMEMORY: HRESULT = @bitCast(@as(u32, 0x8007_000E));
pub const RPC_E_DISCONNECTED: HRESULT = @bitCast(@as(u32, 0x8001_0108));
pub const COINIT_MULTITHREADED: DWORD = 0x0;
pub const COINIT_APARTMENTTHREADED: DWORD = 0x2;
pub const CLSCTX_INPROC_SERVER: DWORD = 0x1;

// ── Core Win64 structs ───────────────────────────────────────────────────────
pub const GUID = extern struct {
    Data1: u32,
    Data2: u16,
    Data3: u16,
    Data4: [8]u8,
};

pub const IID = GUID;
pub const CLSID = GUID;

pub const POINT = extern struct {
    x: LONG = 0,
    y: LONG = 0,
};

pub const RECT = extern struct {
    left: LONG = 0,
    top: LONG = 0,
    right: LONG = 0,
    bottom: LONG = 0,
};

pub const LARGE_INTEGER = extern union {
    QuadPart: LONGLONG,
    u: extern struct {
        LowPart: DWORD,
        HighPart: LONG,
    },
};

pub const SECURITY_ATTRIBUTES = extern struct {
    nLength: DWORD = @sizeOf(SECURITY_ATTRIBUTES),
    lpSecurityDescriptor: LPVOID = null,
    bInheritHandle: BOOL = 0,
};

pub const OVERLAPPED = extern struct {
    Internal: ULONG_PTR = 0,
    InternalHigh: ULONG_PTR = 0,
    u: extern union {
        s: extern struct {
            Offset: DWORD = 0,
            OffsetHigh: DWORD = 0,
        },
        Pointer: LPVOID,
    } = .{ .s = .{} },
    hEvent: HANDLE = null,
};

pub const STARTUPINFOW = extern struct {
    cb: DWORD = @sizeOf(STARTUPINFOW),
    lpReserved: LPWSTR = null,
    lpDesktop: LPWSTR = null,
    lpTitle: LPWSTR = null,
    dwX: DWORD = 0,
    dwY: DWORD = 0,
    dwXSize: DWORD = 0,
    dwYSize: DWORD = 0,
    dwXCountChars: DWORD = 0,
    dwYCountChars: DWORD = 0,
    dwFillAttribute: DWORD = 0,
    dwFlags: DWORD = 0,
    wShowWindow: WORD = 0,
    cbReserved2: WORD = 0,
    lpReserved2: ?*BYTE = null,
    hStdInput: HANDLE = null,
    hStdOutput: HANDLE = null,
    hStdError: HANDLE = null,
};

pub const PROCESS_INFORMATION = extern struct {
    hProcess: HANDLE = null,
    hThread: HANDLE = null,
    dwProcessId: DWORD = 0,
    dwThreadId: DWORD = 0,
};

pub const JOBOBJECT_BASIC_ACCOUNTING_INFORMATION = extern struct {
    TotalUserTime: LARGE_INTEGER = .{ .QuadPart = 0 },
    TotalKernelTime: LARGE_INTEGER = .{ .QuadPart = 0 },
    ThisPeriodTotalUserTime: LARGE_INTEGER = .{ .QuadPart = 0 },
    ThisPeriodTotalKernelTime: LARGE_INTEGER = .{ .QuadPart = 0 },
    TotalPageFaultCount: DWORD = 0,
    TotalProcesses: DWORD = 0,
    ActiveProcesses: DWORD = 0,
    TotalTerminatedProcesses: DWORD = 0,
};

pub const JOBOBJECT_BASIC_LIMIT_INFORMATION = extern struct {
    PerProcessUserTimeLimit: LARGE_INTEGER = .{ .QuadPart = 0 },
    PerJobUserTimeLimit: LARGE_INTEGER = .{ .QuadPart = 0 },
    LimitFlags: DWORD = 0,
    MinimumWorkingSetSize: SIZE_T = 0,
    MaximumWorkingSetSize: SIZE_T = 0,
    ActiveProcessLimit: DWORD = 0,
    Affinity: ULONG_PTR = 0,
    PriorityClass: DWORD = 0,
    SchedulingClass: DWORD = 0,
};

pub const IO_COUNTERS = extern struct {
    ReadOperationCount: ULONGLONG = 0,
    WriteOperationCount: ULONGLONG = 0,
    OtherOperationCount: ULONGLONG = 0,
    ReadTransferCount: ULONGLONG = 0,
    WriteTransferCount: ULONGLONG = 0,
    OtherTransferCount: ULONGLONG = 0,
};

pub const JOBOBJECT_EXTENDED_LIMIT_INFORMATION = extern struct {
    BasicLimitInformation: JOBOBJECT_BASIC_LIMIT_INFORMATION = .{},
    IoInfo: IO_COUNTERS = .{},
    ProcessMemoryLimit: SIZE_T = 0,
    JobMemoryLimit: SIZE_T = 0,
    PeakProcessMemoryUsed: SIZE_T = 0,
    PeakJobMemoryUsed: SIZE_T = 0,
};

pub const MOUSEINPUT = extern struct {
    dx: LONG = 0,
    dy: LONG = 0,
    mouseData: DWORD = 0,
    dwFlags: DWORD = 0,
    time: DWORD = 0,
    dwExtraInfo: ULONG_PTR = 0,
};

pub const KEYBDINPUT = extern struct {
    wVk: WORD = 0,
    wScan: WORD = 0,
    dwFlags: DWORD = 0,
    time: DWORD = 0,
    dwExtraInfo: ULONG_PTR = 0,
};

pub const HARDWAREINPUT = extern struct {
    uMsg: DWORD = 0,
    wParamL: WORD = 0,
    wParamH: WORD = 0,
};

pub const INPUT = extern struct {
    type: DWORD = 0,
    u: extern union {
        mi: MOUSEINPUT,
        ki: KEYBDINPUT,
        hi: HARDWAREINPUT,
    } = .{ .mi = .{} },
};

comptime {
    std.debug.assert(@sizeOf(GUID) == 16);
    std.debug.assert(@sizeOf(POINT) == 8);
    std.debug.assert(@sizeOf(RECT) == 16);
    std.debug.assert(@sizeOf(LARGE_INTEGER) == 8);
    std.debug.assert(@sizeOf(SECURITY_ATTRIBUTES) == 24 and @offsetOf(SECURITY_ATTRIBUTES, "bInheritHandle") == 16);
    std.debug.assert(@sizeOf(OVERLAPPED) == 32 and @offsetOf(OVERLAPPED, "hEvent") == 24);
    std.debug.assert(@sizeOf(STARTUPINFOW) == 104 and @offsetOf(STARTUPINFOW, "dwFlags") == 60 and @offsetOf(STARTUPINFOW, "hStdInput") == 80 and @offsetOf(STARTUPINFOW, "hStdError") == 96);
    std.debug.assert(@sizeOf(PROCESS_INFORMATION) == 24 and @offsetOf(PROCESS_INFORMATION, "dwProcessId") == 16);
    std.debug.assert(@sizeOf(JOBOBJECT_BASIC_ACCOUNTING_INFORMATION) == 48 and @offsetOf(JOBOBJECT_BASIC_ACCOUNTING_INFORMATION, "TotalProcesses") == 36 and @offsetOf(JOBOBJECT_BASIC_ACCOUNTING_INFORMATION, "ActiveProcesses") == 40);
    std.debug.assert(@sizeOf(JOBOBJECT_BASIC_LIMIT_INFORMATION) == 64 and @offsetOf(JOBOBJECT_BASIC_LIMIT_INFORMATION, "LimitFlags") == 16);
    std.debug.assert(@sizeOf(IO_COUNTERS) == 48);
    std.debug.assert(@sizeOf(JOBOBJECT_EXTENDED_LIMIT_INFORMATION) == 144);
    std.debug.assert(@sizeOf(INPUT) == 40 and @offsetOf(INPUT, "u") == 8 and @sizeOf(KEYBDINPUT) == 24);
}

// ── Core kernel32 externs ────────────────────────────────────────────────────
pub extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;
pub extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
pub extern "kernel32" fn Sleep(dwMilliseconds: DWORD) callconv(.winapi) void;
pub extern "kernel32" fn WaitForSingleObject(hHandle: HANDLE, dwMilliseconds: DWORD) callconv(.winapi) DWORD;
pub extern "kernel32" fn CreateMutexW(lpMutexAttributes: ?*SECURITY_ATTRIBUTES, bInitialOwner: BOOL, lpName: LPCWSTR) callconv(.winapi) HANDLE;
pub extern "kernel32" fn ReleaseMutex(hMutex: HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn CreateFileW(lpFileName: LPCWSTR, dwDesiredAccess: DWORD, dwShareMode: DWORD, lpSecurityAttributes: ?*SECURITY_ATTRIBUTES, dwCreationDisposition: DWORD, dwFlagsAndAttributes: DWORD, hTemplateFile: HANDLE) callconv(.winapi) HANDLE;
pub extern "kernel32" fn LockFileEx(hFile: HANDLE, dwFlags: DWORD, dwReserved: DWORD, nNumberOfBytesToLockLow: DWORD, nNumberOfBytesToLockHigh: DWORD, lpOverlapped: *OVERLAPPED) callconv(.winapi) BOOL;
pub extern "kernel32" fn UnlockFileEx(hFile: HANDLE, dwReserved: DWORD, nNumberOfBytesToUnlockLow: DWORD, nNumberOfBytesToUnlockHigh: DWORD, lpOverlapped: *OVERLAPPED) callconv(.winapi) BOOL;
pub extern "kernel32" fn MoveFileExW(lpExistingFileName: LPCWSTR, lpNewFileName: LPCWSTR, dwFlags: DWORD) callconv(.winapi) BOOL;
pub extern "kernel32" fn DeleteFileW(lpFileName: LPCWSTR) callconv(.winapi) BOOL;
pub extern "kernel32" fn CreateProcessW(lpApplicationName: LPCWSTR, lpCommandLine: LPWSTR, lpProcessAttributes: ?*SECURITY_ATTRIBUTES, lpThreadAttributes: ?*SECURITY_ATTRIBUTES, bInheritHandles: BOOL, dwCreationFlags: DWORD, lpEnvironment: LPVOID, lpCurrentDirectory: LPCWSTR, lpStartupInfo: *STARTUPINFOW, lpProcessInformation: *PROCESS_INFORMATION) callconv(.winapi) BOOL;
pub extern "kernel32" fn OpenProcess(dwDesiredAccess: DWORD, bInheritHandle: BOOL, dwProcessId: DWORD) callconv(.winapi) HANDLE;
pub extern "kernel32" fn TerminateProcess(hProcess: HANDLE, uExitCode: UINT) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetExitCodeProcess(hProcess: HANDLE, lpExitCode: *DWORD) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetProcessId(Process: HANDLE) callconv(.winapi) DWORD;
pub extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) DWORD;
pub extern "kernel32" fn GetCurrentThread() callconv(.winapi) HANDLE;
pub extern "kernel32" fn GetCurrentThreadId() callconv(.winapi) DWORD;
pub extern "kernel32" fn QueryFullProcessImageNameW(hProcess: HANDLE, dwFlags: DWORD, lpExeName: [*]u16, lpdwSize: *DWORD) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetModuleHandleW(lpModuleName: LPCWSTR) callconv(.winapi) HMODULE;
pub extern "kernel32" fn GetModuleFileNameW(hModule: HMODULE, lpFilename: [*]u16, nSize: DWORD) callconv(.winapi) DWORD;
pub extern "kernel32" fn GetProcAddress(hModule: HMODULE, lpProcName: LPCSTR) callconv(.winapi) ?FARPROC;
pub extern "kernel32" fn CreateJobObjectW(lpJobAttributes: ?*SECURITY_ATTRIBUTES, lpName: LPCWSTR) callconv(.winapi) HANDLE;
pub extern "kernel32" fn AssignProcessToJobObject(hJob: HANDLE, hProcess: HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn SetInformationJobObject(hJob: HANDLE, JobObjectInformationClass: c_int, lpJobObjectInformation: LPCVOID, cbJobObjectInformationLength: DWORD) callconv(.winapi) BOOL;
pub extern "kernel32" fn QueryInformationJobObject(hJob: HANDLE, JobObjectInformationClass: c_int, lpJobObjectInformation: LPVOID, cbJobObjectInformationLength: DWORD, lpReturnLength: ?*DWORD) callconv(.winapi) BOOL;
pub extern "kernel32" fn TerminateJobObject(hJob: HANDLE, uExitCode: UINT) callconv(.winapi) BOOL;
pub extern "kernel32" fn ResumeThread(hThread: HANDLE) callconv(.winapi) DWORD;

// ── Shared basic user32 & ole32 externs ──────────────────────────────────────
pub extern "user32" fn GetForegroundWindow() callconv(.winapi) HWND;
pub extern "user32" fn FindWindowW(lpClassName: LPCWSTR, lpWindowName: LPCWSTR) callconv(.winapi) HWND;
pub extern "user32" fn IsWindow(hWnd: HWND) callconv(.winapi) BOOL;
pub extern "user32" fn IsWindowVisible(hWnd: HWND) callconv(.winapi) BOOL;
pub extern "user32" fn IsIconic(hWnd: HWND) callconv(.winapi) BOOL;
pub extern "user32" fn GetWindowThreadProcessId(hWnd: HWND, lpdwProcessId: ?*DWORD) callconv(.winapi) DWORD;
pub extern "user32" fn SetPhysicalCursorPos(X: c_int, Y: c_int) callconv(.winapi) BOOL;
pub extern "user32" fn GetAsyncKeyState(vKey: c_int) callconv(.winapi) SHORT;
pub extern "user32" fn SendInput(cInputs: UINT, pInputs: [*c]const INPUT, cbSize: c_int) callconv(.winapi) UINT;

pub extern "ole32" fn CoInitializeEx(pvReserved: LPVOID, dwCoInit: DWORD) callconv(.winapi) HRESULT;
pub extern "ole32" fn CoUninitialize() callconv(.winapi) void;
pub extern "ole32" fn CoCreateInstance(rclsid: *const CLSID, pUnkOuter: ?*anyopaque, dwClsContext: DWORD, riid: *const IID, ppv: *?*anyopaque) callconv(.winapi) HRESULT;

/// Queries the full executable path (UTF-16LE) for an open `process` handle into `stack_buf`,
/// falling back to a 32768-unit heap buffer (`heap_out`) on `ERROR_INSUFFICIENT_BUFFER`.
pub fn queryProcessHandleImageNameW(
    allocator: std.mem.Allocator,
    process: HANDLE,
    stack_buf: *[1024]u16,
    heap_out: *?[]u16,
) !?[]const u16 {
    var len: DWORD = stack_buf.len;
    if (QueryFullProcessImageNameW(process, 0, stack_buf, &len) != FALSE) {
        return stack_buf[0..len];
    }
    if (GetLastError() != ERROR_INSUFFICIENT_BUFFER) return null;
    const wide = try allocator.alloc(u16, 32768);
    len = @intCast(wide.len);
    if (QueryFullProcessImageNameW(process, 0, wide.ptr, &len) == FALSE) {
        allocator.free(wide);
        return null;
    }
    heap_out.* = wide;
    return wide[0..len];
}

/// Queries the full executable path (UTF-16LE) for `pid` into `stack_buf`, falling back to a 32768-unit
/// heap buffer (`heap_out`) on `ERROR_INSUFFICIENT_BUFFER`. Caller frees `heap_out.*` if non-null.
pub fn queryProcessImageNameW(
    allocator: std.mem.Allocator,
    pid: DWORD,
    stack_buf: *[1024]u16,
    heap_out: *?[]u16,
) !?[]const u16 {
    if (pid == 0) return null;
    const process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid) orelse return null;
    defer _ = CloseHandle(process);
    return queryProcessHandleImageNameW(allocator, process, stack_buf, heap_out);
}

/// Names the calling Win32 thread for debugger and crash-dump diagnostics (Windows 10 1607+; no-op if unavailable).
pub fn setCurrentThreadName(comptime label: []const u8) void {
    const SetDescFn = *const fn (HANDLE, [*:0]const u16) callconv(.winapi) HRESULT;
    const k32 = GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral("kernel32.dll")) orelse return;
    const raw = GetProcAddress(k32, "SetThreadDescription") orelse return;
    const func: SetDescFn = @ptrCast(@alignCast(raw));
    _ = func(GetCurrentThread(), std.unicode.utf8ToUtf16LeStringLiteral(label));
}

/// Converts a Windows path to a NUL-terminated UTF-16LE extended-length Win32 path (`\\?\...` or `\\?\UNC\...`)
/// when its normalized length approaches or exceeds `MAX_PATH`. Resolves relative paths against CWD and
/// normalizes `.` / `..` / `/` before applying `\\?\` so Win32 never rejects unnormalized long paths.
pub fn toExtendedWinPathW(allocator: std.mem.Allocator, path: []const u8) ![:0]u16 {
    if (std.mem.startsWith(u8, path, "\\\\?\\")) {
        return std.unicode.utf8ToUtf16LeAllocZ(allocator, path);
    }
    var owned_abs: ?[]u8 = null;
    defer if (owned_abs) |buf| allocator.free(buf);
    const resolved: []const u8 = if (std.fs.path.isAbsolute(path)) blk: {
        if (path.len < 240) return std.unicode.utf8ToUtf16LeAllocZ(allocator, path);
        owned_abs = try std.fs.path.resolveWindows(allocator, &.{path});
        break :blk owned_abs.?;
    } else blk: {
        const cwd = try std.process.getCwdAlloc(allocator);
        defer allocator.free(cwd);
        if (cwd.len + 1 + path.len < 240) return std.unicode.utf8ToUtf16LeAllocZ(allocator, path);
        owned_abs = try std.fs.path.resolveWindows(allocator, &.{ cwd, path });
        break :blk owned_abs.?;
    };
    if (resolved.len < 240) {
        return std.unicode.utf8ToUtf16LeAllocZ(allocator, resolved);
    }
    const is_unc = std.mem.startsWith(u8, resolved, "\\\\");
    const is_drive = resolved.len >= 3 and std.ascii.isAlphabetic(resolved[0]) and resolved[1] == ':' and resolved[2] == '\\';
    if (!is_unc and !is_drive) {
        return std.unicode.utf8ToUtf16LeAllocZ(allocator, resolved);
    }
    const prefix: []const u8 = if (is_unc) "\\\\?\\UNC\\" else "\\\\?\\";
    const rest = if (is_unc) resolved[2..] else resolved;
    const prefixed = try allocator.alloc(u8, prefix.len + rest.len);
    defer allocator.free(prefixed);
    @memcpy(prefixed[0..prefix.len], prefix);
    @memcpy(prefixed[prefix.len..], rest);
    return std.unicode.utf8ToUtf16LeAllocZ(allocator, prefixed);
}

test {
    _ = sync;
}
