const std = @import("std");
const spec_constants = @import("spec_constants");
const domain = @import("domain");

pub const core = @import("win_abi_core");
pub const sdk = core.uia;

pub fn isWindowAlive(hwnd: usize) bool {
    if (hwnd == 0) return false;
    return core.IsWindow(@ptrFromInt(hwnd)) != core.FALSE;
}

pub const Automation = sdk.IUIAutomation;
pub const Element = sdk.IUIAutomationElement;
pub const Walker = sdk.IUIAutomationTreeWalker;
pub const Condition = sdk.IUIAutomationCondition;
pub const CacheRequest = sdk.IUIAutomationCacheRequest;
pub const Elements = sdk.IUIAutomationElementArray;
pub const Point = core.POINT;

pub fn windowProcessId(hwnd: usize) u32 {
    var pid: u32 = 0;
    _ = core.GetWindowThreadProcessId(@ptrFromInt(hwnd), &pid);
    return pid;
}

pub fn queryProcessBrowserBuf(allocator: std.mem.Allocator, pid: u32, out_buf: *[spec_constants.max_browser_name_bytes]u8) ![]const u8 {
    if (pid == 0) return error.WindowUnavailable;
    var stack_path: [1024]u16 = undefined;
    var heap_path: ?[]u16 = null;
    defer if (heap_path) |buf| allocator.free(buf);
    const path = (try core.queryProcessImageNameW(allocator, pid, &stack_path, &heap_path)) orelse return error.BrowserUnavailable;
    return domain.browser.fromExecutablePathUtf16(path, out_buf, false) orelse return error.BrowserUnavailable;
}

// Values are the DEFINE_GUID constants in uiautomationclient.h.
fn guid(a: u32, b: u16, c: u16, d: [8]u8) sdk.GUID {
    return .{ .Data1 = a, .Data2 = b, .Data3 = c, .Data4 = d };
}
const automation8_class = guid(0xe22ad333, 0xb25f, 0x460c, .{ 0x83, 0xd0, 0x05, 0x81, 0x10, 0x73, 0x95, 0xc9 });
const automation2_iid = guid(0x34723aff, 0x0c9d, 0x49d0, .{ 0x98, 0x96, 0x7a, 0xb5, 0x2d, 0xf8, 0xcd, 0x8a });
const value_iid = guid(0xa94cd8b1, 0x0844, 0x4cd6, .{ 0x9d, 0x2d, 0x64, 0x05, 0x37, 0xab, 0x39, 0xe9 });
const text_iid = guid(0x32eba289, 0x3583, 0x42c9, .{ 0x9c, 0x59, 0x3b, 0x6d, 0x9a, 0x1e, 0x9b, 0x6a });
const invoke_iid = guid(0xfb377fbe, 0x8ea6, 0x46d5, .{ 0x9c, 0x73, 0x64, 0x99, 0x64, 0x2d, 0x30, 0x59 });
const legacy_iid = guid(0x828055ad, 0x355b, 0x4435, .{ 0x86, 0xd5, 0x3b, 0x51, 0xc1, 0x4a, 0x9b, 0x1b });

pub const uia_timeout_ms: sdk.DWORD = spec_constants.uia_timeout_ms;

/// Acquires COM/MTA and `IUIAutomation2` with strict 2-second Connection/Transaction timeouts.
/// Fails explicitly if `IUIAutomation2` or timeout configuration is unavailable.
pub fn acquire() !*Automation {
    try check(core.CoInitializeEx(null, core.COINIT_MULTITHREADED));
    errdefer core.CoUninitialize();
    var out: ?*anyopaque = null;
    try check(core.CoCreateInstance(&automation8_class, null, core.CLSCTX_INPROC_SERVER, &automation2_iid, &out));
    const ptr = out orelse return error.AutomationUnavailable;
    const auto2: *sdk.IUIAutomation2 = @ptrCast(@alignCast(ptr));
    const base: *Automation = @ptrCast(@alignCast(ptr));
    errdefer release(base);
    const set_conn = auto2.lpVtbl.put_ConnectionTimeout orelse return error.AutomationUnavailable;
    const set_tx = auto2.lpVtbl.put_TransactionTimeout orelse return error.AutomationUnavailable;
    try check(set_conn(auto2, uia_timeout_ms));
    try check(set_tx(auto2, uia_timeout_ms));
    return base;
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
    return switch (hr) {
        sdk.E_OUTOFMEMORY => error.OutOfMemory,
        sdk.UIA_E_ELEMENTNOTAVAILABLE => error.ElementNotAvailable,
        sdk.UIA_E_ELEMENTNOTENABLED => error.ElementNotEnabled,
        sdk.UIA_E_INVALIDOPERATION => error.InvalidAutomationOperation,
        sdk.UIA_E_TIMEOUT => error.AutomationTimeout,
        sdk.E_ACCESSDENIED => error.AccessDenied,
        sdk.E_INVALIDARG => error.InvalidAutomationArg,
        sdk.RPC_E_DISCONNECTED, sdk.RPC_S_SERVER_UNAVAILABLE, sdk.CO_E_OBJNOTCONNECTED => error.AutomationDisconnected,
        else => error.AutomationUnavailable,
    };
}

/// Checks a cached UIA getter HRESULT, mapping `E_INVALIDARG` to `error.CachePropertyNotRequested`
/// without conflating non-cache argument errors from `ElementFromHandle` / `SafeArray*`.
pub fn checkCached(hr: sdk.HRESULT) !void {
    if (hr == sdk.E_INVALIDARG) return error.CachePropertyNotRequested;
    return check(hr);
}

pub fn call(comptime method: []const u8, instance: anytype, arguments: anytype) sdk.HRESULT {
    const func = @field(instance.lpVtbl.*, method) orelse return sdk.E_NOINTERFACE;
    return @call(.auto, func, .{instance} ++ arguments);
}

pub fn release(instance: anytype) void {
    if (instance.lpVtbl.*.Release) |f| _ = f(instance);
}

pub fn retain(instance: anytype) void {
    if (instance.lpVtbl.*.AddRef) |f| _ = f(instance);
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

pub fn get(comptime T: type, comptime method: []const u8, instance: anytype, arguments: anytype) !T {
    var out = std.mem.zeroes(T);
    const hr = call(method, instance, arguments ++ .{&out});
    if (comptime std.mem.startsWith(u8, method, "get_Cached") or std.mem.startsWith(u8, method, "GetCached")) {
        try checkCached(hr);
    } else {
        try check(hr);
    }
    return out;
}

pub fn objectOrNull(comptime T: type, comptime method: []const u8, instance: anytype, arguments: anytype) !ComPtr(T) {
    return ComPtr(T).fromOwned(try get([*c]T, method, instance, arguments));
}

pub fn object(comptime T: type, comptime method: []const u8, instance: anytype, arguments: anytype) !ComPtr(T) {
    const raw: ?*T = try get([*c]T, method, instance, arguments);
    return ComPtr(T).fromOwned(raw orelse return error.AutomationUnavailable);
}

pub fn integerCondition(client: *Automation, property: i32, value: i32) !ComPtr(Condition) {
    return object(Condition, "CreatePropertyCondition", client, .{ property, Variant.initI4(value).raw });
}

pub fn booleanConditionValue(client: *Automation, property: i32, value: bool) !ComPtr(Condition) {
    return object(Condition, "CreatePropertyCondition", client, .{ property, Variant.initBool(value).raw });
}

pub fn booleanCondition(client: *Automation, property: i32) !ComPtr(Condition) {
    return booleanConditionValue(client, property, true);
}

/// Wraps `base` in `base AND (IsEnabled == true) AND (IsOffscreen == false)` so UIA filters disabled/offscreen nodes server-side.
pub fn enabledVisibleCondition(client: *Automation, base: *Condition) !ComPtr(Condition) {
    var enabled = try booleanConditionValue(client, sdk.UIA_IsEnabledPropertyId, true);
    defer enabled.deinit();
    var onscreen = try booleanConditionValue(client, sdk.UIA_IsOffscreenPropertyId, false);
    defer onscreen.deinit();
    var visible = try object(Condition, "CreateAndCondition", client, .{ enabled.get().?, onscreen.get().? });
    defer visible.deinit();
    return object(Condition, "CreateAndCondition", client, .{ base, visible.get().? });
}

pub fn textCondition(client: *Automation, property: i32, text: []const u8) !ComPtr(Condition) {
    var value = try Bstr.fromUtf8(text);
    defer value.deinit();
    return object(Condition, "CreatePropertyCondition", client, .{ property, BorrowedVariant.fromBstr(value.raw).raw });
}

pub fn cacheRequestWithPatterns(client: *Automation, properties: []const i32, patterns: []const i32) !ComPtr(CacheRequest) {
    var request = try object(CacheRequest, "CreateCacheRequest", client, .{});
    errdefer request.deinit();
    for (properties) |property| {
        try check(call("AddProperty", request.get().?, .{property}));
    }
    for (patterns) |pattern_id| {
        try check(call("AddPattern", request.get().?, .{pattern_id}));
    }
    return request.move();
}

pub fn flag(comptime method: []const u8, element: *Element) !bool {
    return try get(sdk.BOOL, method, element, .{}) != sdk.FALSE;
}

pub fn isEnabledOnscreenCached(element: *Element) !bool {
    return (try flag("get_CachedIsEnabled", element)) and !(try flag("get_CachedIsOffscreen", element));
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

fn queryPattern(comptime T: type, comptime method: []const u8, element: *Element, id: i32, iid: *const sdk.GUID) !ComPtr(T) {
    var out: ?*anyopaque = null;
    const hr = call(method, element, .{ id, iid, &out });
    if (hr == sdk.E_NOINTERFACE or hr == sdk.UIA_E_NOTSUPPORTED) return .{};
    if (comptime std.mem.eql(u8, method, "GetCachedPatternAs")) {
        try checkCached(hr);
    } else {
        try check(hr);
    }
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

fn cachedOrLivePattern(comptime T: type, element: *Element, id: i32, iid: *const sdk.GUID, use_cache: bool) !ResolvedPattern(T) {
    if (use_cache) {
        if (queryPattern(T, "GetCachedPatternAs", element, id, iid)) |owned| {
            return .{ .ptr = owned, .from_cache = true };
        } else |err| {
            if (err != error.CachePropertyNotRequested) return err;
        }
    }
    return .{ .ptr = try queryPattern(T, "GetCurrentPatternAs", element, id, iid), .from_cache = false };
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

fn cachedOrCurrentGet(
    comptime T: type,
    comptime cached_method: []const u8,
    comptime current_method: []const u8,
    ptr: anytype,
    from_cache: bool,
) !T {
    if (from_cache) {
        return get(T, cached_method, ptr, .{}) catch |err| {
            if (err != error.CachePropertyNotRequested) return err;
            return get(T, current_method, ptr, .{});
        };
    }
    return get(T, current_method, ptr, .{});
}

pub fn editableCached(element: *Element) !bool {
    var resolved = try cachedOrLivePattern(sdk.IUIAutomationValuePattern, element, sdk.UIA_ValuePatternId, &value_iid, true);
    defer resolved.deinit();
    if (resolved.ptr.get()) |ptr| {
        const ro = try cachedOrCurrentGet(sdk.BOOL, "get_CachedIsReadOnly", "get_CurrentIsReadOnly", ptr, resolved.from_cache);
        return ro == sdk.FALSE;
    }
    return editableViaTextPattern(element, resolved.from_cache);
}

fn textRangeEndpointEditable(
    range_ptr: *sdk.IUIAutomationTextRange,
    move_endpoint: sdk.TextPatternRangeEndpoint,
    target_endpoint: sdk.TextPatternRangeEndpoint,
) !bool {
    if (range_ptr.lpVtbl.Clone == null or range_ptr.lpVtbl.MoveEndpointByRange == null) return false;
    var cloned = try objectOrNull(sdk.IUIAutomationTextRange, "Clone", range_ptr, .{});
    defer cloned.deinit();
    const clone_ptr = cloned.get() orelse return false;
    const move_hr = call("MoveEndpointByRange", clone_ptr, .{ move_endpoint, range_ptr, target_endpoint });
    if (move_hr < 0) {
        if (move_hr == sdk.E_NOTIMPL or move_hr == sdk.E_INVALIDARG or move_hr == sdk.E_NOINTERFACE) return false;
        check(move_hr) catch |err| {
            if (isTransientElementError(err)) return false;
            return err;
        };
    }
    var attr: Variant = .{};
    defer attr.deinit();
    try check(call("GetAttributeValue", clone_ptr, .{ sdk.UIA_IsReadOnlyAttributeId, &attr.raw }));
    return attr.boolVal() == false;
}

fn editableViaTextPattern(element: *Element, use_cache: bool) !bool {
    var resolved = try cachedOrLivePattern(sdk.IUIAutomationTextPattern, element, sdk.UIA_TextPatternId, &text_iid, use_cache);
    defer resolved.deinit();
    const text_ptr = resolved.ptr.get() orelse return false;
    var range = try objectOrNull(sdk.IUIAutomationTextRange, "get_DocumentRange", text_ptr, .{});
    defer range.deinit();
    const range_ptr = range.get() orelse return false;
    var attribute: Variant = .{};
    defer attribute.deinit();
    try check(call("GetAttributeValue", range_ptr, .{ sdk.UIA_IsReadOnlyAttributeId, &attribute.raw }));
    if (attribute.boolVal()) |is_ro| return !is_ro;
    // Mixed read-only attributes (VT_UNKNOWN / ReservedMixedAttributeValue, e.g. custom emoji <img>
    // mixed with editable text in YouTube live chat): probe degenerate end/start endpoints strictly.
    if (attribute.raw.vt == sdk.VT_UNKNOWN) {
        if (try textRangeEndpointEditable(range_ptr, sdk.TextPatternRangeEndpoint_Start, sdk.TextPatternRangeEndpoint_End)) return true;
        if (try textRangeEndpointEditable(range_ptr, sdk.TextPatternRangeEndpoint_End, sdk.TextPatternRangeEndpoint_Start)) return true;
    }
    return false;
}

pub const Invoker = union(enum) {
    invoke: ComPtr(sdk.IUIAutomationInvokePattern),
    legacy: ComPtr(sdk.IUIAutomationLegacyIAccessiblePattern),

    pub fn deinit(self: *Invoker) void {
        switch (self.*) {
            inline else => |*ptr| ptr.deinit(),
        }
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
    const role = try cachedOrCurrentGet(sdk.DWORD, "get_CachedRole", "get_CurrentRole", ptr, legacy.from_cache);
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
