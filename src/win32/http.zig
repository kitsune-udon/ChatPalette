//! Shared pure-Zig WinHTTP ABI declarations (zero `@cImport`).
//! Referenced lazily via `win_abi_core.http` so only modules that actually invoke WinHTTP link `winhttp.dll`.
const std = @import("std");
const core = @import("core.zig");

pub const HINTERNET = ?*opaque {};
pub const INTERNET_PORT = u16;

pub const INTERNET_DEFAULT_HTTPS_PORT: INTERNET_PORT = 443;
pub const WINHTTP_ACCESS_TYPE_NO_PROXY: u32 = 1;
pub const WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY: u32 = 4;
pub const WINHTTP_FLAG_ASYNC: u32 = 0x1000_0000;
pub const WINHTTP_FLAG_SECURE: u32 = 0x0080_0000;
pub const WINHTTP_OPTION_CONTEXT_VALUE: u32 = 45;
pub const WINHTTP_OPTION_REDIRECT_POLICY: u32 = 88;
pub const WINHTTP_OPTION_REDIRECT_POLICY_NEVER: u32 = 0;
pub const WINHTTP_OPTION_UPGRADE_TO_WEB_SOCKET: u32 = 114;
pub const WINHTTP_QUERY_STATUS_CODE: u32 = 19;
pub const WINHTTP_QUERY_FLAG_NUMBER: u32 = 0x2000_0000;
pub const WINHTTP_CALLBACK_STATUS_HANDLE_CLOSING: u32 = 0x0000_0800;
pub const WINHTTP_CALLBACK_STATUS_HEADERS_AVAILABLE: u32 = 0x0002_0000;
pub const WINHTTP_CALLBACK_STATUS_READ_COMPLETE: u32 = 0x0008_0000;
pub const WINHTTP_CALLBACK_STATUS_REQUEST_ERROR: u32 = 0x0020_0000;
pub const WINHTTP_CALLBACK_STATUS_SENDREQUEST_COMPLETE: u32 = 0x0040_0000;
pub const WINHTTP_INVALID_STATUS_CALLBACK: usize = std.math.maxInt(usize);
pub const ERROR_WINHTTP_TIMEOUT: u32 = 12002;

pub const WINHTTP_ASYNC_RESULT = extern struct {
    dwResult: usize,
    dwError: u32,
};

pub const WINHTTP_STATUS_CALLBACK = *const fn (HINTERNET, usize, u32, core.LPVOID, u32) callconv(.winapi) void;

comptime {
    std.debug.assert(@sizeOf(WINHTTP_ASYNC_RESULT) == 16);
    std.debug.assert(@offsetOf(WINHTTP_ASYNC_RESULT, "dwError") == 8);
}

pub extern "winhttp" fn WinHttpOpen(agent: core.LPCWSTR, access: u32, proxy: core.LPCWSTR, bypass: core.LPCWSTR, flags: u32) callconv(.winapi) HINTERNET;
pub extern "winhttp" fn WinHttpCloseHandle(handle: HINTERNET) callconv(.winapi) core.BOOL;
pub extern "winhttp" fn WinHttpSetTimeouts(handle: HINTERNET, resolve: i32, connect: i32, send: i32, receive: i32) callconv(.winapi) core.BOOL;
pub extern "winhttp" fn WinHttpConnect(session: HINTERNET, server: core.LPCWSTR, port: u16, reserved: u32) callconv(.winapi) HINTERNET;
pub extern "winhttp" fn WinHttpOpenRequest(conn: HINTERNET, verb: core.LPCWSTR, object: core.LPCWSTR, version: core.LPCWSTR, referrer: core.LPCWSTR, accept: ?[*:null]const core.LPCWSTR, flags: u32) callconv(.winapi) HINTERNET;
pub extern "winhttp" fn WinHttpSetOption(handle: HINTERNET, option: u32, buffer: core.LPVOID, len: u32) callconv(.winapi) core.BOOL;
pub extern "winhttp" fn WinHttpSetStatusCallback(handle: HINTERNET, callback: ?WINHTTP_STATUS_CALLBACK, flags: u32, reserved: usize) callconv(.winapi) usize;
pub extern "winhttp" fn WinHttpSendRequest(request: HINTERNET, headers: core.LPCWSTR, headers_len: u32, optional: core.LPVOID, optional_len: u32, total_len: u32, context: usize) callconv(.winapi) core.BOOL;
pub extern "winhttp" fn WinHttpReceiveResponse(request: HINTERNET, reserved: core.LPVOID) callconv(.winapi) core.BOOL;
pub extern "winhttp" fn WinHttpQueryHeaders(request: HINTERNET, info_level: u32, name: core.LPCWSTR, buffer: core.LPVOID, len: *u32, index: ?*u32) callconv(.winapi) core.BOOL;
pub extern "winhttp" fn WinHttpReadData(request: HINTERNET, buffer: core.LPVOID, to_read: u32, read: ?*u32) callconv(.winapi) core.BOOL;
