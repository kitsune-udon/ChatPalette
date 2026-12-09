//! Pure-Zig Win64 CLI / Sandbox / Process Tooling ABI declarations (zero `@cImport`).
//! Referenced lazily via `win_abi_core.tools` so only `tools/` links `version.dll` and `advapi32.dll`.
const std = @import("std");
const core = @import("core.zig");

// ── File version & atomic replace ────────────────────────────────────────────
/// Full Win32 `VS_FIXEDFILEINFO` structure (52 bytes).
pub const FixedFileInfo = extern struct {
    signature: u32,
    structure_version: u32,
    file_version_msb: u32,
    file_version_lsb: u32,
    product_version_msb: u32,
    product_version_lsb: u32,
    file_flags_mask: u32,
    file_flags: u32,
    file_os: u32,
    file_type: u32,
    file_subtype: u32,
    file_date_msb: u32,
    file_date_lsb: u32,
};

pub extern "version" fn GetFileVersionInfoSizeW(core.LPCWSTR, *u32) callconv(.winapi) u32;
pub extern "version" fn GetFileVersionInfoW(core.LPCWSTR, u32, u32, *anyopaque) callconv(.winapi) core.BOOL;
pub extern "version" fn VerQueryValueW(*const anyopaque, core.LPCWSTR, *?*anyopaque, *u32) callconv(.winapi) core.BOOL;
pub extern "advapi32" fn GetUserNameW([*]u16, *core.DWORD) callconv(.winapi) core.BOOL;

// ── Extended Startup Info ABI ────────────────────────────────────────────────
pub const EXTENDED_STARTUPINFO_PRESENT: u32 = 0x0008_0000;
pub const PROC_THREAD_ATTRIBUTE_HANDLE_LIST: usize = 0x0002_0002;

pub const STARTUPINFOEXW = extern struct {
    StartupInfo: core.STARTUPINFOW = std.mem.zeroes(core.STARTUPINFOW),
    lpAttributeList: ?*anyopaque = null,
};

pub extern "kernel32" fn InitializeProcThreadAttributeList(
    lpAttributeList: ?*anyopaque,
    dwAttributeCount: u32,
    dwFlags: u32,
    lpSize: *usize,
) callconv(.winapi) core.BOOL;
pub extern "kernel32" fn UpdateProcThreadAttribute(
    lpAttributeList: *anyopaque,
    dwFlags: u32,
    Attribute: usize,
    lpValue: ?*anyopaque,
    cbSize: usize,
    lpPreviousValue: ?*anyopaque,
    lpReturnSize: ?*usize,
) callconv(.winapi) core.BOOL;
pub extern "kernel32" fn DeleteProcThreadAttributeList(lpAttributeList: *anyopaque) callconv(.winapi) void;

// ── Toolhelp32 Process Snapshot ABI ──────────────────────────────────────────
pub const TH32CS_SNAPPROCESS: u32 = 0x0000_0002;
pub const ERROR_NO_MORE_FILES: u32 = 18;
pub const ERROR_BAD_LENGTH: u32 = 24;

pub const PROCESSENTRY32W = extern struct {
    dwSize: u32 = 0,
    cntUsage: u32 = 0,
    th32ProcessID: u32 = 0,
    th32DefaultHeapID: usize = 0,
    th32ModuleID: u32 = 0,
    cntThreads: u32 = 0,
    th32ParentProcessID: u32 = 0,
    pcPriClassBase: i32 = 0,
    dwFlags: u32 = 0,
    szExeFile: [260]u16 = @splat(0),
};

pub extern "kernel32" fn CreateToolhelp32Snapshot(dwFlags: u32, th32ProcessID: u32) callconv(.winapi) core.HANDLE;
pub extern "kernel32" fn Process32FirstW(hSnapshot: core.HANDLE, lppe: *PROCESSENTRY32W) callconv(.winapi) core.BOOL;
pub extern "kernel32" fn Process32NextW(hSnapshot: core.HANDLE, lppe: *PROCESSENTRY32W) callconv(.winapi) core.BOOL;

// ── Core Audio COM ABI (sandbox host audio guard) ────────────────────────────
pub const IMMDeviceEnumerator = extern struct {
    lpVtbl: *const Vtbl,

    pub const Vtbl = extern struct {
        QueryInterface: *const anyopaque,
        AddRef: *const anyopaque,
        Release: *const fn (*IMMDeviceEnumerator) callconv(.winapi) u32,
        EnumAudioEndpoints: *const fn (*IMMDeviceEnumerator, c_int, u32, *?*IMMDeviceCollection) callconv(.winapi) core.HRESULT,
    };
};

pub const IMMDeviceCollection = extern struct {
    lpVtbl: *const Vtbl,

    pub const Vtbl = extern struct {
        QueryInterface: *const anyopaque,
        AddRef: *const anyopaque,
        Release: *const fn (*IMMDeviceCollection) callconv(.winapi) u32,
        GetCount: *const fn (*IMMDeviceCollection, *u32) callconv(.winapi) core.HRESULT,
        Item: *const fn (*IMMDeviceCollection, u32, *?*IMMDevice) callconv(.winapi) core.HRESULT,
    };
};

pub const IMMDevice = extern struct {
    lpVtbl: *const Vtbl,

    pub const Vtbl = extern struct {
        QueryInterface: *const anyopaque,
        AddRef: *const anyopaque,
        Release: *const fn (*IMMDevice) callconv(.winapi) u32,
        Activate: *const fn (*IMMDevice, *const core.GUID, u32, ?*anyopaque, *?*anyopaque) callconv(.winapi) core.HRESULT,
    };
};

pub const IAudioEndpointVolume = extern struct {
    lpVtbl: *const Vtbl,

    pub const Vtbl = extern struct {
        QueryInterface: *const anyopaque,
        AddRef: *const anyopaque,
        Release: *const fn (*IAudioEndpointVolume) callconv(.winapi) u32,
        _reserved: [11]*const anyopaque,
        SetMute: *const fn (*IAudioEndpointVolume, core.BOOL, ?*const core.GUID) callconv(.winapi) core.HRESULT,
        GetMute: *const fn (*IAudioEndpointVolume, *core.BOOL) callconv(.winapi) core.HRESULT,
    };
};

comptime {
    if (@sizeOf(FixedFileInfo) != 52 or
        @offsetOf(FixedFileInfo, "signature") != 0 or
        @offsetOf(FixedFileInfo, "structure_version") != 4 or
        @offsetOf(FixedFileInfo, "file_version_msb") != 8 or
        @offsetOf(FixedFileInfo, "file_version_lsb") != 12 or
        @offsetOf(FixedFileInfo, "file_date_lsb") != 48)
        @compileError("FixedFileInfo ABI mismatch");
    if (@sizeOf(PROCESSENTRY32W) != 568 or
        @offsetOf(PROCESSENTRY32W, "th32ParentProcessID") != 32 or
        @offsetOf(PROCESSENTRY32W, "szExeFile") != 44)
        @compileError("PROCESSENTRY32W ABI layout mismatch");
    if (@sizeOf(core.STARTUPINFOW) != 104 or
        @sizeOf(STARTUPINFOEXW) != 112 or
        @offsetOf(STARTUPINFOEXW, "StartupInfo") != 0 or
        @offsetOf(STARTUPINFOEXW, "lpAttributeList") != 104)
        @compileError("STARTUPINFOEXW ABI layout mismatch");
    const ptr_size = @sizeOf(*const anyopaque);
    if (@offsetOf(IMMDeviceEnumerator.Vtbl, "EnumAudioEndpoints") != 3 * ptr_size)
        @compileError("IMMDeviceEnumerator.Vtbl ABI mismatch");
    if (@offsetOf(IMMDeviceCollection.Vtbl, "GetCount") != 3 * ptr_size or
        @offsetOf(IMMDeviceCollection.Vtbl, "Item") != 4 * ptr_size)
        @compileError("IMMDeviceCollection.Vtbl ABI mismatch");
    if (@offsetOf(IMMDevice.Vtbl, "Activate") != 3 * ptr_size)
        @compileError("IMMDevice.Vtbl ABI mismatch");
    if (@offsetOf(IAudioEndpointVolume.Vtbl, "SetMute") != 14 * ptr_size or
        @offsetOf(IAudioEndpointVolume.Vtbl, "GetMute") != 15 * ptr_size)
        @compileError("IAudioEndpointVolume.Vtbl ABI mismatch");
}
