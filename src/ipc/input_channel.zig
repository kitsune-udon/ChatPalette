const std = @import("std");
const domain = @import("domain");
const win = @import("win_abi_core");

pub const input_marker: usize = 0x43485049;
const cancel_prefix = std.unicode.utf8ToUtf16LeStringLiteral("Local\\ChatPalette-input-");
const payload_prefix = std.unicode.utf8ToUtf16LeStringLiteral("Local\\ChatPalette-text-");
// DB5 permits 16 Mi UTF-16 units. A BMP character can take three UTF-8 bytes per unit.
const max_payload_bytes = domain.text.max_utf8_bytes;

fn objectName(comptime prefix: [:0]const u16, token: []const u8) ![prefix.len + 32:0]u16 {
    const valid = domain.text.lowerHexToken32(token) orelse return error.InvalidInputCancelToken;
    var name: [prefix.len + 32:0]u16 = undefined;
    @memcpy(name[0..prefix.len], prefix);
    for (valid, name[prefix.len..]) |byte, *wide| {
        wide.* = byte;
    }
    name[name.len] = 0;
    return name;
}

pub const Cancellation = struct {
    handle: win.HANDLE,
    token: [32]u8,

    pub fn create() !Cancellation {
        var random: [16]u8 = undefined;
        std.crypto.random.bytes(&random);
        const token = std.fmt.bytesToHex(random, .lower);
        const name = try objectName(cancel_prefix, &token);
        win.SetLastError(0);
        const handle = win.CreateEventW(null, win.TRUE, win.FALSE, &name) orelse return error.CreateInputCancellation;
        errdefer _ = win.CloseHandle(handle);
        if (win.GetLastError() == win.ERROR_ALREADY_EXISTS) return error.CreateInputCancellation;
        return .{ .handle = handle, .token = token };
    }

    pub fn cancel(self: Cancellation) void {
        if (self.handle) |h| _ = win.SetEvent(h);
    }

    pub fn close(self: *Cancellation) void {
        if (self.handle) |h| {
            _ = win.CloseHandle(h);
            self.handle = null;
        }
    }
};

pub const Authorization = struct {
    cancellation: win.HANDLE,
    pipe: win.HANDLE,

    pub fn open(token: []const u8, pipe: win.HANDLE) !Authorization {
        if (pipe == null) return error.InputCancelled;
        const name = try objectName(cancel_prefix, token);
        const cancellation = win.OpenEventW(win.SYNCHRONIZE, win.FALSE, &name) orelse return error.InputCancelled;
        return .{ .cancellation = cancellation, .pipe = pipe };
    }

    pub fn close(self: *Authorization) void {
        if (self.cancellation) |h| {
            _ = win.CloseHandle(h);
            self.cancellation = null;
        }
        self.pipe = null;
    }

    pub fn live(self: Authorization) bool {
        if (self.pipe == null or self.cancellation == null) return false;
        return win.PeekNamedPipe(self.pipe, null, 0, null, null, null) != 0 and
            win.WaitForSingleObject(self.cancellation, 0) == win.WAIT_TIMEOUT;
    }
};

pub const Payload = struct {
    handle: win.HANDLE,

    pub fn create(token: []const u8, text: []const u8) !Payload {
        const size = try payloadSize(text.len);
        const name = try objectName(payload_prefix, token);
        win.SetLastError(0);
        const handle = win.CreateFileMappingW(win.INVALID_HANDLE_VALUE, null, win.PAGE_READWRITE, 0, size, &name) orelse return error.CreateInputPayload;
        errdefer _ = win.CloseHandle(handle);
        if (win.GetLastError() == win.ERROR_ALREADY_EXISTS) return error.CreateInputPayload;
        const address = win.MapViewOfFile(handle, win.FILE_MAP_WRITE, 0, 0, size) orelse return error.MapInputPayload;
        defer _ = win.UnmapViewOfFile(address);
        const bytes: [*]u8 = @ptrCast(address);
        @memcpy(bytes[0..text.len], text);
        return .{ .handle = handle };
    }

    pub fn close(self: *Payload) void {
        if (self.handle) |h| {
            _ = win.CloseHandle(h);
            self.handle = null;
        }
    }
};

pub const PayloadView = struct {
    text: []const u8,
    base: ?*const anyopaque,

    pub fn open(token: []const u8, length: usize) !PayloadView {
        const size = try payloadSize(length);
        const name = try objectName(payload_prefix, token);
        const handle = win.OpenFileMappingW(win.FILE_MAP_READ, win.FALSE, &name) orelse return error.OpenInputPayload;
        defer _ = win.CloseHandle(handle);
        const address = win.MapViewOfFile(handle, win.FILE_MAP_READ, 0, 0, size) orelse return error.MapInputPayload;
        const bytes: [*]u8 = @ptrCast(address);
        return .{ .text = bytes[0..length], .base = address };
    }

    pub fn close(self: *PayloadView) void {
        if (self.base) |addr| {
            _ = win.UnmapViewOfFile(addr);
            self.base = null;
        }
        self.text = "";
    }
};

fn payloadSize(length: usize) !u32 {
    if (length > max_payload_bytes) return error.InvalidInputPayloadSize;
    return @intCast(@max(length, 1));
}

test "input permission expires on cancellation and cannot select an arbitrary named event" {
    var owner = try Cancellation.create();
    defer owner.close();
    const name = try objectName(cancel_prefix, &owner.token);
    const reader = win.OpenEventW(win.SYNCHRONIZE, win.FALSE, &name) orelse return error.OpenInputCancellation;
    defer _ = win.CloseHandle(reader);
    try std.testing.expectEqual(@as(win.DWORD, win.WAIT_TIMEOUT), win.WaitForSingleObject(reader, 0));
    owner.cancel();
    try std.testing.expectEqual(@as(win.DWORD, win.WAIT_OBJECT_0), win.WaitForSingleObject(reader, 0));
    try std.testing.expectError(error.InvalidInputCancelToken, objectName(cancel_prefix, "Global\\some-other-event"));
}

test "scoped read-only input payload roundtrips text larger than a pipe frame" {
    var cancellation = try Cancellation.create();
    defer cancellation.close();
    const body = "あ👏" ** 5_000;
    var payload = try Payload.create(&cancellation.token, body);
    defer payload.close();
    var view = try PayloadView.open(&cancellation.token, body.len);
    defer view.close();
    try std.testing.expectEqualStrings(body, view.text);
    try std.testing.expectError(error.InvalidInputPayloadSize, PayloadView.open(&cancellation.token, max_payload_bytes + 1));
}
