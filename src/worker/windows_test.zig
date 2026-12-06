//! Level-7 COM / UIA wrapper unit tests extracted from `windows.zig`.
const std = @import("std");
const win = @import("windows.zig");
const sdk = win.sdk;
const Element = win.Element;
const Variant = win.Variant;
const BorrowedVariant = win.BorrowedVariant;
const ComPtr = win.ComPtr;

test "Win32 accepts opaque handle values with low bits set" {
    const raw: usize = 2;
    const hwnd: sdk.HWND = @ptrFromInt(raw);
    try std.testing.expectEqual(raw, @intFromPtr(hwnd));
    _ = win.core.IsWindow(hwnd);
    _ = win.windowProcessId(raw);
}

test "TextPattern is editable only when IsReadOnly is explicitly false" {
    const Provider = struct {
        const Observation = enum { editable, read_only, unsupported, mixed, no_range, no_pattern, failure };
        threadlocal var observation: Observation = .editable;
        threadlocal var text_releases: usize = 0;
        threadlocal var range_releases: usize = 0;
        var element_methods: sdk.IUIAutomationElementVtbl = .{ .GetCurrentPatternAs = patternAs, .GetCachedPatternAs = patternAs };
        var text_methods: sdk.IUIAutomationTextPatternVtbl = .{ .get_DocumentRange = getRange, .Release = releaseText };
        var range_methods: sdk.IUIAutomationTextRangeVtbl = .{ .GetAttributeValue = getAttribute, .Release = releaseRange };
        var element: Element = .{ .lpVtbl = &element_methods };
        var text: sdk.IUIAutomationTextPattern = .{ .lpVtbl = &text_methods };
        var range: sdk.IUIAutomationTextRange = .{ .lpVtbl = &range_methods };

        fn patternAs(_: [*c]Element, id: sdk.PATTERNID, _: [*c]const sdk.IID, out: [*c]?*anyopaque) callconv(.c) sdk.HRESULT {
            if (id != sdk.UIA_TextPatternId or observation == .no_pattern) return sdk.E_NOINTERFACE;
            out[0] = &text;
            return sdk.S_OK;
        }

        fn getRange(_: [*c]sdk.IUIAutomationTextPattern, out: [*c][*c]sdk.IUIAutomationTextRange) callconv(.c) sdk.HRESULT {
            out[0] = if (observation == .no_range) null else &range;
            return sdk.S_OK;
        }

        fn getAttribute(_: [*c]sdk.IUIAutomationTextRange, id: sdk.TEXTATTRIBUTEID, out: [*c]sdk.VARIANT) callconv(.c) sdk.HRESULT {
            if (id != sdk.UIA_IsReadOnlyAttributeId or observation == .failure) return sdk.E_FAIL;
            out[0] = .{};
            switch (observation) {
                .editable, .read_only => {
                    out[0].vt = sdk.VT_BOOL;
                    out[0].data = .{ .boolVal = if (observation == .editable) sdk.VARIANT_FALSE else sdk.VARIANT_TRUE };
                },
                .unsupported => out[0].vt = sdk.VT_EMPTY,
                .mixed => out[0].vt = sdk.VT_UNKNOWN,
                else => unreachable,
            }
            return sdk.S_OK;
        }

        fn releaseText(_: [*c]sdk.IUIAutomationTextPattern) callconv(.c) sdk.ULONG {
            text_releases += 1;
            return 0;
        }

        fn releaseRange(_: [*c]sdk.IUIAutomationTextRange) callconv(.c) sdk.ULONG {
            range_releases += 1;
            return 0;
        }
    };

    for (std.enums.values(Provider.Observation)) |observation| {
        Provider.observation = observation;
        Provider.text_releases = 0;
        Provider.range_releases = 0;
        if (observation == .failure) {
            try std.testing.expectError(error.AutomationUnavailable, win.editableCached(&Provider.element));
        } else {
            try std.testing.expectEqual(observation == .editable, try win.editableCached(&Provider.element));
        }
        try std.testing.expectEqual(@as(usize, @intFromBool(observation != .no_pattern)), Provider.text_releases);
        try std.testing.expectEqual(@as(usize, @intFromBool(observation != .no_pattern and observation != .no_range)), Provider.range_releases);
    }
}

test "Invoke takes precedence and LegacyIAccessible acts only for the button role" {
    const Provider = struct {
        threadlocal var allow_invoke: bool = true;
        threadlocal var role: sdk.DWORD = sdk.ROLE_SYSTEM_PUSHBUTTON;
        threadlocal var invokes: usize = 0;
        threadlocal var defaults: usize = 0;
        threadlocal var releases: usize = 0;
        var button_methods: sdk.IUIAutomationInvokePatternVtbl = .{ .Invoke = invoke, .Release = releaseInvoke };
        var legacy_methods: sdk.IUIAutomationLegacyIAccessiblePatternVtbl = .{
            .get_CurrentRole = getRole,
            .DoDefaultAction = doDefault,
            .Release = releaseLegacy,
        };
        var button: sdk.IUIAutomationInvokePattern = .{ .lpVtbl = &button_methods };
        var legacy: sdk.IUIAutomationLegacyIAccessiblePattern = .{ .lpVtbl = &legacy_methods };

        fn patternAs(_: [*c]Element, kind: sdk.PATTERNID, _: [*c]const sdk.IID, result: [*c]?*anyopaque) callconv(.c) sdk.HRESULT {
            result[0] = switch (kind) {
                sdk.UIA_InvokePatternId => if (allow_invoke) &button else return sdk.E_NOINTERFACE,
                sdk.UIA_LegacyIAccessiblePatternId => &legacy,
                else => return sdk.E_NOINTERFACE,
            };
            return sdk.S_OK;
        }
        fn getRole(_: [*c]sdk.IUIAutomationLegacyIAccessiblePattern, out: [*c]sdk.DWORD) callconv(.c) sdk.HRESULT {
            out[0] = role;
            return sdk.S_OK;
        }
        fn invoke(_: [*c]sdk.IUIAutomationInvokePattern) callconv(.c) sdk.HRESULT {
            invokes += 1;
            return sdk.S_OK;
        }
        fn doDefault(_: [*c]sdk.IUIAutomationLegacyIAccessiblePattern) callconv(.c) sdk.HRESULT {
            defaults += 1;
            return sdk.S_OK;
        }
        fn releaseInvoke(_: [*c]sdk.IUIAutomationInvokePattern) callconv(.c) sdk.ULONG {
            releases += 1;
            return 0;
        }
        fn releaseLegacy(_: [*c]sdk.IUIAutomationLegacyIAccessiblePattern) callconv(.c) sdk.ULONG {
            releases += 1;
            return 0;
        }
    };
    var table: sdk.IUIAutomationElementVtbl = .{ .GetCurrentPatternAs = Provider.patternAs };
    var element: Element = .{ .lpVtbl = &table };
    var native = (try win.invoker(&element)).?;
    try native.operate();
    native.deinit();
    Provider.allow_invoke = false;
    var fallback = (try win.invoker(&element)).?;
    try fallback.operate();
    fallback.deinit();
    Provider.role = 42;
    try std.testing.expect((try win.invoker(&element)) == null);
    try std.testing.expectEqual(@as(usize, 1), Provider.invokes);
    try std.testing.expectEqual(@as(usize, 1), Provider.defaults);
    try std.testing.expectEqual(@as(usize, 3), Provider.releases);
}

test "invokerCached prefers live InvokePattern when cached InvokePattern is absent" {
    const Provider = struct {
        threadlocal var invokes: usize = 0;
        threadlocal var defaults: usize = 0;
        var button_methods: sdk.IUIAutomationInvokePatternVtbl = .{ .Invoke = invoke, .Release = releaseInvoke };
        var legacy_methods: sdk.IUIAutomationLegacyIAccessiblePatternVtbl = .{
            .get_CachedRole = getRole,
            .DoDefaultAction = doDefault,
            .Release = releaseLegacy,
        };
        var button: sdk.IUIAutomationInvokePattern = .{ .lpVtbl = &button_methods };
        var legacy: sdk.IUIAutomationLegacyIAccessiblePattern = .{ .lpVtbl = &legacy_methods };

        fn cachedPatternAs(_: [*c]Element, kind: sdk.PATTERNID, _: [*c]const sdk.IID, result: [*c]?*anyopaque) callconv(.c) sdk.HRESULT {
            return switch (kind) {
                sdk.UIA_InvokePatternId => sdk.E_INVALIDARG, // Not in cache
                sdk.UIA_LegacyIAccessiblePatternId => blk: {
                    result[0] = &legacy;
                    break :blk sdk.S_OK;
                },
                else => sdk.E_NOINTERFACE,
            };
        }
        fn currentPatternAs(_: [*c]Element, kind: sdk.PATTERNID, _: [*c]const sdk.IID, result: [*c]?*anyopaque) callconv(.c) sdk.HRESULT {
            result[0] = switch (kind) {
                sdk.UIA_InvokePatternId => &button,
                else => return sdk.E_NOINTERFACE,
            };
            return sdk.S_OK;
        }
        fn getRole(_: [*c]sdk.IUIAutomationLegacyIAccessiblePattern, out: [*c]sdk.DWORD) callconv(.c) sdk.HRESULT {
            out[0] = sdk.ROLE_SYSTEM_PUSHBUTTON;
            return sdk.S_OK;
        }
        fn invoke(_: [*c]sdk.IUIAutomationInvokePattern) callconv(.c) sdk.HRESULT {
            invokes += 1;
            return sdk.S_OK;
        }
        fn doDefault(_: [*c]sdk.IUIAutomationLegacyIAccessiblePattern) callconv(.c) sdk.HRESULT {
            defaults += 1;
            return sdk.S_OK;
        }
        fn releaseInvoke(_: [*c]sdk.IUIAutomationInvokePattern) callconv(.c) sdk.ULONG {
            return 0;
        }
        fn releaseLegacy(_: [*c]sdk.IUIAutomationLegacyIAccessiblePattern) callconv(.c) sdk.ULONG {
            return 0;
        }
    };
    var table: sdk.IUIAutomationElementVtbl = .{
        .GetCachedPatternAs = Provider.cachedPatternAs,
        .GetCurrentPatternAs = Provider.currentPatternAs,
    };
    var element: Element = .{ .lpVtbl = &table };
    var resolved = (try win.invokerCached(&element)).?;
    try resolved.operate();
    resolved.deinit();
    try std.testing.expectEqual(@as(usize, 1), Provider.invokes);
    try std.testing.expectEqual(@as(usize, 0), Provider.defaults);
}

test "V33 17B: invokerCached does not fall back to GetCurrentPatternAs on general E_FAIL" {
    const Provider = struct {
        threadlocal var live_calls: usize = 0;
        fn cachedPatternAs(_: [*c]Element, _: sdk.PATTERNID, _: [*c]const sdk.IID, _: [*c]?*anyopaque) callconv(.c) sdk.HRESULT {
            return sdk.E_FAIL;
        }
        fn currentPatternAs(_: [*c]Element, _: sdk.PATTERNID, _: [*c]const sdk.IID, _: [*c]?*anyopaque) callconv(.c) sdk.HRESULT {
            live_calls += 1;
            return sdk.S_OK;
        }
    };
    Provider.live_calls = 0;
    var table: sdk.IUIAutomationElementVtbl = .{
        .GetCachedPatternAs = Provider.cachedPatternAs,
        .GetCurrentPatternAs = Provider.currentPatternAs,
    };
    var element: Element = .{ .lpVtbl = &table };
    try std.testing.expectError(error.AutomationUnavailable, win.invokerCached(&element));
    try std.testing.expectEqual(@as(usize, 0), Provider.live_calls);
}

test "editableCached uses cached TextPattern without falling back to GetCurrentPatternAs" {
    const Provider = struct {
        threadlocal var cached_text_calls: usize = 0;
        threadlocal var live_calls: usize = 0;
        threadlocal var text_releases: usize = 0;
        threadlocal var range_releases: usize = 0;
        var text_methods: sdk.IUIAutomationTextPatternVtbl = .{ .get_DocumentRange = getRange, .Release = releaseText };
        var range_methods: sdk.IUIAutomationTextRangeVtbl = .{ .GetAttributeValue = getAttribute, .Release = releaseRange };
        var text: sdk.IUIAutomationTextPattern = .{ .lpVtbl = &text_methods };
        var range: sdk.IUIAutomationTextRange = .{ .lpVtbl = &range_methods };

        fn cachedPatternAs(_: [*c]Element, id: sdk.PATTERNID, _: [*c]const sdk.IID, out: [*c]?*anyopaque) callconv(.c) sdk.HRESULT {
            if (id == sdk.UIA_TextPatternId) {
                cached_text_calls += 1;
                out[0] = &text;
                return sdk.S_OK;
            }
            return sdk.E_NOINTERFACE;
        }
        fn currentPatternAs(_: [*c]Element, _: sdk.PATTERNID, _: [*c]const sdk.IID, _: [*c]?*anyopaque) callconv(.c) sdk.HRESULT {
            live_calls += 1;
            return sdk.E_FAIL;
        }
        fn getRange(_: [*c]sdk.IUIAutomationTextPattern, out: [*c][*c]sdk.IUIAutomationTextRange) callconv(.c) sdk.HRESULT {
            out[0] = &range;
            return sdk.S_OK;
        }
        fn getAttribute(_: [*c]sdk.IUIAutomationTextRange, _: sdk.TEXTATTRIBUTEID, out: [*c]sdk.VARIANT) callconv(.c) sdk.HRESULT {
            out[0] = Variant.initBool(false).raw;
            return sdk.S_OK;
        }
        fn releaseText(_: [*c]sdk.IUIAutomationTextPattern) callconv(.c) sdk.ULONG {
            text_releases += 1;
            return 0;
        }
        fn releaseRange(_: [*c]sdk.IUIAutomationTextRange) callconv(.c) sdk.ULONG {
            range_releases += 1;
            return 0;
        }
    };
    var table: sdk.IUIAutomationElementVtbl = .{
        .GetCachedPatternAs = Provider.cachedPatternAs,
        .GetCurrentPatternAs = Provider.currentPatternAs,
    };
    var element: Element = .{ .lpVtbl = &table };
    Provider.cached_text_calls = 0;
    Provider.live_calls = 0;
    Provider.text_releases = 0;
    Provider.range_releases = 0;
    try std.testing.expect(try win.editableCached(&element));
    try std.testing.expectEqual(@as(usize, 1), Provider.cached_text_calls);
    try std.testing.expectEqual(@as(usize, 0), Provider.live_calls);
    try std.testing.expectEqual(@as(usize, 1), Provider.text_releases);
    try std.testing.expectEqual(@as(usize, 1), Provider.range_releases);
}

test "check classifies key COM and UIA HRESULT failures" {
    try win.check(sdk.S_OK);
    try std.testing.expectError(error.OutOfMemory, win.check(sdk.E_OUTOFMEMORY));
    try std.testing.expectError(error.ElementNotAvailable, win.check(sdk.UIA_E_ELEMENTNOTAVAILABLE));
    try std.testing.expectError(error.AutomationTimeout, win.check(sdk.UIA_E_TIMEOUT));
    try std.testing.expectError(error.AccessDenied, win.check(sdk.E_ACCESSDENIED));
    try std.testing.expectError(error.AutomationDisconnected, win.check(sdk.RPC_E_DISCONNECTED));
    try std.testing.expectError(error.AutomationDisconnected, win.check(sdk.RPC_S_SERVER_UNAVAILABLE));
    try std.testing.expectError(error.AutomationDisconnected, win.check(sdk.CO_E_OBJNOTCONNECTED));
    try std.testing.expectError(error.AutomationUnavailable, win.check(@bitCast(@as(u32, 0x80004005))));
    try std.testing.expect(win.isTransientElementError(error.ElementNotAvailable));
    try std.testing.expect(win.isTransientElementError(error.InvalidElementText));
    try std.testing.expect(win.isTransientElementError(error.InvalidAutomationIdentity));
    try std.testing.expect(!win.isTransientElementError(error.OutOfMemory));
    try std.testing.expect(!win.isTransientElementError(error.AutomationTimeout));
    try std.testing.expect(!win.isTransientElementError(error.AutomationDisconnected));
    try std.testing.expect(!win.isTransientElementError(error.AccessDenied));
    try std.testing.expect(!win.isTransientElementError(error.AutomationUnavailable));
    try std.testing.expect(!@hasDecl(BorrowedVariant, "deinit"));
}

test "ComPtr manages COM retain, clone, take, reset, and deinit lifetimes" {
    const FakeObj = struct {
        const Self = @This();
        const ObjVtbl = struct {
            AddRef: ?*const fn (*Self) callconv(.c) sdk.ULONG,
            Release: ?*const fn (*Self) callconv(.c) sdk.ULONG,
        };
        lpVtbl: *const ObjVtbl,
        refs: usize = 0,
        fn retainSelf(ptr: *Self) callconv(.c) sdk.ULONG {
            ptr.refs += 1;
            return @intCast(ptr.refs);
        }
        fn releaseSelf(ptr: *Self) callconv(.c) sdk.ULONG {
            ptr.refs -= 1;
            return @intCast(ptr.refs);
        }
        const vtbl: ObjVtbl = .{ .AddRef = retainSelf, .Release = releaseSelf };
    };
    var obj: FakeObj = .{ .lpVtbl = &FakeObj.vtbl };
    {
        var a = ComPtr(FakeObj).initRetained(&obj);
        defer a.deinit();
        try std.testing.expectEqual(@as(usize, 1), obj.refs);
        var b = a.clone();
        defer b.deinit();
        try std.testing.expectEqual(@as(usize, 2), obj.refs);
        const taken = b.take();
        try std.testing.expectEqual(&obj, taken.?);
        try std.testing.expect(b.get() == null);
        // ComPtr take() transfer tested via explicit Release in windows_test.
        _ = taken.?.lpVtbl.*.Release.?(taken.?);
        try std.testing.expectEqual(@as(usize, 1), obj.refs);
    }
    try std.testing.expectEqual(@as(usize, 0), obj.refs);
}
