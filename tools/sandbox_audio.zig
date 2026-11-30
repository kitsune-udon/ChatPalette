//! Pure-Zig Core Audio COM mute for Windows Sandbox guests (zero `@cImport`).
const std = @import("std");
const abi = @import("win_abi_core");
const win = std.os.windows;

const GUID = abi.GUID;
const HRESULT = abi.HRESULT;
const CLSCTX_INPROC_SERVER = abi.CLSCTX_INPROC_SERVER;
const COINIT_MULTITHREADED = abi.COINIT_MULTITHREADED;
const eRender: c_int = 0;
const DEVICE_STATE_ACTIVE: u32 = 0x00000001;

extern "advapi32" fn GetUserNameW([*]u16, *win.DWORD) callconv(.winapi) win.BOOL;
const CoInitializeEx = abi.CoInitializeEx;
const CoUninitialize = abi.CoUninitialize;
const CoCreateInstance = abi.CoCreateInstance;

const IMMDeviceEnumerator = extern struct {
    lpVtbl: *const Vtbl,

    const Vtbl = extern struct {
        QueryInterface: *const anyopaque,
        AddRef: *const anyopaque,
        Release: *const fn (*IMMDeviceEnumerator) callconv(.winapi) u32,
        EnumAudioEndpoints: *const fn (*IMMDeviceEnumerator, c_int, u32, *?*IMMDeviceCollection) callconv(.winapi) HRESULT,
    };
};

const IMMDeviceCollection = extern struct {
    lpVtbl: *const Vtbl,

    const Vtbl = extern struct {
        QueryInterface: *const anyopaque,
        AddRef: *const anyopaque,
        Release: *const fn (*IMMDeviceCollection) callconv(.winapi) u32,
        GetCount: *const fn (*IMMDeviceCollection, *u32) callconv(.winapi) HRESULT,
        Item: *const fn (*IMMDeviceCollection, u32, *?*IMMDevice) callconv(.winapi) HRESULT,
    };
};

const IMMDevice = extern struct {
    lpVtbl: *const Vtbl,

    const Vtbl = extern struct {
        QueryInterface: *const anyopaque,
        AddRef: *const anyopaque,
        Release: *const fn (*IMMDevice) callconv(.winapi) u32,
        Activate: *const fn (*IMMDevice, *const GUID, u32, ?*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT,
    };
};

const IAudioEndpointVolume = extern struct {
    lpVtbl: *const Vtbl,

    const Vtbl = extern struct {
        QueryInterface: *const anyopaque,
        AddRef: *const anyopaque,
        Release: *const fn (*IAudioEndpointVolume) callconv(.winapi) u32,
        _reserved: [11]*const anyopaque,
        SetMute: *const fn (*IAudioEndpointVolume, win.BOOL, ?*const GUID) callconv(.winapi) HRESULT,
        GetMute: *const fn (*IAudioEndpointVolume, *win.BOOL) callconv(.winapi) HRESULT,
    };
};

fn guid(a: u32, b: u16, c: u16, d: [8]u8) GUID {
    return .{ .Data1 = a, .Data2 = b, .Data3 = c, .Data4 = d };
}

const enumerator_class = guid(0xbcde0395, 0xe52f, 0x467c, .{ 0x8e, 0x3d, 0xc4, 0x57, 0x92, 0x91, 0x69, 0x2e });
const enumerator_iid = guid(0xa95664d2, 0x9614, 0x4f35, .{ 0xa7, 0x46, 0xde, 0x8d, 0xb6, 0x36, 0x17, 0xe6 });
const volume_iid = guid(0x5cdf2c82, 0x841e, 0x4546, .{ 0x97, 0x22, 0x0c, 0xf7, 0x40, 0x78, 0x22, 0x9a });

pub fn muteGuest() !u32 {
    // Read the actual Windows account. The environment can be set by any caller.
    const guest_user = std.unicode.utf8ToUtf16LeStringLiteral("WDAGUtilityAccount");
    var user: [256 + 1]u16 = undefined;
    var len: win.DWORD = user.len;
    if (GetUserNameW(&user, &len) == 0 or len != guest_user.len + 1 or
        !std.mem.eql(u16, user[0..guest_user.len], guest_user)) return error.SandboxAudioGuestRequired;

    if (CoInitializeEx(null, COINIT_MULTITHREADED) < 0) return error.SandboxAudioComUnavailable;
    defer CoUninitialize();

    var enumerator_raw: ?*anyopaque = null;
    if (CoCreateInstance(&enumerator_class, null, CLSCTX_INPROC_SERVER, &enumerator_iid, &enumerator_raw) < 0)
        return error.SandboxAudioEnumeratorUnavailable;
    const enumerator: *IMMDeviceEnumerator = @ptrCast(@alignCast(enumerator_raw orelse return error.SandboxAudioEnumeratorUnavailable));
    defer _ = enumerator.lpVtbl.Release(enumerator);

    var list_opt: ?*IMMDeviceCollection = null;
    if (enumerator.lpVtbl.EnumAudioEndpoints(enumerator, eRender, DEVICE_STATE_ACTIVE, &list_opt) < 0)
        return error.SandboxAudioOutputsUnavailable;
    const list = list_opt orelse return error.SandboxAudioOutputsUnavailable;
    defer _ = list.lpVtbl.Release(list);

    var count: u32 = 0;
    if (list.lpVtbl.GetCount(list, &count) < 0 or count == 0) return error.SandboxAudioOutputsUnavailable;
    for (0..count) |index| {
        var device_opt: ?*IMMDevice = null;
        if (list.lpVtbl.Item(list, @intCast(index), &device_opt) < 0)
            return error.SandboxAudioOutputUnavailable;
        const device = device_opt orelse return error.SandboxAudioOutputUnavailable;
        defer _ = device.lpVtbl.Release(device);

        var volume_raw: ?*anyopaque = null;
        if (device.lpVtbl.Activate(device, &volume_iid, CLSCTX_INPROC_SERVER, null, &volume_raw) < 0)
            return error.SandboxAudioVolumeUnavailable;
        const volume: *IAudioEndpointVolume = @ptrCast(@alignCast(volume_raw orelse return error.SandboxAudioVolumeUnavailable));
        defer _ = volume.lpVtbl.Release(volume);
        var muted: win.BOOL = 0;
        if (volume.lpVtbl.SetMute(volume, 1, null) < 0 or
            volume.lpVtbl.GetMute(volume, &muted) < 0 or muted == 0) return error.SandboxAudioMuteUnverified;
    }
    return count;
}

test "IAudioEndpointVolume vtable slots match Windows Core Audio ABI" {
    try std.testing.expectEqual(@as(usize, 3 * @sizeOf(*const anyopaque)), @offsetOf(IMMDeviceEnumerator.Vtbl, "EnumAudioEndpoints"));
    try std.testing.expectEqual(@as(usize, 4 * @sizeOf(*const anyopaque)), @offsetOf(IMMDeviceCollection.Vtbl, "Item"));
    try std.testing.expectEqual(@as(usize, 3 * @sizeOf(*const anyopaque)), @offsetOf(IMMDevice.Vtbl, "Activate"));
    try std.testing.expectEqual(@as(usize, 14 * @sizeOf(*const anyopaque)), @offsetOf(IAudioEndpointVolume.Vtbl, "SetMute"));
    try std.testing.expectEqual(@as(usize, 15 * @sizeOf(*const anyopaque)), @offsetOf(IAudioEndpointVolume.Vtbl, "GetMute"));
}
