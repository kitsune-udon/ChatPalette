const std = @import("std");
const builtin = @import("builtin");

pub const sdk = @import("win_abi.zig");

pub var test_window_alive_override: if (builtin.is_test) ?*const fn (usize) bool else void = if (builtin.is_test) null else {};

pub fn isWindowAlive(hwnd: usize) bool {
    if (hwnd == 0) return false;
    if (builtin.is_test) {
        if (test_window_alive_override) |hook| return hook(hwnd);
        return true;
    }
    return sdk.IsWindow(@ptrFromInt(hwnd)) != sdk.FALSE;
}

pub const Automation = sdk.IUIAutomation;
pub const Element = sdk.IUIAutomationElement;
pub const Walker = sdk.IUIAutomationTreeWalker;
pub const Condition = sdk.IUIAutomationCondition;
pub const CacheRequest = sdk.IUIAutomationCacheRequest;
pub const Elements = sdk.IUIAutomationElementArray;
pub const Point = sdk.POINT;

pub fn windowProcessId(hwnd: usize) u32 {
    var pid: u32 = 0;
    _ = sdk.GetWindowThreadProcessId(@ptrFromInt(hwnd), &pid);
    return pid;
}

// Values are the DEFINE_GUID constants in uiautomationclient.h.
fn guid(a: u32, b: u16, c: u16, d: [8]u8) sdk.GUID {
    return .{ .Data1 = a, .Data2 = b, .Data3 = c, .Data4 = d };
}
const automation_class = guid(0xff48dba4, 0x60ef, 0x4201, .{ 0xaa, 0x87, 0x54, 0x10, 0x3e, 0xef, 0x59, 0x4e });
const automation_iid = guid(0x30cbe57d, 0xd9d0, 0x452a, .{ 0xab, 0x13, 0x7a, 0xc5, 0xac, 0x48, 0x25, 0xee });
const value_iid = guid(0xa94cd8b1, 0x0844, 0x4cd6, .{ 0x9d, 0x2d, 0x64, 0x05, 0x37, 0xab, 0x39, 0xe9 });
const text_iid = guid(0x32eba289, 0x3583, 0x42c9, .{ 0x9c, 0x59, 0x3b, 0x6d, 0x9a, 0x1e, 0x9b, 0x6a });
const invoke_iid = guid(0xfb377fbe, 0x8ea6, 0x46d5, .{ 0x9c, 0x73, 0x64, 0x99, 0x64, 0x2d, 0x30, 0x59 });
const legacy_iid = guid(0x828055ad, 0x355b, 0x4435, .{ 0x86, 0xd5, 0x3b, 0x51, 0xc1, 0x4a, 0x9b, 0x1b });

pub fn acquire() !*Automation {
    try check(sdk.CoInitializeEx(null, sdk.COINIT_MULTITHREADED));
    errdefer sdk.CoUninitialize();
    var out: ?*anyopaque = null;
    try check(sdk.CoCreateInstance(&automation_class, null, sdk.CLSCTX_INPROC_SERVER, &automation_iid, &out));
    return @ptrCast(@alignCast(out orelse return error.AutomationUnavailable));
}

pub fn isTerminalComError(err: anyerror) bool {
    return switch (err) {
        error.OutOfMemory,
        error.ElementNotAvailable,
        error.AutomationTimeout,
        error.AutomationDisconnected,
        error.AccessDenied,
        => true,
        else => false,
    };
}

/// Returns true only for per-element transient UIA errors safe to skip during tree scans.
/// Session/RPC/timeout/permission/OOM errors always return false so callers propagate them fail-closed.
pub fn isTransientElementError(err: anyerror) bool {
    return switch (err) {
        error.ElementNotAvailable,
        error.InvalidElementText,
        error.InvalidAutomationIdentity,
        => true,
        else => false,
    };
}

pub fn check(hr: sdk.HRESULT) !void {
    if (hr >= 0) return;
    const code: u32 = @bitCast(hr);
    return switch (code) {
        @as(u32, @bitCast(sdk.E_OUTOFMEMORY)) => error.OutOfMemory,
        sdk.UIA_E_ELEMENTNOTAVAILABLE => error.ElementNotAvailable,
        sdk.UIA_E_TIMEOUT => error.AutomationTimeout,
        @as(u32, @bitCast(sdk.E_ACCESSDENIED)) => error.AccessDenied,
        @as(u32, @bitCast(sdk.E_INVALIDARG)) => error.CachePropertyNotRequested,
        @as(u32, @bitCast(sdk.RPC_E_DISCONNECTED)), sdk.RPC_S_SERVER_UNAVAILABLE, sdk.CO_E_OBJNOTCONNECTED => error.AutomationDisconnected,
        else => error.AutomationUnavailable,
    };
}

pub fn call(comptime method: []const u8, instance: anytype, arguments: anytype) sdk.HRESULT {
    return @call(.auto, @field(instance.lpVtbl.*, method).?, .{instance} ++ arguments);
}

pub fn release(instance: anytype) void {
    _ = instance.lpVtbl.*.Release.?(instance);
}

pub fn retain(instance: anytype) void {
    _ = instance.lpVtbl.*.AddRef.?(instance);
}

/// RAII smart pointer for COM interfaces that manage AddRef / Release lifetimes.
pub fn ComPtr(comptime T: type) type {
    return struct {
        const Self = @This();
        ptr: ?*T = null,

        pub fn fromOwned(raw: ?*T) Self {
            return .{ .ptr = raw };
        }

        pub fn initRetained(raw: *T) Self {
            retain(raw);
            return .{ .ptr = raw };
        }

        pub fn get(self: Self) ?*T {
            return self.ptr;
        }

        pub fn clone(self: Self) Self {
            if (self.ptr) |p| retain(p);
            return .{ .ptr = self.ptr };
        }

        pub fn take(self: *Self) ?*T {
            const out = self.ptr;
            self.ptr = null;
            return out;
        }

        pub fn move(self: *Self) Self {
            return fromOwned(self.take());
        }

        pub fn reset(self: *Self, raw: ?*T) void {
            if (self.ptr) |p| release(p);
            self.ptr = raw;
        }

        pub fn resetRetained(self: *Self, raw: *T) void {
            retain(raw);
            if (self.ptr) |p| release(p);
            self.ptr = raw;
        }

        pub fn deinit(self: *Self) void {
            self.reset(null);
        }
    };
}

/// RAII wrapper for COM BSTR allocations.
pub const Bstr = struct {
    raw: sdk.BSTR = null,

    pub fn fromOwned(raw: sdk.BSTR) Bstr {
        return .{ .raw = raw };
    }

    pub fn fromUtf8(text: []const u8) !Bstr {
        var stack = std.heap.stackFallback(512, std.heap.c_allocator);
        const allocator = stack.get();
        const utf16 = try std.unicode.utf8ToUtf16LeAlloc(allocator, text);
        defer allocator.free(utf16);
        const value = sdk.SysAllocStringLen(utf16.ptr, @intCast(utf16.len));
        if (value == null) return error.OutOfMemory;
        return .{ .raw = value };
    }

    pub fn slice(self: Bstr) []const u16 {
        if (self.raw == null) return &.{};
        return self.raw[0..sdk.SysStringLen(self.raw)];
    }

    pub fn deinit(self: *Bstr) void {
        if (self.raw != null) {
            sdk.SysFreeString(self.raw);
            self.raw = null;
        }
    }
};

/// RAII wrapper for COM VARIANT values.
pub const Variant = struct {
    raw: sdk.VARIANT = .{},

    pub fn initI4(value: i32) Variant {
        return .{ .raw = .{ .vt = sdk.VT_I4, .data = .{ .lVal = value } } };
    }

    pub fn initBool(value: bool) Variant {
        return .{ .raw = .{ .vt = sdk.VT_BOOL, .data = .{ .boolVal = if (value) sdk.VARIANT_TRUE else sdk.VARIANT_FALSE } } };
    }

    pub fn vt(self: Variant) u16 {
        return self.raw.vt;
    }

    pub fn boolVal(self: Variant) ?bool {
        if (self.raw.vt != sdk.VT_BOOL) return null;
        return self.raw.data.boolVal != sdk.VARIANT_FALSE;
    }

    pub fn i32SafeArray(self: Variant) ?[*c]sdk.SAFEARRAY {
        if (self.raw.vt != (sdk.VT_ARRAY | sdk.VT_I4)) return null;
        return self.raw.data.parray;
    }

    pub fn deinit(self: *Variant) void {
        _ = sdk.VariantClear(&self.raw);
    }
};

/// Non-owning VARIANT view referencing an externally managed BSTR (intentionally has no `deinit`).
pub const BorrowedVariant = struct {
    raw: sdk.VARIANT = .{},

    pub fn fromBstr(bstr: sdk.BSTR) BorrowedVariant {
        return .{ .raw = .{ .vt = sdk.VT_BSTR, .data = .{ .bstrVal = bstr } } };
    }
};

/// RAII wrapper and locked slice guard for COM SAFEARRAY instances.
pub const SafeArray = struct {
    raw: [*c]sdk.SAFEARRAY = null,

    pub const I32Access = struct {
        raw: [*c]sdk.SAFEARRAY = null,
        items: []const i32 = &.{},

        pub fn deinit(self: *I32Access) void {
            if (self.raw != null) {
                _ = sdk.SafeArrayUnaccessData(self.raw);
                self.raw = null;
            }
            self.items = &.{};
        }
    };

    pub fn fromOwned(raw: [*c]sdk.SAFEARRAY) SafeArray {
        return .{ .raw = raw };
    }

    pub fn accessI32(raw: [*c]sdk.SAFEARRAY) !I32Access {
        if (raw == null) return .{};
        if (sdk.SafeArrayGetDim(raw) != 1 or sdk.SafeArrayGetElemsize(raw) != @sizeOf(i32))
            return error.InvalidAutomationIdentity;
        var first: i32 = 0;
        var last: i32 = 0;
        try check(sdk.SafeArrayGetLBound(raw, 1, &first));
        try check(sdk.SafeArrayGetUBound(raw, 1, &last));
        if (last < first) return .{};
        const len: usize = @intCast(@as(i64, last) - first + 1);
        if (len > 1024) return error.InvalidAutomationIdentity;
        var bytes: ?*anyopaque = null;
        try check(sdk.SafeArrayAccessData(raw, &bytes));
        errdefer _ = sdk.SafeArrayUnaccessData(raw);
        const data: [*]const i32 = @ptrCast(@alignCast(bytes orelse return error.InvalidAutomationIdentity));
        return .{ .raw = raw, .items = data[0..len] };
    }

    pub fn deinit(self: *SafeArray) void {
        if (self.raw != null) {
            _ = sdk.SafeArrayDestroy(self.raw);
            self.raw = null;
        }
    }
};

/// RAII wrapper for WinHTTP session, connection, and request handles.
pub const WinHttpHandle = struct {
    raw: ?sdk.HINTERNET = null,

    pub fn fromOwned(raw: ?sdk.HINTERNET) WinHttpHandle {
        return .{ .raw = raw };
    }

    pub fn get(self: WinHttpHandle) ?sdk.HINTERNET {
        return self.raw;
    }

    pub fn take(self: *WinHttpHandle) ?sdk.HINTERNET {
        const out = self.raw;
        self.raw = null;
        return out;
    }

    pub fn reset(self: *WinHttpHandle, next: ?sdk.HINTERNET) void {
        if (self.raw) |handle| _ = sdk.WinHttpCloseHandle(handle);
        self.raw = next;
    }

    pub fn deinit(self: *WinHttpHandle) void {
        self.reset(null);
    }
};

pub fn get(comptime T: type, comptime method: []const u8, instance: anytype, arguments: anytype) !T {
    var out = std.mem.zeroes(T);
    try check(call(method, instance, arguments ++ .{&out}));
    return out;
}

pub fn objectOrNull(comptime T: type, comptime method: []const u8, instance: anytype, arguments: anytype) !?*T {
    return try get([*c]T, method, instance, arguments);
}

pub fn object(comptime T: type, comptime method: []const u8, instance: anytype, arguments: anytype) !*T {
    return (try objectOrNull(T, method, instance, arguments)) orelse error.AutomationUnavailable;
}

pub fn objectOrNullPtr(comptime T: type, comptime method: []const u8, instance: anytype, arguments: anytype) !ComPtr(T) {
    return ComPtr(T).fromOwned(try objectOrNull(T, method, instance, arguments));
}

pub fn objectPtr(comptime T: type, comptime method: []const u8, instance: anytype, arguments: anytype) !ComPtr(T) {
    return ComPtr(T).fromOwned(try object(T, method, instance, arguments));
}

pub fn integerConditionPtr(client: *Automation, property: i32, value: i32) !ComPtr(Condition) {
    return ComPtr(Condition).fromOwned(try integerCondition(client, property, value));
}

pub fn booleanConditionPtr(client: *Automation, property: i32) !ComPtr(Condition) {
    return ComPtr(Condition).fromOwned(try booleanCondition(client, property));
}

pub fn booleanConditionValuePtr(client: *Automation, property: i32, value: bool) !ComPtr(Condition) {
    return ComPtr(Condition).fromOwned(try booleanConditionValue(client, property, value));
}

/// Wraps `base` in `base AND (IsEnabled == true) AND (IsOffscreen == false)` so UIA filters disabled/offscreen nodes server-side.
pub fn enabledVisibleConditionPtr(client: *Automation, base: *Condition) !ComPtr(Condition) {
    var enabled = try booleanConditionValuePtr(client, sdk.UIA_IsEnabledPropertyId, true);
    defer enabled.deinit();
    var onscreen = try booleanConditionValuePtr(client, sdk.UIA_IsOffscreenPropertyId, false);
    defer onscreen.deinit();
    var visible = try objectPtr(Condition, "CreateAndCondition", client, .{ enabled.get().?, onscreen.get().? });
    defer visible.deinit();
    return objectPtr(Condition, "CreateAndCondition", client, .{ base, visible.get().? });
}

pub fn textConditionPtr(client: *Automation, property: i32, text: []const u8) !ComPtr(Condition) {
    return ComPtr(Condition).fromOwned(try textCondition(client, property, text));
}

pub fn cacheRequestWithPatternsPtr(client: *Automation, properties: []const i32, patterns: []const i32) !ComPtr(CacheRequest) {
    return ComPtr(CacheRequest).fromOwned(try cacheRequestWithPatterns(client, properties, patterns));
}

pub fn flag(comptime method: []const u8, element: *Element) !bool {
    return try get(sdk.BOOL, method, element, .{}) != sdk.FALSE;
}

pub fn string(allocator: std.mem.Allocator, comptime method: []const u8, instance: anytype) ![]const u8 {
    var value = Bstr.fromOwned(try get(sdk.BSTR, method, instance, .{}));
    defer value.deinit();
    const utf16 = value.slice();
    if (utf16.len == 0) return "";
    return std.unicode.utf16LeToUtf8Alloc(allocator, utf16) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidElementText,
    };
}

pub fn integerCondition(client: *Automation, property: i32, value: i32) !*Condition {
    return object(Condition, "CreatePropertyCondition", client, .{ property, Variant.initI4(value).raw });
}

pub fn booleanConditionValue(client: *Automation, property: i32, value: bool) !*Condition {
    return object(Condition, "CreatePropertyCondition", client, .{ property, Variant.initBool(value).raw });
}

pub fn booleanCondition(client: *Automation, property: i32) !*Condition {
    return booleanConditionValue(client, property, true);
}

pub fn textCondition(client: *Automation, property: i32, text: []const u8) !*Condition {
    var value = try Bstr.fromUtf8(text);
    defer value.deinit();
    return object(Condition, "CreatePropertyCondition", client, .{ property, BorrowedVariant.fromBstr(value.raw).raw });
}

pub fn cacheRequest(client: *Automation, properties: []const i32) !*CacheRequest {
    return cacheRequestWithPatterns(client, properties, &.{});
}

pub fn cacheRequestWithPatterns(client: *Automation, properties: []const i32, patterns: []const i32) !*CacheRequest {
    var request = try objectPtr(CacheRequest, "CreateCacheRequest", client, .{});
    errdefer request.deinit();
    for (properties) |property| {
        try check(call("AddProperty", request.get().?, .{property}));
    }
    for (patterns) |pattern_id| {
        try check(call("AddPattern", request.get().?, .{pattern_id}));
    }
    return request.take().?;
}

fn pattern(comptime T: type, element: *Element, id: i32, iid: *const sdk.GUID) !ComPtr(T) {
    var out: ?*anyopaque = null;
    const hr = call("GetCurrentPatternAs", element, .{ id, iid, &out });
    if (hr == sdk.E_NOINTERFACE or @as(u32, @bitCast(hr)) == sdk.UIA_E_NOTSUPPORTED) return .{};
    try check(hr);
    return ComPtr(T).fromOwned(@ptrCast(@alignCast(out)));
}

fn cachedPattern(comptime T: type, element: *Element, id: i32, iid: *const sdk.GUID) !ComPtr(T) {
    var out: ?*anyopaque = null;
    const hr = call("GetCachedPatternAs", element, .{ id, iid, &out });
    if (hr == sdk.E_NOINTERFACE or @as(u32, @bitCast(hr)) == sdk.UIA_E_NOTSUPPORTED) return .{};
    try check(hr);
    return ComPtr(T).fromOwned(@ptrCast(@alignCast(out)));
}

fn ResolvedPattern(comptime T: type) type {
    return struct {
        ptr: ComPtr(T) = .{},
        from_cache: bool = false,

        fn deinit(self: *@This()) void {
            self.ptr.deinit();
        }
    };
}

fn cachedOrLivePattern(comptime T: type, element: *Element, id: i32, iid: *const sdk.GUID, comptime use_cache: bool) !ResolvedPattern(T) {
    if (use_cache) {
        if (cachedPattern(T, element, id, iid)) |owned| {
            return .{ .ptr = owned, .from_cache = true };
        } else |err| {
            if (err != error.CachePropertyNotRequested) return err;
        }
    }
    return .{ .ptr = try pattern(T, element, id, iid), .from_cache = false };
}

pub fn addressCached(allocator: std.mem.Allocator, element: *Element) ![]const u8 {
    var resolved = try cachedOrLivePattern(sdk.IUIAutomationValuePattern, element, sdk.UIA_ValuePatternId, &value_iid, true);
    defer resolved.deinit();
    const ptr = resolved.ptr.get() orelse return error.StaleAddress;
    return if (resolved.from_cache)
        string(allocator, "get_CachedValue", ptr)
    else
        string(allocator, "get_CurrentValue", ptr);
}

fn editableWith(element: *Element, comptime use_cache: bool) !bool {
    var resolved = try cachedOrLivePattern(sdk.IUIAutomationValuePattern, element, sdk.UIA_ValuePatternId, &value_iid, use_cache);
    defer resolved.deinit();
    if (resolved.ptr.get()) |ptr| {
        const ro = if (resolved.from_cache)
            get(sdk.BOOL, "get_CachedIsReadOnly", ptr, .{}) catch |err| blk: {
                if (err != error.CachePropertyNotRequested) return err;
                break :blk try get(sdk.BOOL, "get_CurrentIsReadOnly", ptr, .{});
            }
        else
            try get(sdk.BOOL, "get_CurrentIsReadOnly", ptr, .{});
        return ro == sdk.FALSE;
    }
    return editableViaTextPattern(element, resolved.from_cache);
}

pub fn editable(element: *Element) !bool {
    return editableWith(element, false);
}

pub fn editableCached(element: *Element) !bool {
    return editableWith(element, true);
}

fn editableViaTextPattern(element: *Element, use_cache: bool) !bool {
    var resolved = if (use_cache)
        try cachedOrLivePattern(sdk.IUIAutomationTextPattern, element, sdk.UIA_TextPatternId, &text_iid, true)
    else
        try cachedOrLivePattern(sdk.IUIAutomationTextPattern, element, sdk.UIA_TextPatternId, &text_iid, false);
    defer resolved.deinit();
    const text_ptr = resolved.ptr.get() orelse return false;
    var range = try objectOrNullPtr(sdk.IUIAutomationTextRange, "get_DocumentRange", text_ptr, .{});
    defer range.deinit();
    const range_ptr = range.get() orelse return false;
    var attribute: Variant = .{};
    defer attribute.deinit();
    try check(call("GetAttributeValue", range_ptr, .{ sdk.UIA_IsReadOnlyAttributeId, &attribute.raw }));
    return attribute.boolVal() == false;
}

pub const Invoker = union(enum) {
    invoke: ComPtr(sdk.IUIAutomationInvokePattern),
    legacy: ComPtr(sdk.IUIAutomationLegacyIAccessiblePattern),

    pub fn deinit(self: *Invoker) void {
        switch (self.*) {
            inline else => |*ptr| ptr.deinit(),
        }
    }

    /// Preserved compatibility alias for integration tests holding a const `Invoker`.
    pub fn releasePattern(self: Invoker) void {
        var owned = self;
        owned.deinit();
    }

    pub fn operate(self: Invoker) !void {
        try check(switch (self) {
            .invoke => |ptr| call("Invoke", ptr.get().?, .{}),
            .legacy => |ptr| call("DoDefaultAction", ptr.get().?, .{}),
        });
    }
};

fn invokerWith(element: *Element, comptime use_cache: bool) !?Invoker {
    // Always resolve InvokePattern before falling back to LegacyIAccessiblePattern.
    var native = try cachedOrLivePattern(sdk.IUIAutomationInvokePattern, element, sdk.UIA_InvokePatternId, &invoke_iid, use_cache);
    if (native.ptr.get() != null) return .{ .invoke = native.ptr };

    var legacy = try cachedOrLivePattern(sdk.IUIAutomationLegacyIAccessiblePattern, element, sdk.UIA_LegacyIAccessiblePatternId, &legacy_iid, use_cache);
    errdefer legacy.deinit();
    const ptr = legacy.ptr.get() orelse return null;
    const role = if (legacy.from_cache)
        get(sdk.DWORD, "get_CachedRole", ptr, .{}) catch |err| blk: {
            if (err != error.CachePropertyNotRequested) return err;
            break :blk try get(sdk.DWORD, "get_CurrentRole", ptr, .{});
        }
    else
        try get(sdk.DWORD, "get_CurrentRole", ptr, .{});
    if (role != sdk.ROLE_SYSTEM_PUSHBUTTON) {
        legacy.deinit();
        return null;
    }
    return .{ .legacy = legacy.ptr };
}

pub fn invoker(element: *Element) !?Invoker {
    return invokerWith(element, false);
}

pub fn invokerCached(element: *Element) !?Invoker {
    return invokerWith(element, true);
}
