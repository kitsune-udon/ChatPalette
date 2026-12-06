const std = @import("std");
const win = @import("windows.zig");
const uia_core = @import("uia_core.zig");
const sdk = win.sdk;

pub const hwnd = 123;
pub const text = std.unicode.utf8ToUtf16LeStringLiteral;

const prop_automation_id: u16 = 1 << 0;
const prop_class_name: u16 = 1 << 1;
const prop_name: u16 = 1 << 2;
const prop_is_enabled: u16 = 1 << 3;
const prop_is_offscreen: u16 = 1 << 4;
const prop_has_keyboard_focus: u16 = 1 << 5;
const prop_control_type: u16 = 1 << 6;
const prop_native_window_handle: u16 = 1 << 7;
const prop_value_value: u16 = 1 << 8;
const prop_value_is_read_only: u16 = 1 << 9;
const prop_runtime_id: u16 = 1 << 10;
const prop_bounding_rect: u16 = 1 << 11;
const prop_legacy_role: u16 = 1 << 12;
const all_props: u16 = 0x1FFF;

const pat_value: u8 = 1 << 0;
const pat_text: u8 = 1 << 1;
const pat_invoke: u8 = 1 << 2;
const pat_legacy: u8 = 1 << 3;
const all_pats: u8 = 0x0F;

fn propertyBit(prop: sdk.PROPERTYID) u16 {
    return switch (prop) {
        sdk.UIA_AutomationIdPropertyId => prop_automation_id,
        sdk.UIA_ClassNamePropertyId => prop_class_name,
        sdk.UIA_NamePropertyId => prop_name,
        sdk.UIA_IsEnabledPropertyId => prop_is_enabled,
        sdk.UIA_IsOffscreenPropertyId => prop_is_offscreen,
        sdk.UIA_HasKeyboardFocusPropertyId => prop_has_keyboard_focus,
        sdk.UIA_ControlTypePropertyId => prop_control_type,
        sdk.UIA_NativeWindowHandlePropertyId => prop_native_window_handle,
        sdk.UIA_ValueValuePropertyId => prop_value_value,
        sdk.UIA_ValueIsReadOnlyPropertyId => prop_value_is_read_only,
        sdk.UIA_RuntimeIdPropertyId => prop_runtime_id,
        sdk.UIA_BoundingRectanglePropertyId => prop_bounding_rect,
        sdk.UIA_LegacyIAccessibleRolePropertyId => prop_legacy_role,
        else => 0,
    };
}

fn patternBit(pat: sdk.PATTERNID) u8 {
    return switch (pat) {
        sdk.UIA_ValuePatternId => pat_value,
        sdk.UIA_TextPatternId => pat_text,
        sdk.UIA_InvokePatternId => pat_invoke,
        sdk.UIA_LegacyIAccessiblePatternId => pat_legacy,
        else => 0,
    };
}

const TestCacheRequest = struct {
    iface: win.CacheRequest = .{ .lpVtbl = &cache_request_methods },
    props: u16 = 0,
    pats: u8 = 0,

    fn from(req: [*c]win.CacheRequest) *TestCacheRequest {
        return @fieldParentPtr("iface", @as(*win.CacheRequest, req));
    }
};

pub const Node = struct {
    element: win.Element = .{ .lpVtbl = &element_methods },
    parent: ?*Node = null,
    children: []const *Node = &.{},
    handle: usize = 0,
    kind: i32,
    id: []const u16 = &.{},
    class: []const u16 = &.{},
    name: []const u16 = &.{},
    value: []const u16 = &.{},
    focus_child: ?*Node = null,
    editable: bool = false,
    invokable: bool = false,
    invoke_calls: usize = 0,
    read_only: bool = false,
    enabled: bool = true,
    offscreen: bool = false,
    focused: bool = true,
    foreign: bool = false,
    parent_fails: bool = false,
    parent_hr: ?sdk.HRESULT = null,
    control_type_hr: ?sdk.HRESULT = null,
    control_type_skip: usize = 0,
    set_focus_hr: sdk.HRESULT = sdk.E_FAIL,
    leaf_attributes_fail: bool = false,
    leaf_reads: usize = 0,
    focus_calls: usize = 0,
    geometry_reads: usize = 0,
    value_reads: usize = 0,
    cached_props: u16 = all_props,
    cached_pats: u8 = all_pats,
    bounds: sdk.RECT = .{ .left = 0, .top = 0, .right = 32, .bottom = 32 },
    refs: usize = 0,

    fn applyCacheRequest(self: *Node, req: [*c]win.CacheRequest) void {
        const cache = TestCacheRequest.from(req);
        self.cached_props = cache.props;
        self.cached_pats = cache.pats;
    }

    fn from(element: [*c]win.Element) *Node {
        return @fieldParentPtr("element", @as(*win.Element, element));
    }

    fn retain(element: [*c]win.Element) callconv(.winapi) sdk.ULONG {
        const self = from(element);
        self.refs += 1;
        return @intCast(self.refs);
    }

    fn release(element: [*c]win.Element) callconv(.winapi) sdk.ULONG {
        const self = from(element);
        self.refs -= 1;
        return @intCast(self.refs);
    }

    fn owned(self: *Node) *win.Element {
        _ = retain(&self.element);
        return &self.element;
    }

    pub fn expectReleased(self: Node) !void {
        try std.testing.expectEqual(@as(usize, 0), self.refs);
    }
};

var element_methods: sdk.IUIAutomationElementVtbl = .{
    .AddRef = Node.retain,
    .Release = Node.release,
    .FindFirst = findFirst,
    .FindAll = findAll,
    .FindAllBuildCache = findAllBuildCache,
    .BuildUpdatedCache = buildUpdatedCache,
    .GetCurrentPatternAs = getPattern(false),
    .GetCachedPatternAs = getPattern(true),
    .get_CurrentAutomationId = getString("id", null),
    .get_CurrentClassName = getString("class", null),
    .get_CurrentName = getString("name", null),
    .get_CurrentIsEnabled = leafFlag("enabled", null),
    .get_CurrentIsOffscreen = leafFlag("offscreen", null),
    .get_CurrentHasKeyboardFocus = hasFocus(false),
    .get_CurrentControlType = getKind(false),
    .get_CurrentNativeWindowHandle = getHandle(false),
    .get_CachedAutomationId = getString("id", prop_automation_id),
    .get_CachedClassName = getString("class", prop_class_name),
    .get_CachedName = getString("name", prop_name),
    .get_CachedIsEnabled = leafFlag("enabled", prop_is_enabled),
    .get_CachedIsOffscreen = leafFlag("offscreen", prop_is_offscreen),
    .get_CachedHasKeyboardFocus = hasFocus(true),
    .get_CachedControlType = getKind(true),
    .get_CachedNativeWindowHandle = getHandle(true),
    .get_CachedBoundingRectangle = getCachedBounds,
    .SetFocus = setFocus,
    .GetClickablePoint = getClickablePoint,
    .GetCachedPropertyValue = getCachedPropertyValue,
    .GetRuntimeId = getRuntimeId,
};

var automation_methods: sdk.IUIAutomationVtbl = .{
    .Release = releaseStub(win.Automation),
    .ElementFromHandle = fromHandle,
    .ElementFromPointBuildCache = fromPointBuildCache,
    .get_ControlViewCondition = getControlViewCondition,
    .CreatePropertyCondition = createCondition,
    .CreateAndCondition = combineConditions,
    .CreateOrCondition = combineConditions,
    .CreateCacheRequest = createCacheRequest,
    .GetFocusedElement = getFocusedElement,
    .GetFocusedElementBuildCache = getFocusedElementBuildCache,
    .CompareElements = compareElements,
};
var walker_methods: sdk.IUIAutomationTreeWalkerVtbl = .{
    .Release = releaseStub(win.Walker),
    .NormalizeElement = normalize,
    .GetParentElement = getParent,
    .GetParentElementBuildCache = getParentBuildCache,
};
var document_walker_methods: sdk.IUIAutomationTreeWalkerVtbl = .{
    .Release = releaseStub(win.Walker),
    .NormalizeElement = normalize,
    .GetParentElement = getDocumentParent,
    .GetParentElementBuildCache = getDocumentParentBuildCache,
};
var array_methods: sdk.IUIAutomationElementArrayVtbl = .{
    .Release = releaseStub(win.Elements),
    .get_Length = length,
    .GetElement = getElement,
};
var condition_methods: sdk.IUIAutomationConditionVtbl = .{
    .AddRef = releaseStub(win.Condition),
    .Release = releaseStub(win.Condition),
};
var cache_request_methods: sdk.IUIAutomationCacheRequestVtbl = .{
    .Release = releaseStub(win.CacheRequest),
    .AddProperty = addCacheProperty,
    .AddPattern = addCachePattern,
};
var value_methods: sdk.IUIAutomationValuePatternVtbl = .{
    .Release = releaseStub(sdk.IUIAutomationValuePattern),
    .get_CurrentIsReadOnly = isReadOnly(false),
    .get_CachedIsReadOnly = isReadOnly(true),
    .get_CurrentValue = getValue(false),
    .get_CachedValue = getValue(true),
};
var invoke_methods: sdk.IUIAutomationInvokePatternVtbl = .{
    .Release = releaseStub(sdk.IUIAutomationInvokePattern),
    .Invoke = invokeNode,
};
const TestElementArray = struct {
    iface: win.Elements = .{ .lpVtbl = &array_methods },
    slice: []const *Node = &.{},
    cache_req: ?*TestCacheRequest = null,

    fn from(arr: [*c]win.Elements) *TestElementArray {
        return @fieldParentPtr("iface", @as(*win.Elements, arr));
    }
};

var automation: win.Automation = .{ .lpVtbl = &automation_methods };
var walker: win.Walker = .{ .lpVtbl = &walker_methods };
var doc_walker: win.Walker = .{ .lpVtbl = &document_walker_methods };
var condition: win.Condition = .{ .lpVtbl = &condition_methods };
var value_pattern: sdk.IUIAutomationValuePattern = .{ .lpVtbl = &value_methods };
var invoke_pattern: sdk.IUIAutomationInvokePattern = .{ .lpVtbl = &invoke_methods };
pub const State = struct {
    cache_pool: [128]TestCacheRequest = [_]TestCacheRequest{.{}} ** 128,
    cache_pool_next: usize = 0,
    array_pool: [16]TestElementArray = [_]TestElementArray{.{}} ** 16,
    array_pool_next: usize = 0,
    value_owner: ?*Node = null,
    invoke_owner: ?*Node = null,
    root: ?*Node = null,
    candidates: []const *Node = &.{},
    focus: ?*Node = null,
    later_focus: ?*Node = null,
    focus_reads: usize = 0,
    candidate_reads: usize = 0,
    children_find_calls: usize = 0,
    descendants_find_calls: usize = 0,
    cached_runtime_id_reads: usize = 0,
    document_walker_steps: usize = 0,
    get_focused_calls: usize = 0,
    get_focused_cached_calls: usize = 0,
    find_first_calls: usize = 0,
    compare_calls: usize = 0,
    normalize_calls: usize = 0,
    compare_stale_element: ?*win.Element = null,
    compare_hr: sdk.HRESULT = sdk.S_OK,
    focus_first_hr: sdk.HRESULT = sdk.S_OK,
    element_from_point_node: ?*Node = null,
};

pub threadlocal var state: State = .{};

pub fn resetCounts() void {
    state.candidate_reads = 0;
    state.children_find_calls = 0;
    state.descendants_find_calls = 0;
    state.cached_runtime_id_reads = 0;
    state.document_walker_steps = 0;
    state.get_focused_calls = 0;
    state.get_focused_cached_calls = 0;
    state.find_first_calls = 0;
    state.compare_calls = 0;
    state.normalize_calls = 0;
    state.compare_stale_element = null;
    state.compare_hr = sdk.S_OK;
    state.focus_first_hr = sdk.S_OK;
    state.element_from_point_node = null;
}

pub fn setCandidates(root_node: *Node, results: []const *Node) void {
    state.root = root_node;
    state.candidates = results;
    state.candidate_reads = 0;
}

pub fn setFocusObservations(first: ?*Node, later: ?*Node) void {
    state.focus = first;
    state.later_focus = later;
    state.focus_reads = 0;
    state.get_focused_calls = 0;
    state.get_focused_cached_calls = 0;
    state.compare_calls = 0;
}

fn fakeWindowAlive(target: usize) bool {
    return target != 0;
}

pub fn client() uia_core.UiaCore {
    // Only the COM calls needed for discovery and focus observation exist.
    return .{
        .automation = win.ComPtr(win.Automation).fromOwned(&automation),
        .raw = win.ComPtr(win.Walker).fromOwned(&walker),
        .control = win.ComPtr(win.Walker).fromOwned(&walker),
        .cold_document_wait_ms = 0,
        .cold_document_poll_ms = 1,
        .window_alive_fn = fakeWindowAlive,
    };
}

pub fn window() uia_core.Window {
    return .{ .hwnd = hwnd, .walker = win.ComPtr(win.Walker).fromOwned(&walker) };
}

pub fn windowWithDocumentWalker() uia_core.Window {
    state.document_walker_steps = 0;
    return .{
        .hwnd = hwnd,
        .walker = win.ComPtr(win.Walker).fromOwned(&walker),
        .document_walker = win.ComPtr(win.Walker).fromOwned(&doc_walker),
    };
}

fn releaseStub(comptime T: type) *const fn ([*c]T) callconv(.winapi) sdk.ULONG {
    return &struct {
        fn release(_: [*c]T) callconv(.winapi) sdk.ULONG {
            return 0;
        }
    }.release;
}

fn getString(comptime field: []const u8, comptime required_prop: ?u16) *const fn ([*c]win.Element, [*c]sdk.BSTR) callconv(.winapi) sdk.HRESULT {
    return &struct {
        fn read(element: [*c]win.Element, out: [*c]sdk.BSTR) callconv(.winapi) sdk.HRESULT {
            const node = Node.from(element);
            if (required_prop) |bit| {
                if ((node.cached_props & bit) == 0) return sdk.E_INVALIDARG;
            }
            if (comptime std.mem.eql(u8, field, "name")) {
                node.leaf_reads += 1;
                if (node.leaf_attributes_fail) return sdk.E_FAIL;
            }
            return writeBstr(@field(node, field), out);
        }
    }.read;
}

fn writeBstr(value: []const u16, out: [*c]sdk.BSTR) sdk.HRESULT {
    out[0] = if (value.len == 0) null else sdk.SysAllocStringLen(value.ptr, @intCast(value.len));
    return if (value.len == 0 or out[0] != null) sdk.S_OK else sdk.E_OUTOFMEMORY;
}

fn leafFlag(comptime field: []const u8, comptime required_prop: ?u16) *const fn ([*c]win.Element, [*c]sdk.BOOL) callconv(.winapi) sdk.HRESULT {
    return &struct {
        fn read(element: [*c]win.Element, out: [*c]sdk.BOOL) callconv(.winapi) sdk.HRESULT {
            const node = Node.from(element);
            if (required_prop) |bit| {
                if ((node.cached_props & bit) == 0) return sdk.E_INVALIDARG;
            }
            node.leaf_reads += 1;
            if (node.leaf_attributes_fail) return sdk.E_FAIL;
            out[0] = @intFromBool(@field(node, field));
            return sdk.S_OK;
        }
    }.read;
}

fn getKind(comptime cached: bool) *const fn ([*c]win.Element, [*c]sdk.CONTROLTYPEID) callconv(.winapi) sdk.HRESULT {
    return &struct {
        fn read(element: [*c]win.Element, out: [*c]sdk.CONTROLTYPEID) callconv(.winapi) sdk.HRESULT {
            const node = Node.from(element);
            if (cached and (node.cached_props & prop_control_type) == 0) return sdk.E_INVALIDARG;
            if (node.control_type_hr) |hr| {
                if (node.control_type_skip > 0) {
                    node.control_type_skip -= 1;
                } else {
                    return hr;
                }
            }
            out[0] = node.kind;
            return sdk.S_OK;
        }
    }.read;
}

fn getHandle(comptime cached: bool) *const fn ([*c]win.Element, [*c]sdk.UIA_HWND) callconv(.winapi) sdk.HRESULT {
    return &struct {
        fn read(element: [*c]win.Element, out: [*c]sdk.UIA_HWND) callconv(.winapi) sdk.HRESULT {
            const node = Node.from(element);
            if (cached and (node.cached_props & prop_native_window_handle) == 0) return sdk.E_INVALIDARG;
            out[0] = @ptrFromInt(node.handle);
            return sdk.S_OK;
        }
    }.read;
}

fn hasFocus(comptime cached: bool) *const fn ([*c]win.Element, [*c]sdk.BOOL) callconv(.winapi) sdk.HRESULT {
    return &struct {
        fn read(element: [*c]win.Element, out: [*c]sdk.BOOL) callconv(.winapi) sdk.HRESULT {
            const node = Node.from(element);
            if (cached and (node.cached_props & prop_has_keyboard_focus) == 0) return sdk.E_INVALIDARG;
            out[0] = @intFromBool(node.focused);
            return sdk.S_OK;
        }
    }.read;
}

fn getPattern(comptime cached: bool) *const fn ([*c]win.Element, sdk.PATTERNID, [*c]const sdk.IID, [*c]?*anyopaque) callconv(.winapi) sdk.HRESULT {
    return &struct {
        fn read(element: [*c]win.Element, pattern: sdk.PATTERNID, _: [*c]const sdk.IID, out: [*c]?*anyopaque) callconv(.winapi) sdk.HRESULT {
            const node = Node.from(element);
            if (cached) {
                const bit = patternBit(pattern);
                if (bit != 0 and (node.cached_pats & bit) == 0) return sdk.E_INVALIDARG;
            }
            if (pattern == sdk.UIA_InvokePatternId and node.invokable) {
                state.invoke_owner = node;
                out[0] = &invoke_pattern;
                return sdk.S_OK;
            }
            if (pattern != sdk.UIA_ValuePatternId or !node.editable) return sdk.E_NOINTERFACE;
            state.value_owner = node;
            out[0] = &value_pattern;
            return sdk.S_OK;
        }
    }.read;
}

fn invokeNode(_: [*c]sdk.IUIAutomationInvokePattern) callconv(.winapi) sdk.HRESULT {
    state.invoke_owner.?.invoke_calls += 1;
    return sdk.S_OK;
}

fn isReadOnly(comptime cached: bool) *const fn ([*c]sdk.IUIAutomationValuePattern, [*c]sdk.BOOL) callconv(.winapi) sdk.HRESULT {
    return &struct {
        fn read(_: [*c]sdk.IUIAutomationValuePattern, out: [*c]sdk.BOOL) callconv(.winapi) sdk.HRESULT {
            const owner = state.value_owner.?;
            if (cached and (owner.cached_props & prop_value_is_read_only) == 0) return sdk.E_INVALIDARG;
            out[0] = @intFromBool(owner.read_only);
            return sdk.S_OK;
        }
    }.read;
}

fn getValue(comptime cached: bool) *const fn ([*c]sdk.IUIAutomationValuePattern, [*c]sdk.BSTR) callconv(.winapi) sdk.HRESULT {
    return &struct {
        fn read(_: [*c]sdk.IUIAutomationValuePattern, out: [*c]sdk.BSTR) callconv(.winapi) sdk.HRESULT {
            const node = state.value_owner.?;
            if (cached and (node.cached_props & prop_value_value) == 0) return sdk.E_INVALIDARG;
            node.value_reads += 1;
            return writeBstr(node.value, out);
        }
    }.read;
}

fn setFocus(element: [*c]win.Element) callconv(.winapi) sdk.HRESULT {
    const node = Node.from(element);
    node.focus_calls += 1;
    return node.set_focus_hr;
}

fn getClickablePoint(element: [*c]win.Element, _: [*c]win.Point, known: [*c]sdk.BOOL) callconv(.winapi) sdk.HRESULT {
    Node.from(element).geometry_reads += 1;
    known[0] = sdk.FALSE;
    return sdk.S_OK;
}

fn getCachedPropertyValue(element: [*c]win.Element, prop: sdk.PROPERTYID, out: [*c]sdk.VARIANT) callconv(.winapi) sdk.HRESULT {
    out[0] = std.mem.zeroes(sdk.VARIANT);
    const node = Node.from(element);
    if (prop == sdk.UIA_RuntimeIdPropertyId) {
        if ((node.cached_props & prop_runtime_id) == 0) return sdk.E_INVALIDARG;
        var arr: [*c]sdk.SAFEARRAY = null;
        const hr = getRuntimeId(element, &arr);
        if (hr < 0) return hr;
        out[0].vt = sdk.VT_ARRAY | sdk.VT_I4;
        out[0].data.parray = arr;
        state.cached_runtime_id_reads += 1;
        return sdk.S_OK;
    }
    return sdk.E_FAIL;
}

fn getRuntimeId(element: [*c]win.Element, out: [*c][*c]sdk.SAFEARRAY) callconv(.winapi) sdk.HRESULT {
    const arr = sdk.SafeArrayCreateVector(sdk.VT_I4, 0, 1);
    if (arr == null) return sdk.E_OUTOFMEMORY;
    var raw_ptr: ?*anyopaque = null;
    if (sdk.SafeArrayAccessData(arr, &raw_ptr) < 0 or raw_ptr == null) {
        _ = sdk.SafeArrayDestroy(arr);
        return sdk.E_FAIL;
    }
    const items: [*]i32 = @ptrCast(@alignCast(raw_ptr.?));
    const tag: u32 = @truncate(@intFromPtr(element) >> 3);
    items[0] = @intCast((tag & 0x3FFF_FFFF) | 1);
    _ = sdk.SafeArrayUnaccessData(arr);
    out[0] = arr;
    return sdk.S_OK;
}

fn getCachedBounds(element: [*c]win.Element, out: [*c]sdk.RECT) callconv(.winapi) sdk.HRESULT {
    const node = Node.from(element);
    if ((node.cached_props & prop_bounding_rect) == 0) return sdk.E_INVALIDARG;
    out[0] = node.bounds;
    return sdk.S_OK;
}

fn normalize(_: [*c]win.Walker, element: [*c]win.Element, out: [*c][*c]win.Element) callconv(.winapi) sdk.HRESULT {
    state.normalize_calls += 1;
    const node = Node.from(element);
    if (node.foreign) {
        out[0] = null;
        return sdk.S_OK;
    }
    // Faithful to real Windows UIA `IUIAutomationTreeWalker::NormalizeElement`:
    // walk up to the ancestor whose `NativeWindowHandle` matches the walker condition.
    var cursor: ?*Node = node;
    while (cursor) |cur| : (cursor = cur.parent) {
        if (cur.handle == hwnd) {
            out[0] = cur.owned();
            return sdk.S_OK;
        }
    }
    out[0] = null;
    return sdk.S_OK;
}

fn getParent(_: [*c]win.Walker, element: [*c]win.Element, out: [*c][*c]win.Element) callconv(.winapi) sdk.HRESULT {
    const node = Node.from(element);
    if (node.parent_hr) |hr| return hr;
    if (node.parent_fails) return sdk.UIA_E_ELEMENTNOTAVAILABLE;
    out[0] = if (node.parent) |parent| parent.owned() else null;
    return sdk.S_OK;
}

fn getParentBuildCache(w: [*c]win.Walker, element: [*c]win.Element, req: [*c]win.CacheRequest, out: [*c][*c]win.Element) callconv(.winapi) sdk.HRESULT {
    const hr = getParent(w, element, out);
    if (hr >= 0 and out[0] != null) Node.from(out[0]).applyCacheRequest(req);
    return hr;
}

fn getDocumentParent(_: [*c]win.Walker, element: [*c]win.Element, out: [*c][*c]win.Element) callconv(.winapi) sdk.HRESULT {
    state.document_walker_steps += 1;
    var cursor = Node.from(element);
    while (true) {
        if (cursor.parent_hr) |hr| return hr;
        if (cursor.parent_fails) return sdk.UIA_E_ELEMENTNOTAVAILABLE;
        const next = cursor.parent orelse {
            out[0] = null;
            return sdk.S_OK;
        };
        if (next.kind == sdk.UIA_DocumentControlTypeId or next.handle == hwnd) {
            out[0] = next.owned();
            return sdk.S_OK;
        }
        cursor = next;
    }
}

fn getDocumentParentBuildCache(w: [*c]win.Walker, element: [*c]win.Element, req: [*c]win.CacheRequest, out: [*c][*c]win.Element) callconv(.winapi) sdk.HRESULT {
    const hr = getDocumentParent(w, element, out);
    if (hr >= 0 and out[0] != null) Node.from(out[0]).applyCacheRequest(req);
    return hr;
}

fn fromHandle(_: [*c]win.Automation, handle: sdk.UIA_HWND, out: [*c][*c]win.Element) callconv(.winapi) sdk.HRESULT {
    if (@intFromPtr(handle) != hwnd) return sdk.E_FAIL;
    out[0] = state.root.?.owned();
    return sdk.S_OK;
}

fn fromPointBuildCache(_: [*c]win.Automation, _: win.Point, req: [*c]win.CacheRequest, out: [*c][*c]win.Element) callconv(.winapi) sdk.HRESULT {
    const target = state.element_from_point_node orelse {
        out[0] = null;
        return sdk.S_OK;
    };
    target.applyCacheRequest(req);
    out[0] = target.owned();
    return sdk.S_OK;
}

fn readFocusObservation(out: [*c][*c]win.Element) sdk.HRESULT {
    if (state.focus_reads == 0 and state.focus_first_hr != sdk.S_OK) {
        state.focus_reads += 1;
        out[0] = null;
        return state.focus_first_hr;
    }
    const observed = if (state.focus_reads == 0) state.focus else state.later_focus;
    state.focus_reads += 1;
    out[0] = if (observed) |node| node.owned() else null;
    return sdk.S_OK;
}

fn getFocusedElement(_: [*c]win.Automation, out: [*c][*c]win.Element) callconv(.winapi) sdk.HRESULT {
    state.get_focused_calls += 1;
    return readFocusObservation(out);
}

fn getFocusedElementBuildCache(_: [*c]win.Automation, req: [*c]win.CacheRequest, out: [*c][*c]win.Element) callconv(.winapi) sdk.HRESULT {
    state.get_focused_cached_calls += 1;
    const hr = readFocusObservation(out);
    if (hr >= 0 and out[0] != null) Node.from(out[0]).applyCacheRequest(req);
    return hr;
}

fn compareElements(_: [*c]win.Automation, first: [*c]win.Element, second: [*c]win.Element, same: [*c]sdk.BOOL) callconv(.winapi) sdk.HRESULT {
    state.compare_calls += 1;
    if (state.compare_hr != sdk.S_OK) return state.compare_hr;
    if (state.compare_stale_element) |stale| {
        if (first == stale or second == stale) return sdk.UIA_E_ELEMENTNOTAVAILABLE;
    }
    same[0] = @intFromBool(first == second);
    return sdk.S_OK;
}

fn getControlViewCondition(_: [*c]win.Automation, out: [*c][*c]win.Condition) callconv(.winapi) sdk.HRESULT {
    out[0] = &condition;
    return sdk.S_OK;
}

fn createCondition(_: [*c]win.Automation, _: sdk.PROPERTYID, _: sdk.VARIANT, out: [*c][*c]win.Condition) callconv(.winapi) sdk.HRESULT {
    out[0] = &condition;
    return sdk.S_OK;
}

fn combineConditions(_: [*c]win.Automation, _: [*c]win.Condition, _: [*c]win.Condition, out: [*c][*c]win.Condition) callconv(.winapi) sdk.HRESULT {
    out[0] = &condition;
    return sdk.S_OK;
}

fn createCacheRequest(_: [*c]win.Automation, out: [*c][*c]win.CacheRequest) callconv(.winapi) sdk.HRESULT {
    const slot = &state.cache_pool[state.cache_pool_next % state.cache_pool.len];
    state.cache_pool_next +%= 1;
    slot.* = .{};
    out[0] = &slot.iface;
    return sdk.S_OK;
}

fn addCacheProperty(req: [*c]win.CacheRequest, prop: sdk.PROPERTYID) callconv(.winapi) sdk.HRESULT {
    TestCacheRequest.from(req).props |= propertyBit(prop);
    return sdk.S_OK;
}

fn addCachePattern(req: [*c]win.CacheRequest, pat: sdk.PATTERNID) callconv(.winapi) sdk.HRESULT {
    TestCacheRequest.from(req).pats |= patternBit(pat);
    return sdk.S_OK;
}

fn allocArray(slice: []const *Node, req: ?*TestCacheRequest) [*c]win.Elements {
    const slot = &state.array_pool[state.array_pool_next % state.array_pool.len];
    state.array_pool_next +%= 1;
    slot.* = .{ .slice = slice, .cache_req = req };
    return &slot.iface;
}

fn findAll(element: [*c]win.Element, scope: sdk.TreeScope, _: [*c]win.Condition, out: [*c][*c]win.Elements) callconv(.winapi) sdk.HRESULT {
    return switch (scope) {
        sdk.TreeScope_Children => blk: {
            state.children_find_calls += 1;
            out[0] = allocArray(Node.from(element).children, null);
            break :blk sdk.S_OK;
        },
        sdk.TreeScope_Descendants, sdk.TreeScope_Subtree => blk: {
            state.descendants_find_calls += 1;
            out[0] = allocArray(state.candidates, null);
            break :blk sdk.S_OK;
        },
        else => sdk.E_FAIL,
    };
}

fn findAllBuildCache(element: [*c]win.Element, scope: sdk.TreeScope, _: [*c]win.Condition, req: [*c]win.CacheRequest, out: [*c][*c]win.Elements) callconv(.winapi) sdk.HRESULT {
    const cache = TestCacheRequest.from(req);
    return switch (scope) {
        sdk.TreeScope_Children => blk: {
            state.children_find_calls += 1;
            out[0] = allocArray(Node.from(element).children, cache);
            break :blk sdk.S_OK;
        },
        sdk.TreeScope_Descendants, sdk.TreeScope_Subtree => blk: {
            state.descendants_find_calls += 1;
            out[0] = allocArray(state.candidates, cache);
            break :blk sdk.S_OK;
        },
        else => sdk.E_FAIL,
    };
}

fn buildUpdatedCache(element: [*c]win.Element, req: [*c]win.CacheRequest, out: [*c][*c]win.Element) callconv(.winapi) sdk.HRESULT {
    const node = Node.from(element);
    node.applyCacheRequest(req);
    out[0] = node.owned();
    return sdk.S_OK;
}

fn findFirst(element: [*c]win.Element, scope: sdk.TreeScope, _: [*c]win.Condition, out: [*c][*c]win.Element) callconv(.winapi) sdk.HRESULT {
    state.find_first_calls += 1;
    if (scope != sdk.TreeScope_Descendants) return sdk.E_FAIL;
    const child = Node.from(element).focus_child;
    out[0] = if (child != null and child.?.focused) child.?.owned() else null;
    return sdk.S_OK;
}

fn length(arr: [*c]win.Elements, out: [*c]c_int) callconv(.winapi) sdk.HRESULT {
    out[0] = @intCast(TestElementArray.from(arr).slice.len);
    return sdk.S_OK;
}

fn getElement(arr: [*c]win.Elements, index: c_int, out: [*c][*c]win.Element) callconv(.winapi) sdk.HRESULT {
    state.candidate_reads += 1;
    const arr_state = TestElementArray.from(arr);
    const node = arr_state.slice[@intCast(index)];
    if (arr_state.cache_req) |req| {
        node.cached_props = req.props;
        node.cached_pats = req.pats;
    }
    out[0] = node.owned();
    return sdk.S_OK;
}
