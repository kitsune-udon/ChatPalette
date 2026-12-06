//! Test-only Win32/TSF/IMM32/IPHelper/WinHTTP-WebSocket/Debugger ABI declarations confined to `tests/integration/`.
//! Keeps all test-only `extern` declarations out of production `src/win32/`.
const std = @import("std");
const core = @import("win_abi_core");
const ui = core.ui;
const http = core.http;

const BOOL = core.BOOL;
const WORD = core.WORD;
const DWORD = core.DWORD;
const UINT = core.UINT;
const ULONG_PTR = core.ULONG_PTR;
const SIZE_T = core.SIZE_T;
const HANDLE = core.HANDLE;
const HWND = core.HWND;
const HMODULE = core.HMODULE;
const HKL = ui.HKL;
const DPI_AWARENESS_CONTEXT = ui.DPI_AWARENESS_CONTEXT;
const LPCWSTR = core.LPCWSTR;
const LPVOID = core.LPVOID;
const LPCVOID = core.LPCVOID;
const POINT = core.POINT;
const RECT = core.RECT;
const GUID = core.GUID;
const HRESULT = core.HRESULT;
const SECURITY_ATTRIBUTES = core.SECURITY_ATTRIBUTES;
pub const HIMC = ?*opaque {};
pub const LANGID = u16;
pub const TfClientId = DWORD;

pub const TF_PROFILETYPE_INPUTPROCESSOR: DWORD = 1;
pub const TF_PROFILETYPE_KEYBOARDLAYOUT: DWORD = 2;
pub const SCS_SETSTR: DWORD = 0x0009;
pub const IMN_SETOPENSTATUS: usize = 0x0008;

pub const ERROR_SEM_TIMEOUT: DWORD = 121;
pub const STD_INPUT_HANDLE: DWORD = @bitCast(@as(i32, -10));
pub const STD_OUTPUT_HANDLE: DWORD = @bitCast(@as(i32, -11));
pub const STD_ERROR_HANDLE: DWORD = @bitCast(@as(i32, -12));
pub const JobObjectBasicProcessIdList: c_int = 3;
pub const TH32CS_SNAPMODULE: u32 = 0x0000_0008;
pub const TH32CS_SNAPMODULE32: u32 = 0x0000_0010;
pub const GA_ROOTOWNER: UINT = 3;
pub const GUI_INMENUMODE: DWORD = 0x0000_0004;
pub const MOUSEEVENTF_MOVE: DWORD = 0x0001;
pub const MOUSEEVENTF_ABSOLUTE: DWORD = 0x8000;
pub const MOUSEEVENTF_VIRTUALDESK: DWORD = 0x4000;
pub const SM_XVIRTUALSCREEN: c_int = 76;
pub const SM_YVIRTUALSCREEN: c_int = 77;
pub const SM_CXVIRTUALSCREEN: c_int = 78;
pub const SM_CYVIRTUALSCREEN: c_int = 79;
pub const VK_DOWN: comptime_int = 0x28;
pub const VK_IME_ON: c_int = 0x16;
pub const AF_INET: DWORD = 2;
pub const TCP_TABLE_OWNER_PID_LISTENER: DWORD = 3;
pub const WINHTTP_WEB_SOCKET_BUFFER_TYPE = c_int;
pub const WINHTTP_WEB_SOCKET_UTF8_MESSAGE_BUFFER_TYPE: WINHTTP_WEB_SOCKET_BUFFER_TYPE = 2;
pub const WINHTTP_WEB_SOCKET_UTF8_FRAGMENT_BUFFER_TYPE: WINHTTP_WEB_SOCKET_BUFFER_TYPE = 3;

// ── Job Object PID list (clean_install_scenario) ─────────────────────────────
pub const JobPids = extern struct {
    assigned: DWORD = 0,
    len: DWORD = 0,
    pids: [64]ULONG_PTR = @splat(0),
};

// ── Debugger API (clean_install_trace) ───────────────────────────────────────
pub const DEBUG_PROCESS: DWORD = 0x0000_0001;
pub const EXCEPTION_DEBUG_EVENT: DWORD = 1;
pub const CREATE_PROCESS_DEBUG_EVENT: DWORD = 3;
pub const LOAD_DLL_DEBUG_EVENT: DWORD = 6;
pub const EXCEPTION_BREAKPOINT: DWORD = 0x8000_0003;
pub const EXCEPTION_SINGLE_STEP: DWORD = 0x8000_0004;
pub const DBG_CONTINUE: DWORD = 0x0001_0002;
pub const DBG_EXCEPTION_NOT_HANDLED: DWORD = 0x8001_0001;

pub const EXCEPTION_RECORD = extern struct {
    ExceptionCode: DWORD = 0,
    ExceptionFlags: DWORD = 0,
    ExceptionRecord: ?*EXCEPTION_RECORD = null,
    ExceptionAddress: LPVOID = null,
    NumberParameters: DWORD = 0,
    ExceptionInformation: [15]ULONG_PTR = @splat(0),
};

pub const EXCEPTION_DEBUG_INFO = extern struct {
    ExceptionRecord: EXCEPTION_RECORD = .{},
    dwFirstChance: DWORD = 0,
};

pub const CREATE_PROCESS_DEBUG_INFO = extern struct {
    hFile: HANDLE = null,
    hProcess: HANDLE = null,
    hThread: HANDLE = null,
    lpBaseOfImage: LPVOID = null,
    dwDebugInfoFileOffset: DWORD = 0,
    nDebugInfoSize: DWORD = 0,
    lpThreadLocalBase: LPVOID = null,
    lpStartAddress: ?*const anyopaque = null,
    lpImageName: LPVOID = null,
    fUnicode: WORD = 0,
};

pub const LOAD_DLL_DEBUG_INFO = extern struct {
    hFile: HANDLE = null,
    lpBaseOfDll: LPVOID = null,
    dwDebugInfoFileOffset: DWORD = 0,
    nDebugInfoSize: DWORD = 0,
    lpImageName: LPVOID = null,
    fUnicode: WORD = 0,
};

pub const DEBUG_EVENT = extern struct {
    dwDebugEventCode: DWORD = 0,
    dwProcessId: DWORD = 0,
    dwThreadId: DWORD = 0,
    u: extern union {
        Exception: EXCEPTION_DEBUG_INFO,
        CreateProcessInfo: CREATE_PROCESS_DEBUG_INFO,
        LoadDll: LOAD_DLL_DEBUG_INFO,
    } = .{ .Exception = .{} },
};

pub extern "kernel32" fn WaitForDebugEvent(*DEBUG_EVENT, DWORD) callconv(.winapi) BOOL;
pub extern "kernel32" fn ContinueDebugEvent(DWORD, DWORD, DWORD) callconv(.winapi) BOOL;

// ── TSF & IMM32 (ime_input_test) ─────────────────────────────────────────────
pub const TF_INPUTPROCESSORPROFILE = extern struct {
    dwProfileType: DWORD = 0,
    langid: LANGID = 0,
    clsid: GUID = std.mem.zeroes(GUID),
    guidProfile: GUID = std.mem.zeroes(GUID),
    catid: GUID = std.mem.zeroes(GUID),
    hklSubstitute: HKL = null,
    dwCaps: DWORD = 0,
    hkl: HKL = null,
    dwFlags: DWORD = 0,
};

pub const ITfInputProcessorProfiles = extern struct {
    lpVtbl: *const Vtbl,

    pub const Vtbl = extern struct {
        QueryInterface: ?*const fn (*ITfInputProcessorProfiles, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
        AddRef: ?*const fn (*ITfInputProcessorProfiles) callconv(.winapi) DWORD,
        Release: ?*const fn (*ITfInputProcessorProfiles) callconv(.winapi) DWORD,
        _reserved: [15]?*const anyopaque,
        IsEnabledLanguageProfile: ?*const fn (*ITfInputProcessorProfiles, *const GUID, LANGID, *const GUID, *BOOL) callconv(.winapi) HRESULT,
    };
};

pub const ITfInputProcessorProfileMgr = extern struct {
    lpVtbl: *const Vtbl,

    pub const Vtbl = extern struct {
        QueryInterface: ?*const fn (*ITfInputProcessorProfileMgr, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
        AddRef: ?*const fn (*ITfInputProcessorProfileMgr) callconv(.winapi) DWORD,
        Release: ?*const fn (*ITfInputProcessorProfileMgr) callconv(.winapi) DWORD,
        ActivateProfile: ?*const fn (*ITfInputProcessorProfileMgr, DWORD, LANGID, *const GUID, *const GUID, HKL, DWORD) callconv(.winapi) HRESULT,
        _reserved: [6]?*const anyopaque,
        GetActiveProfile: ?*const fn (*ITfInputProcessorProfileMgr, *const GUID, *TF_INPUTPROCESSORPROFILE) callconv(.winapi) HRESULT,
    };
};

pub const ITfThreadMgr = extern struct {
    lpVtbl: *const Vtbl,

    pub const Vtbl = extern struct {
        QueryInterface: ?*const fn (*ITfThreadMgr, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
        AddRef: ?*const fn (*ITfThreadMgr) callconv(.winapi) DWORD,
        Release: ?*const fn (*ITfThreadMgr) callconv(.winapi) DWORD,
        Activate: ?*const fn (*ITfThreadMgr, *TfClientId) callconv(.winapi) HRESULT,
        Deactivate: ?*const fn (*ITfThreadMgr) callconv(.winapi) HRESULT,
    };
};

pub extern "msctf" fn TF_CreateInputProcessorProfiles(*?*ITfInputProcessorProfiles) callconv(.winapi) HRESULT;
pub extern "msctf" fn TF_CreateThreadMgr(*?*ITfThreadMgr) callconv(.winapi) HRESULT;
pub extern "imm32" fn ImmGetContext(HWND) callconv(.winapi) HIMC;
pub extern "imm32" fn ImmReleaseContext(HWND, HIMC) callconv(.winapi) BOOL;
pub extern "imm32" fn ImmGetOpenStatus(HIMC) callconv(.winapi) BOOL;
pub extern "imm32" fn ImmSetOpenStatus(HIMC, BOOL) callconv(.winapi) BOOL;
pub extern "imm32" fn ImmSetCompositionStringW(HIMC, DWORD, LPCVOID, DWORD, LPCVOID, DWORD) callconv(.winapi) BOOL;

// ── Test-only Win32 / Toolhelp32 / IPHelper / WebSocket ──────────────────────
pub const GUITHREADINFO = extern struct {
    cbSize: DWORD = 0,
    flags: DWORD = 0,
    hwndActive: HWND = null,
    hwndFocus: HWND = null,
    hwndCapture: HWND = null,
    hwndMenuOwner: HWND = null,
    hwndMoveSize: HWND = null,
    hwndCaret: HWND = null,
    rcCaret: RECT = .{},
};

pub const MODULEENTRY32W = extern struct {
    dwSize: u32 = 0,
    th32ModuleID: u32 = 0,
    th32ProcessID: u32 = 0,
    GlblcntUsage: u32 = 0,
    ProccntUsage: u32 = 0,
    modBaseAddr: ?[*]u8 = null,
    modBaseSize: u32 = 0,
    hModule: HMODULE = null,
    szModule: [256]u16 = @splat(0),
    szExePath: [260]u16 = @splat(0),
};

pub const MIB_TCPROW_OWNER_PID = extern struct {
    dwState: DWORD = 0,
    dwLocalAddr: DWORD = 0,
    dwLocalPort: DWORD = 0,
    dwRemoteAddr: DWORD = 0,
    dwRemotePort: DWORD = 0,
    dwOwningPid: DWORD = 0,
};

pub const MIB_TCPTABLE_OWNER_PID = extern struct {
    dwNumEntries: DWORD = 0,
    table: [1]MIB_TCPROW_OWNER_PID = .{.{}},
};

pub extern "user32" fn EnumWindows(*const fn (HWND, isize) callconv(.winapi) BOOL, isize) callconv(.winapi) BOOL;
pub extern "user32" fn GetGUIThreadInfo(DWORD, *GUITHREADINFO) callconv(.winapi) BOOL;
pub extern "user32" fn GetKeyboardLayout(DWORD) callconv(.winapi) HKL;
pub extern "user32" fn SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT) callconv(.winapi) DPI_AWARENESS_CONTEXT;
pub extern "user32" fn WindowFromPhysicalPoint(POINT) callconv(.winapi) HWND;
pub extern "user32" fn SetCursorPos(c_int, c_int) callconv(.winapi) BOOL;
pub extern "user32" fn GetSystemMetrics(c_int) callconv(.winapi) c_int;

pub extern "kernel32" fn CreateEventW(?*SECURITY_ATTRIBUTES, BOOL, BOOL, LPCWSTR) callconv(.winapi) HANDLE;
pub extern "kernel32" fn SetEvent(HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
pub extern "kernel32" fn GetFinalPathNameByHandleW(HANDLE, [*c]u16, DWORD, DWORD) callconv(.winapi) DWORD;
pub extern "kernel32" fn GetStdHandle(DWORD) callconv(.winapi) HANDLE;
pub extern "kernel32" fn GetWindowsDirectoryW([*c]u16, UINT) callconv(.winapi) UINT;
pub extern "kernel32" fn IsProcessInJob(HANDLE, HANDLE, *BOOL) callconv(.winapi) BOOL;
pub extern "kernel32" fn Module32FirstW(HANDLE, *MODULEENTRY32W) callconv(.winapi) BOOL;
pub extern "kernel32" fn Module32NextW(HANDLE, *MODULEENTRY32W) callconv(.winapi) BOOL;
pub extern "kernel32" fn CompareStringOrdinal(LPCWSTR, c_int, LPCWSTR, c_int, BOOL) callconv(.winapi) c_int;

pub extern "iphlpapi" fn GetExtendedTcpTable(LPVOID, *DWORD, BOOL, DWORD, DWORD, DWORD) callconv(.winapi) DWORD;

pub extern "winhttp" fn WinHttpWebSocketCompleteUpgrade(http.HINTERNET, ULONG_PTR) callconv(.winapi) http.HINTERNET;
pub extern "winhttp" fn WinHttpWebSocketSend(http.HINTERNET, c_int, LPVOID, DWORD) callconv(.winapi) DWORD;
pub extern "winhttp" fn WinHttpWebSocketReceive(http.HINTERNET, LPVOID, DWORD, *DWORD, *c_int) callconv(.winapi) DWORD;

comptime {
    if (@sizeOf(DEBUG_EVENT) != 176 or @offsetOf(DEBUG_EVENT, "u") != 16)
        @compileError("DEBUG_EVENT ABI mismatch");
    if (@sizeOf(TF_INPUTPROCESSORPROFILE) != 88 or @offsetOf(TF_INPUTPROCESSORPROFILE, "hkl") != 72)
        @compileError("TF_INPUTPROCESSORPROFILE ABI mismatch");
    if (@sizeOf(GUITHREADINFO) != 72 or @offsetOf(GUITHREADINFO, "hwndFocus") != 16 or @offsetOf(GUITHREADINFO, "rcCaret") != 56)
        @compileError("GUITHREADINFO ABI mismatch");
    if (@sizeOf(MODULEENTRY32W) != 1080 or
        @offsetOf(MODULEENTRY32W, "modBaseAddr") != 24 or
        @offsetOf(MODULEENTRY32W, "modBaseSize") != 32 or
        @offsetOf(MODULEENTRY32W, "hModule") != 40 or
        @offsetOf(MODULEENTRY32W, "szModule") != 48 or
        @offsetOf(MODULEENTRY32W, "szExePath") != 560)
        @compileError("MODULEENTRY32W ABI layout mismatch");
    if (@sizeOf(MIB_TCPROW_OWNER_PID) != 24 or @offsetOf(MIB_TCPTABLE_OWNER_PID, "table") != 4)
        @compileError("MIB_TCPTABLE_OWNER_PID ABI mismatch");
    if (@offsetOf(JobPids, "pids") != 8)
        @compileError("JobPids ABI mismatch");
}
