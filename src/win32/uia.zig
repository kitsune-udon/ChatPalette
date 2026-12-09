//! Pure-Zig Win64 COM / UIAutomation / OleAut32 ABI declarations (zero `@cImport`).
//! Referenced lazily via `win_abi_core.uia` so only UIA modules link `oleaut32.dll`.
//! Every COM Vtbl slot offset and struct layout is verified at comptime against MinGW x86_64-windows-gnu.
const std = @import("std");
const core = @import("core.zig");

pub const BOOL = core.BOOL;
pub const DWORD = core.DWORD;
pub const ULONG = core.ULONG;
pub const HRESULT = core.HRESULT;
pub const HWND = core.HWND;
pub const GUID = core.GUID;
pub const IID = core.IID;
pub const POINT = core.POINT;
pub const RECT = core.RECT;
pub const TRUE = core.TRUE;
pub const FALSE = core.FALSE;
pub const S_OK = core.S_OK;
pub const E_NOTIMPL = core.E_NOTIMPL;
pub const E_NOINTERFACE = core.E_NOINTERFACE;
pub const E_FAIL = core.E_FAIL;
pub const E_ACCESSDENIED = core.E_ACCESSDENIED;
pub const E_INVALIDARG = core.E_INVALIDARG;
pub const E_OUTOFMEMORY = core.E_OUTOFMEMORY;
pub const RPC_E_DISCONNECTED = core.RPC_E_DISCONNECTED;
const WORD = core.WORD;
const UINT = core.UINT;
const LONG = core.LONG;
const USHORT = core.USHORT;
const LPVOID = core.LPVOID;

// ── COM / OleAut / UIAutomation scalar types & constants ─────────────────────
pub const RPC_S_SERVER_UNAVAILABLE: HRESULT = @bitCast(@as(u32, 0x8007_06BA));
pub const CO_E_OBJNOTCONNECTED: HRESULT = @bitCast(@as(u32, 0x8004_01FD));
pub const ROLE_SYSTEM_PUSHBUTTON: DWORD = 43;

pub const BSTR = [*c]u16;
const VARTYPE = u16;
const VARIANT_BOOL = i16;
pub const UIA_HWND = HWND;
pub const PROPERTYID = c_int;
pub const PATTERNID = c_int;
pub const CONTROLTYPEID = c_int;
pub const TEXTATTRIBUTEID = c_int;
pub const TreeScope = c_int;
pub const TextPatternRangeEndpoint = c_int;

pub const VT_EMPTY: VARTYPE = 0;
pub const VT_I4: VARTYPE = 3;
pub const VT_BSTR: VARTYPE = 8;
pub const VT_BOOL: VARTYPE = 11;
pub const VT_UNKNOWN: VARTYPE = 13;
pub const VT_ARRAY: VARTYPE = 8192;
pub const VARIANT_TRUE: VARIANT_BOOL = -1;
pub const VARIANT_FALSE: VARIANT_BOOL = 0;

pub const UIA_E_ELEMENTNOTENABLED: HRESULT = @bitCast(@as(u32, 0x8004_0200));
pub const UIA_E_ELEMENTNOTAVAILABLE: HRESULT = @bitCast(@as(u32, 0x8004_0201));
pub const UIA_E_NOTSUPPORTED: HRESULT = @bitCast(@as(u32, 0x8004_0204));
pub const UIA_E_TIMEOUT: HRESULT = @bitCast(@as(u32, 0x8013_1505));
pub const UIA_E_INVALIDOPERATION: HRESULT = @bitCast(@as(u32, 0x8013_1509));

pub const TreeScope_Children: TreeScope = 2;
pub const TreeScope_Descendants: TreeScope = 4;
pub const TreeScope_Subtree: TreeScope = 7;

pub const TextPatternRangeEndpoint_Start: TextPatternRangeEndpoint = 0;
pub const TextPatternRangeEndpoint_End: TextPatternRangeEndpoint = 1;

pub const UIA_ButtonControlTypeId: CONTROLTYPEID = 50000;
pub const UIA_CheckBoxControlTypeId: CONTROLTYPEID = 50002;
pub const UIA_ComboBoxControlTypeId: CONTROLTYPEID = 50003;
pub const UIA_EditControlTypeId: CONTROLTYPEID = 50004;
pub const UIA_HyperlinkControlTypeId: CONTROLTYPEID = 50005;
pub const UIA_ImageControlTypeId: CONTROLTYPEID = 50006;
pub const UIA_ListItemControlTypeId: CONTROLTYPEID = 50007;
pub const UIA_MenuControlTypeId: CONTROLTYPEID = 50009;
pub const UIA_MenuBarControlTypeId: CONTROLTYPEID = 50010;
pub const UIA_MenuItemControlTypeId: CONTROLTYPEID = 50011;
pub const UIA_RadioButtonControlTypeId: CONTROLTYPEID = 50013;
pub const UIA_ScrollBarControlTypeId: CONTROLTYPEID = 50014;
pub const UIA_StatusBarControlTypeId: CONTROLTYPEID = 50017;
pub const UIA_TabControlTypeId: CONTROLTYPEID = 50018;
pub const UIA_TabItemControlTypeId: CONTROLTYPEID = 50019;
pub const UIA_TextControlTypeId: CONTROLTYPEID = 50020;
pub const UIA_ToolTipControlTypeId: CONTROLTYPEID = 50022;
pub const UIA_GroupControlTypeId: CONTROLTYPEID = 50026;
pub const UIA_ThumbControlTypeId: CONTROLTYPEID = 50027;
pub const UIA_DocumentControlTypeId: CONTROLTYPEID = 50030;
pub const UIA_WindowControlTypeId: CONTROLTYPEID = 50032;
pub const UIA_PaneControlTypeId: CONTROLTYPEID = 50033;
pub const UIA_TitleBarControlTypeId: CONTROLTYPEID = 50037;
pub const UIA_SeparatorControlTypeId: CONTROLTYPEID = 50038;

pub const UIA_RuntimeIdPropertyId: PROPERTYID = 30000;
pub const UIA_BoundingRectanglePropertyId: PROPERTYID = 30001;
pub const UIA_ControlTypePropertyId: PROPERTYID = 30003;
pub const UIA_NamePropertyId: PROPERTYID = 30005;
pub const UIA_HasKeyboardFocusPropertyId: PROPERTYID = 30008;
pub const UIA_IsKeyboardFocusablePropertyId: PROPERTYID = 30009;
pub const UIA_IsEnabledPropertyId: PROPERTYID = 30010;
pub const UIA_AutomationIdPropertyId: PROPERTYID = 30011;
pub const UIA_ClassNamePropertyId: PROPERTYID = 30012;
pub const UIA_NativeWindowHandlePropertyId: PROPERTYID = 30020;
pub const UIA_IsOffscreenPropertyId: PROPERTYID = 30022;
pub const UIA_IsInvokePatternAvailablePropertyId: PROPERTYID = 30031;
pub const UIA_IsTextPatternAvailablePropertyId: PROPERTYID = 30040;
pub const UIA_IsValuePatternAvailablePropertyId: PROPERTYID = 30043;
pub const UIA_ValueValuePropertyId: PROPERTYID = 30045;
pub const UIA_ValueIsReadOnlyPropertyId: PROPERTYID = 30046;
pub const UIA_LegacyIAccessibleRolePropertyId: PROPERTYID = 30095;

pub const UIA_IsReadOnlyAttributeId: TEXTATTRIBUTEID = 40015;

pub const UIA_InvokePatternId: PATTERNID = 10000;
pub const UIA_ValuePatternId: PATTERNID = 10002;
pub const UIA_TextPatternId: PATTERNID = 10014;
pub const UIA_LegacyIAccessiblePatternId: PATTERNID = 10018;

// ── VARIANT (24B) & SAFEARRAY (32B) ──────────────────────────────────────────
const SAFEARRAYBOUND = extern struct {
    cElements: ULONG = 0,
    lLbound: LONG = 0,
};

pub const SAFEARRAY = extern struct {
    cDims: USHORT = 0,
    fFeatures: USHORT = 0,
    cbElements: ULONG = 0,
    cLocks: ULONG = 0,
    pvData: LPVOID = null,
    rgsabound: [1]SAFEARRAYBOUND = .{.{}},
};

pub const VARIANT = extern struct {
    vt: VARTYPE = VT_EMPTY,
    wReserved1: WORD = 0,
    wReserved2: WORD = 0,
    wReserved3: WORD = 0,
    data: extern union {
        lVal: LONG,
        boolVal: VARIANT_BOOL,
        bstrVal: BSTR,
        punkVal: ?*anyopaque,
        parray: [*c]SAFEARRAY,
        raw_pad: [2]usize,
    } = .{ .raw_pad = .{ 0, 0 } },
};

// ── COM Interfaces & Vtbls (exact Win64 slot layouts, callconv(.winapi)) ─────
const VtblSlot = ?*const anyopaque;

pub const IUIAutomationCondition = extern struct { lpVtbl: *const IUIAutomationConditionVtbl };
pub const IUIAutomationConditionVtbl = extern struct {
    QueryInterface: VtblSlot = null, // 0
    AddRef: ?*const fn ([*c]IUIAutomationCondition) callconv(.winapi) ULONG = null, // 1
    Release: ?*const fn ([*c]IUIAutomationCondition) callconv(.winapi) ULONG = null, // 2
};

pub const IUIAutomationCacheRequest = extern struct { lpVtbl: *const IUIAutomationCacheRequestVtbl };
pub const IUIAutomationCacheRequestVtbl = extern struct {
    QueryInterface: VtblSlot = null, // 0
    AddRef: ?*const fn ([*c]IUIAutomationCacheRequest) callconv(.winapi) ULONG = null, // 1
    Release: ?*const fn ([*c]IUIAutomationCacheRequest) callconv(.winapi) ULONG = null, // 2
    AddProperty: ?*const fn ([*c]IUIAutomationCacheRequest, PROPERTYID) callconv(.winapi) HRESULT = null, // 3
    AddPattern: ?*const fn ([*c]IUIAutomationCacheRequest, PATTERNID) callconv(.winapi) HRESULT = null, // 4
    Clone: VtblSlot = null, // 5
    get_TreeScope: VtblSlot = null, // 6
    put_TreeScope: ?*const fn ([*c]IUIAutomationCacheRequest, TreeScope) callconv(.winapi) HRESULT = null, // 7
    get_TreeFilter: VtblSlot = null, // 8
    put_TreeFilter: ?*const fn ([*c]IUIAutomationCacheRequest, [*c]IUIAutomationCondition) callconv(.winapi) HRESULT = null, // 9
    get_AutomationElementMode: VtblSlot = null, // 10
    put_AutomationElementMode: VtblSlot = null, // 11
};

pub const IUIAutomationElementArray = extern struct { lpVtbl: *const IUIAutomationElementArrayVtbl };
pub const IUIAutomationElementArrayVtbl = extern struct {
    QueryInterface: VtblSlot = null, // 0
    AddRef: ?*const fn ([*c]IUIAutomationElementArray) callconv(.winapi) ULONG = null, // 1
    Release: ?*const fn ([*c]IUIAutomationElementArray) callconv(.winapi) ULONG = null, // 2
    get_Length: ?*const fn ([*c]IUIAutomationElementArray, [*c]c_int) callconv(.winapi) HRESULT = null, // 3
    GetElement: ?*const fn ([*c]IUIAutomationElementArray, c_int, [*c][*c]IUIAutomationElement) callconv(.winapi) HRESULT = null, // 4
};

pub const IUIAutomationTreeWalker = extern struct { lpVtbl: *const IUIAutomationTreeWalkerVtbl };
pub const IUIAutomationTreeWalkerVtbl = extern struct {
    QueryInterface: VtblSlot = null, // 0
    AddRef: ?*const fn ([*c]IUIAutomationTreeWalker) callconv(.winapi) ULONG = null, // 1
    Release: ?*const fn ([*c]IUIAutomationTreeWalker) callconv(.winapi) ULONG = null, // 2
    GetParentElement: ?*const fn ([*c]IUIAutomationTreeWalker, [*c]IUIAutomationElement, [*c][*c]IUIAutomationElement) callconv(.winapi) HRESULT = null, // 3
    GetFirstChildElement: ?*const fn ([*c]IUIAutomationTreeWalker, [*c]IUIAutomationElement, [*c][*c]IUIAutomationElement) callconv(.winapi) HRESULT = null, // 4
    GetLastChildElement: VtblSlot = null, // 5
    GetNextSiblingElement: ?*const fn ([*c]IUIAutomationTreeWalker, [*c]IUIAutomationElement, [*c][*c]IUIAutomationElement) callconv(.winapi) HRESULT = null, // 6
    GetPreviousSiblingElement: VtblSlot = null, // 7
    NormalizeElement: ?*const fn ([*c]IUIAutomationTreeWalker, [*c]IUIAutomationElement, [*c][*c]IUIAutomationElement) callconv(.winapi) HRESULT = null, // 8
    GetParentElementBuildCache: ?*const fn ([*c]IUIAutomationTreeWalker, [*c]IUIAutomationElement, [*c]IUIAutomationCacheRequest, [*c][*c]IUIAutomationElement) callconv(.winapi) HRESULT = null, // 9
    GetFirstChildElementBuildCache: ?*const fn ([*c]IUIAutomationTreeWalker, [*c]IUIAutomationElement, [*c]IUIAutomationCacheRequest, [*c][*c]IUIAutomationElement) callconv(.winapi) HRESULT = null, // 10
    GetLastChildElementBuildCache: VtblSlot = null, // 11
    GetNextSiblingElementBuildCache: ?*const fn ([*c]IUIAutomationTreeWalker, [*c]IUIAutomationElement, [*c]IUIAutomationCacheRequest, [*c][*c]IUIAutomationElement) callconv(.winapi) HRESULT = null, // 12
    GetPreviousSiblingElementBuildCache: VtblSlot = null, // 13
    NormalizeElementBuildCache: ?*const fn ([*c]IUIAutomationTreeWalker, [*c]IUIAutomationElement, [*c]IUIAutomationCacheRequest, [*c][*c]IUIAutomationElement) callconv(.winapi) HRESULT = null, // 14
    get_Condition: VtblSlot = null, // 15
};

pub const IUIAutomationElement = extern struct { lpVtbl: *const IUIAutomationElementVtbl };
pub const IUIAutomationElementVtbl = extern struct {
    QueryInterface: VtblSlot = null, // 0
    AddRef: ?*const fn ([*c]IUIAutomationElement) callconv(.winapi) ULONG = null, // 1
    Release: ?*const fn ([*c]IUIAutomationElement) callconv(.winapi) ULONG = null, // 2
    SetFocus: ?*const fn ([*c]IUIAutomationElement) callconv(.winapi) HRESULT = null, // 3
    GetRuntimeId: ?*const fn ([*c]IUIAutomationElement, [*c][*c]SAFEARRAY) callconv(.winapi) HRESULT = null, // 4
    FindFirst: ?*const fn ([*c]IUIAutomationElement, TreeScope, [*c]IUIAutomationCondition, [*c][*c]IUIAutomationElement) callconv(.winapi) HRESULT = null, // 5
    FindAll: ?*const fn ([*c]IUIAutomationElement, TreeScope, [*c]IUIAutomationCondition, [*c][*c]IUIAutomationElementArray) callconv(.winapi) HRESULT = null, // 6
    FindFirstBuildCache: ?*const fn ([*c]IUIAutomationElement, TreeScope, [*c]IUIAutomationCondition, [*c]IUIAutomationCacheRequest, [*c][*c]IUIAutomationElement) callconv(.winapi) HRESULT = null, // 7
    FindAllBuildCache: ?*const fn ([*c]IUIAutomationElement, TreeScope, [*c]IUIAutomationCondition, [*c]IUIAutomationCacheRequest, [*c][*c]IUIAutomationElementArray) callconv(.winapi) HRESULT = null, // 8
    BuildUpdatedCache: ?*const fn ([*c]IUIAutomationElement, [*c]IUIAutomationCacheRequest, [*c][*c]IUIAutomationElement) callconv(.winapi) HRESULT = null, // 9
    GetCurrentPropertyValue: ?*const fn ([*c]IUIAutomationElement, PROPERTYID, [*c]VARIANT) callconv(.winapi) HRESULT = null, // 10
    GetCurrentPropertyValueEx: VtblSlot = null, // 11
    GetCachedPropertyValue: ?*const fn ([*c]IUIAutomationElement, PROPERTYID, [*c]VARIANT) callconv(.winapi) HRESULT = null, // 12
    GetCachedPropertyValueEx: VtblSlot = null, // 13
    GetCurrentPatternAs: ?*const fn ([*c]IUIAutomationElement, PATTERNID, [*c]const IID, [*c]?*anyopaque) callconv(.winapi) HRESULT = null, // 14
    GetCachedPatternAs: ?*const fn ([*c]IUIAutomationElement, PATTERNID, [*c]const IID, [*c]?*anyopaque) callconv(.winapi) HRESULT = null, // 15
    GetCurrentPattern: VtblSlot = null, // 16
    GetCachedPattern: VtblSlot = null, // 17
    GetCachedParent: VtblSlot = null, // 18
    GetCachedChildren: VtblSlot = null, // 19
    get_CurrentProcessId: ?*const fn ([*c]IUIAutomationElement, [*c]c_int) callconv(.winapi) HRESULT = null, // 20
    get_CurrentControlType: ?*const fn ([*c]IUIAutomationElement, [*c]CONTROLTYPEID) callconv(.winapi) HRESULT = null, // 21
    get_CurrentLocalizedControlType: VtblSlot = null, // 22
    get_CurrentName: ?*const fn ([*c]IUIAutomationElement, [*c]BSTR) callconv(.winapi) HRESULT = null, // 23
    get_CurrentAcceleratorKey: VtblSlot = null, // 24
    get_CurrentAccessKey: VtblSlot = null, // 25
    get_CurrentHasKeyboardFocus: ?*const fn ([*c]IUIAutomationElement, [*c]BOOL) callconv(.winapi) HRESULT = null, // 26
    get_CurrentIsKeyboardFocusable: ?*const fn ([*c]IUIAutomationElement, [*c]BOOL) callconv(.winapi) HRESULT = null, // 27
    get_CurrentIsEnabled: ?*const fn ([*c]IUIAutomationElement, [*c]BOOL) callconv(.winapi) HRESULT = null, // 28
    get_CurrentAutomationId: ?*const fn ([*c]IUIAutomationElement, [*c]BSTR) callconv(.winapi) HRESULT = null, // 29
    get_CurrentClassName: ?*const fn ([*c]IUIAutomationElement, [*c]BSTR) callconv(.winapi) HRESULT = null, // 30
    get_CurrentHelpText: VtblSlot = null, // 31
    get_CurrentCulture: VtblSlot = null, // 32
    get_CurrentIsControlElement: VtblSlot = null, // 33
    get_CurrentIsContentElement: VtblSlot = null, // 34
    get_CurrentIsPassword: VtblSlot = null, // 35
    get_CurrentNativeWindowHandle: ?*const fn ([*c]IUIAutomationElement, [*c]UIA_HWND) callconv(.winapi) HRESULT = null, // 36
    get_CurrentItemType: VtblSlot = null, // 37
    get_CurrentIsOffscreen: ?*const fn ([*c]IUIAutomationElement, [*c]BOOL) callconv(.winapi) HRESULT = null, // 38
    get_CurrentOrientation: VtblSlot = null, // 39
    get_CurrentFrameworkId: VtblSlot = null, // 40
    get_CurrentIsRequiredForForm: VtblSlot = null, // 41
    get_CurrentItemStatus: VtblSlot = null, // 42
    get_CurrentBoundingRectangle: ?*const fn ([*c]IUIAutomationElement, [*c]RECT) callconv(.winapi) HRESULT = null, // 43
    get_CurrentLabeledBy: VtblSlot = null, // 44
    get_CurrentAriaRole: VtblSlot = null, // 45
    get_CurrentAriaProperties: VtblSlot = null, // 46
    get_CurrentIsDataValidForForm: VtblSlot = null, // 47
    get_CurrentControllerFor: VtblSlot = null, // 48
    get_CurrentDescribedBy: VtblSlot = null, // 49
    get_CurrentFlowsTo: VtblSlot = null, // 50
    get_CurrentProviderDescription: VtblSlot = null, // 51
    get_CachedProcessId: ?*const fn ([*c]IUIAutomationElement, [*c]c_int) callconv(.winapi) HRESULT = null, // 52
    get_CachedControlType: ?*const fn ([*c]IUIAutomationElement, [*c]CONTROLTYPEID) callconv(.winapi) HRESULT = null, // 53
    get_CachedLocalizedControlType: VtblSlot = null, // 54
    get_CachedName: ?*const fn ([*c]IUIAutomationElement, [*c]BSTR) callconv(.winapi) HRESULT = null, // 55
    get_CachedAcceleratorKey: VtblSlot = null, // 56
    get_CachedAccessKey: VtblSlot = null, // 57
    get_CachedHasKeyboardFocus: ?*const fn ([*c]IUIAutomationElement, [*c]BOOL) callconv(.winapi) HRESULT = null, // 58
    get_CachedIsKeyboardFocusable: ?*const fn ([*c]IUIAutomationElement, [*c]BOOL) callconv(.winapi) HRESULT = null, // 59
    get_CachedIsEnabled: ?*const fn ([*c]IUIAutomationElement, [*c]BOOL) callconv(.winapi) HRESULT = null, // 60
    get_CachedAutomationId: ?*const fn ([*c]IUIAutomationElement, [*c]BSTR) callconv(.winapi) HRESULT = null, // 61
    get_CachedClassName: ?*const fn ([*c]IUIAutomationElement, [*c]BSTR) callconv(.winapi) HRESULT = null, // 62
    get_CachedHelpText: VtblSlot = null, // 63
    get_CachedCulture: VtblSlot = null, // 64
    get_CachedIsControlElement: VtblSlot = null, // 65
    get_CachedIsContentElement: VtblSlot = null, // 66
    get_CachedIsPassword: VtblSlot = null, // 67
    get_CachedNativeWindowHandle: ?*const fn ([*c]IUIAutomationElement, [*c]UIA_HWND) callconv(.winapi) HRESULT = null, // 68
    get_CachedItemType: VtblSlot = null, // 69
    get_CachedIsOffscreen: ?*const fn ([*c]IUIAutomationElement, [*c]BOOL) callconv(.winapi) HRESULT = null, // 70
    get_CachedOrientation: VtblSlot = null, // 71
    get_CachedFrameworkId: VtblSlot = null, // 72
    get_CachedIsRequiredForForm: VtblSlot = null, // 73
    get_CachedItemStatus: VtblSlot = null, // 74
    get_CachedBoundingRectangle: ?*const fn ([*c]IUIAutomationElement, [*c]RECT) callconv(.winapi) HRESULT = null, // 75
    get_CachedLabeledBy: VtblSlot = null, // 76
    get_CachedAriaRole: VtblSlot = null, // 77
    get_CachedAriaProperties: VtblSlot = null, // 78
    get_CachedIsDataValidForForm: VtblSlot = null, // 79
    get_CachedControllerFor: VtblSlot = null, // 80
    get_CachedDescribedBy: VtblSlot = null, // 81
    get_CachedFlowsTo: VtblSlot = null, // 82
    get_CachedProviderDescription: VtblSlot = null, // 83
    GetClickablePoint: ?*const fn ([*c]IUIAutomationElement, [*c]POINT, [*c]BOOL) callconv(.winapi) HRESULT = null, // 84
};

pub const IUIAutomation = extern struct { lpVtbl: *const IUIAutomationVtbl };
pub const IUIAutomationVtbl = extern struct {
    QueryInterface: VtblSlot = null, // 0
    AddRef: ?*const fn ([*c]IUIAutomation) callconv(.winapi) ULONG = null, // 1
    Release: ?*const fn ([*c]IUIAutomation) callconv(.winapi) ULONG = null, // 2
    CompareElements: ?*const fn ([*c]IUIAutomation, [*c]IUIAutomationElement, [*c]IUIAutomationElement, [*c]BOOL) callconv(.winapi) HRESULT = null, // 3
    CompareRuntimeIds: VtblSlot = null, // 4
    GetRootElement: ?*const fn ([*c]IUIAutomation, [*c][*c]IUIAutomationElement) callconv(.winapi) HRESULT = null, // 5
    ElementFromHandle: ?*const fn ([*c]IUIAutomation, UIA_HWND, [*c][*c]IUIAutomationElement) callconv(.winapi) HRESULT = null, // 6
    ElementFromPoint: ?*const fn ([*c]IUIAutomation, POINT, [*c][*c]IUIAutomationElement) callconv(.winapi) HRESULT = null, // 7
    GetFocusedElement: ?*const fn ([*c]IUIAutomation, [*c][*c]IUIAutomationElement) callconv(.winapi) HRESULT = null, // 8
    GetRootElementBuildCache: VtblSlot = null, // 9
    ElementFromHandleBuildCache: ?*const fn ([*c]IUIAutomation, UIA_HWND, [*c]IUIAutomationCacheRequest, [*c][*c]IUIAutomationElement) callconv(.winapi) HRESULT = null, // 10
    ElementFromPointBuildCache: ?*const fn ([*c]IUIAutomation, POINT, [*c]IUIAutomationCacheRequest, [*c][*c]IUIAutomationElement) callconv(.winapi) HRESULT = null, // 11
    GetFocusedElementBuildCache: ?*const fn ([*c]IUIAutomation, [*c]IUIAutomationCacheRequest, [*c][*c]IUIAutomationElement) callconv(.winapi) HRESULT = null, // 12
    CreateTreeWalker: ?*const fn ([*c]IUIAutomation, [*c]IUIAutomationCondition, [*c][*c]IUIAutomationTreeWalker) callconv(.winapi) HRESULT = null, // 13
    get_ControlViewWalker: ?*const fn ([*c]IUIAutomation, [*c][*c]IUIAutomationTreeWalker) callconv(.winapi) HRESULT = null, // 14
    get_ContentViewWalker: VtblSlot = null, // 15
    get_RawViewWalker: ?*const fn ([*c]IUIAutomation, [*c][*c]IUIAutomationTreeWalker) callconv(.winapi) HRESULT = null, // 16
    get_RawViewCondition: VtblSlot = null, // 17
    get_ControlViewCondition: ?*const fn ([*c]IUIAutomation, [*c][*c]IUIAutomationCondition) callconv(.winapi) HRESULT = null, // 18
    get_ContentViewCondition: VtblSlot = null, // 19
    CreateCacheRequest: ?*const fn ([*c]IUIAutomation, [*c][*c]IUIAutomationCacheRequest) callconv(.winapi) HRESULT = null, // 20
    CreateTrueCondition: VtblSlot = null, // 21
    CreateFalseCondition: VtblSlot = null, // 22
    CreatePropertyCondition: ?*const fn ([*c]IUIAutomation, PROPERTYID, VARIANT, [*c][*c]IUIAutomationCondition) callconv(.winapi) HRESULT = null, // 23
    CreatePropertyConditionEx: VtblSlot = null, // 24
    CreateAndCondition: ?*const fn ([*c]IUIAutomation, [*c]IUIAutomationCondition, [*c]IUIAutomationCondition, [*c][*c]IUIAutomationCondition) callconv(.winapi) HRESULT = null, // 25
    CreateAndConditionFromArray: VtblSlot = null, // 26
    CreateAndConditionFromNativeArray: VtblSlot = null, // 27
    CreateOrCondition: ?*const fn ([*c]IUIAutomation, [*c]IUIAutomationCondition, [*c]IUIAutomationCondition, [*c][*c]IUIAutomationCondition) callconv(.winapi) HRESULT = null, // 28
    CreateOrConditionFromArray: VtblSlot = null, // 29
    CreateOrConditionFromNativeArray: VtblSlot = null, // 30
    CreateNotCondition: VtblSlot = null, // 31
    _tail: [26]VtblSlot = @splat(null), // 32..57
};

pub const IUIAutomation2 = extern struct { lpVtbl: *const IUIAutomation2Vtbl };
const IUIAutomation2Vtbl = extern struct {
    base: IUIAutomationVtbl = .{}, // 0..57
    get_AutoSetFocus: VtblSlot = null, // 58
    put_AutoSetFocus: VtblSlot = null, // 59
    get_ConnectionTimeout: VtblSlot = null, // 60
    put_ConnectionTimeout: ?*const fn ([*c]IUIAutomation2, DWORD) callconv(.winapi) HRESULT = null, // 61
    get_TransactionTimeout: VtblSlot = null, // 62
    put_TransactionTimeout: ?*const fn ([*c]IUIAutomation2, DWORD) callconv(.winapi) HRESULT = null, // 63
};

pub const IUIAutomationValuePattern = extern struct { lpVtbl: *const IUIAutomationValuePatternVtbl };
pub const IUIAutomationValuePatternVtbl = extern struct {
    QueryInterface: VtblSlot = null, // 0
    AddRef: ?*const fn ([*c]IUIAutomationValuePattern) callconv(.winapi) ULONG = null, // 1
    Release: ?*const fn ([*c]IUIAutomationValuePattern) callconv(.winapi) ULONG = null, // 2
    SetValue: VtblSlot = null, // 3
    get_CurrentValue: ?*const fn ([*c]IUIAutomationValuePattern, [*c]BSTR) callconv(.winapi) HRESULT = null, // 4
    get_CurrentIsReadOnly: ?*const fn ([*c]IUIAutomationValuePattern, [*c]BOOL) callconv(.winapi) HRESULT = null, // 5
    get_CachedValue: ?*const fn ([*c]IUIAutomationValuePattern, [*c]BSTR) callconv(.winapi) HRESULT = null, // 6
    get_CachedIsReadOnly: ?*const fn ([*c]IUIAutomationValuePattern, [*c]BOOL) callconv(.winapi) HRESULT = null, // 7
};

pub const IUIAutomationTextRange = extern struct { lpVtbl: *const IUIAutomationTextRangeVtbl };
pub const IUIAutomationTextRangeVtbl = extern struct {
    QueryInterface: VtblSlot = null, // 0
    AddRef: ?*const fn ([*c]IUIAutomationTextRange) callconv(.winapi) ULONG = null, // 1
    Release: ?*const fn ([*c]IUIAutomationTextRange) callconv(.winapi) ULONG = null, // 2
    Clone: ?*const fn ([*c]IUIAutomationTextRange, [*c][*c]IUIAutomationTextRange) callconv(.winapi) HRESULT = null, // 3
    Compare: VtblSlot = null, // 4
    CompareEndpoints: VtblSlot = null, // 5
    ExpandToEnclosingUnit: VtblSlot = null, // 6
    FindAttribute: VtblSlot = null, // 7
    FindText: VtblSlot = null, // 8
    GetAttributeValue: ?*const fn ([*c]IUIAutomationTextRange, TEXTATTRIBUTEID, [*c]VARIANT) callconv(.winapi) HRESULT = null, // 9
    GetBoundingRectangles: VtblSlot = null, // 10
    GetEnclosingElement: VtblSlot = null, // 11
    GetText: VtblSlot = null, // 12
    Move: VtblSlot = null, // 13
    MoveEndpointByUnit: VtblSlot = null, // 14
    MoveEndpointByRange: ?*const fn ([*c]IUIAutomationTextRange, TextPatternRangeEndpoint, [*c]IUIAutomationTextRange, TextPatternRangeEndpoint) callconv(.winapi) HRESULT = null, // 15
    Select: VtblSlot = null, // 16
    AddToSelection: VtblSlot = null, // 17
    RemoveFromSelection: VtblSlot = null, // 18
    ScrollIntoView: VtblSlot = null, // 19
    GetChildren: VtblSlot = null, // 20
};

pub const IUIAutomationTextPattern = extern struct { lpVtbl: *const IUIAutomationTextPatternVtbl };
pub const IUIAutomationTextPatternVtbl = extern struct {
    QueryInterface: VtblSlot = null, // 0
    AddRef: ?*const fn ([*c]IUIAutomationTextPattern) callconv(.winapi) ULONG = null, // 1
    Release: ?*const fn ([*c]IUIAutomationTextPattern) callconv(.winapi) ULONG = null, // 2
    RangeFromPoint: VtblSlot = null, // 3
    RangeFromChild: VtblSlot = null, // 4
    GetSelection: VtblSlot = null, // 5
    GetVisibleRanges: VtblSlot = null, // 6
    get_DocumentRange: ?*const fn ([*c]IUIAutomationTextPattern, [*c][*c]IUIAutomationTextRange) callconv(.winapi) HRESULT = null, // 7
    get_SupportedTextSelection: VtblSlot = null, // 8
};

pub const IUIAutomationInvokePattern = extern struct { lpVtbl: *const IUIAutomationInvokePatternVtbl };
pub const IUIAutomationInvokePatternVtbl = extern struct {
    QueryInterface: VtblSlot = null, // 0
    AddRef: ?*const fn ([*c]IUIAutomationInvokePattern) callconv(.winapi) ULONG = null, // 1
    Release: ?*const fn ([*c]IUIAutomationInvokePattern) callconv(.winapi) ULONG = null, // 2
    Invoke: ?*const fn ([*c]IUIAutomationInvokePattern) callconv(.winapi) HRESULT = null, // 3
};

pub const IUIAutomationLegacyIAccessiblePattern = extern struct { lpVtbl: *const IUIAutomationLegacyIAccessiblePatternVtbl };
pub const IUIAutomationLegacyIAccessiblePatternVtbl = extern struct {
    QueryInterface: VtblSlot = null, // 0
    AddRef: ?*const fn ([*c]IUIAutomationLegacyIAccessiblePattern) callconv(.winapi) ULONG = null, // 1
    Release: ?*const fn ([*c]IUIAutomationLegacyIAccessiblePattern) callconv(.winapi) ULONG = null, // 2
    Select: VtblSlot = null, // 3
    DoDefaultAction: ?*const fn ([*c]IUIAutomationLegacyIAccessiblePattern) callconv(.winapi) HRESULT = null, // 4
    SetValue: VtblSlot = null, // 5
    get_CurrentChildId: VtblSlot = null, // 6
    get_CurrentName: VtblSlot = null, // 7
    get_CurrentValue: VtblSlot = null, // 8
    get_CurrentDescription: VtblSlot = null, // 9
    get_CurrentRole: ?*const fn ([*c]IUIAutomationLegacyIAccessiblePattern, [*c]DWORD) callconv(.winapi) HRESULT = null, // 10
    get_CurrentState: VtblSlot = null, // 11
    get_CurrentHelp: VtblSlot = null, // 12
    get_CurrentKeyboardShortcut: VtblSlot = null, // 13
    GetCurrentSelection: VtblSlot = null, // 14
    get_CurrentDefaultAction: VtblSlot = null, // 15
    get_CachedChildId: VtblSlot = null, // 16
    get_CachedName: VtblSlot = null, // 17
    get_CachedValue: VtblSlot = null, // 18
    get_CachedDescription: VtblSlot = null, // 19
    get_CachedRole: ?*const fn ([*c]IUIAutomationLegacyIAccessiblePattern, [*c]DWORD) callconv(.winapi) HRESULT = null, // 20
    get_CachedState: VtblSlot = null, // 21
    get_CachedHelp: VtblSlot = null, // 22
    get_CachedKeyboardShortcut: VtblSlot = null, // 23
    GetCachedSelection: VtblSlot = null, // 24
    get_CachedDefaultAction: VtblSlot = null, // 25
    GetIAccessible: VtblSlot = null, // 26
};

// ── OleAut32 externs ─────────────────────────────────────────────────────────
pub extern "oleaut32" fn SysAllocStringLen(strIn: ?[*]const u16, ui: UINT) callconv(.winapi) BSTR;
pub extern "oleaut32" fn SysStringLen(pbstr: BSTR) callconv(.winapi) UINT;
pub extern "oleaut32" fn SysFreeString(bstrString: BSTR) callconv(.winapi) void;
pub extern "oleaut32" fn VariantClear(pvarg: *VARIANT) callconv(.winapi) HRESULT;
pub extern "oleaut32" fn SafeArrayCreateVector(vt: VARTYPE, lLbound: LONG, cElements: ULONG) callconv(.winapi) [*c]SAFEARRAY;
pub extern "oleaut32" fn SafeArrayGetDim(psa: [*c]SAFEARRAY) callconv(.winapi) UINT;
pub extern "oleaut32" fn SafeArrayGetElemsize(psa: [*c]SAFEARRAY) callconv(.winapi) UINT;
pub extern "oleaut32" fn SafeArrayGetLBound(psa: [*c]SAFEARRAY, nDim: UINT, plLbound: *LONG) callconv(.winapi) HRESULT;
pub extern "oleaut32" fn SafeArrayGetUBound(psa: [*c]SAFEARRAY, nDim: UINT, plUbound: *LONG) callconv(.winapi) HRESULT;
pub extern "oleaut32" fn SafeArrayAccessData(psa: [*c]SAFEARRAY, ppvData: *?*anyopaque) callconv(.winapi) HRESULT;
pub extern "oleaut32" fn SafeArrayUnaccessData(psa: [*c]SAFEARRAY) callconv(.winapi) HRESULT;
pub extern "oleaut32" fn SafeArrayDestroy(psa: [*c]SAFEARRAY) callconv(.winapi) HRESULT;

// ── Comptime Win64 ABI layout & COM Vtbl slot assertions ─────────────────────
comptime {
    std.debug.assert(@sizeOf(VARIANT) == 24 and @offsetOf(VARIANT, "vt") == 0 and @offsetOf(VARIANT, "data") == 8);
    std.debug.assert(@sizeOf(SAFEARRAYBOUND) == 8 and @offsetOf(SAFEARRAYBOUND, "lLbound") == 4);
    std.debug.assert(@sizeOf(SAFEARRAY) == 32 and @offsetOf(SAFEARRAY, "pvData") == 16 and @offsetOf(SAFEARRAY, "rgsabound") == 24);

    std.debug.assert(@sizeOf(IUIAutomationConditionVtbl) == 24);
    std.debug.assert(@sizeOf(IUIAutomationCacheRequestVtbl) == 96 and @offsetOf(IUIAutomationCacheRequestVtbl, "AddProperty") == 3 * 8 and @offsetOf(IUIAutomationCacheRequestVtbl, "AddPattern") == 4 * 8);
    std.debug.assert(@sizeOf(IUIAutomationElementArrayVtbl) == 40 and @offsetOf(IUIAutomationElementArrayVtbl, "get_Length") == 3 * 8 and @offsetOf(IUIAutomationElementArrayVtbl, "GetElement") == 4 * 8);
    std.debug.assert(@sizeOf(IUIAutomationTreeWalkerVtbl) == 128 and @offsetOf(IUIAutomationTreeWalkerVtbl, "GetParentElement") == 3 * 8 and @offsetOf(IUIAutomationTreeWalkerVtbl, "NormalizeElement") == 8 * 8 and @offsetOf(IUIAutomationTreeWalkerVtbl, "GetParentElementBuildCache") == 9 * 8 and @offsetOf(IUIAutomationTreeWalkerVtbl, "GetFirstChildElementBuildCache") == 10 * 8 and @offsetOf(IUIAutomationTreeWalkerVtbl, "GetNextSiblingElementBuildCache") == 12 * 8 and @offsetOf(IUIAutomationTreeWalkerVtbl, "NormalizeElementBuildCache") == 14 * 8);
    std.debug.assert(@sizeOf(IUIAutomationElementVtbl) == 680 and
        @offsetOf(IUIAutomationElementVtbl, "SetFocus") == 3 * 8 and
        @offsetOf(IUIAutomationElementVtbl, "GetRuntimeId") == 4 * 8 and
        @offsetOf(IUIAutomationElementVtbl, "FindFirst") == 5 * 8 and
        @offsetOf(IUIAutomationElementVtbl, "FindAll") == 6 * 8 and
        @offsetOf(IUIAutomationElementVtbl, "FindAllBuildCache") == 8 * 8 and
        @offsetOf(IUIAutomationElementVtbl, "BuildUpdatedCache") == 9 * 8 and
        @offsetOf(IUIAutomationElementVtbl, "GetCachedPropertyValue") == 12 * 8 and
        @offsetOf(IUIAutomationElementVtbl, "GetCurrentPatternAs") == 14 * 8 and
        @offsetOf(IUIAutomationElementVtbl, "GetCachedPatternAs") == 15 * 8 and
        @offsetOf(IUIAutomationElementVtbl, "get_CurrentControlType") == 21 * 8 and
        @offsetOf(IUIAutomationElementVtbl, "get_CurrentName") == 23 * 8 and
        @offsetOf(IUIAutomationElementVtbl, "get_CurrentHasKeyboardFocus") == 26 * 8 and
        @offsetOf(IUIAutomationElementVtbl, "get_CurrentIsEnabled") == 28 * 8 and
        @offsetOf(IUIAutomationElementVtbl, "get_CurrentAutomationId") == 29 * 8 and
        @offsetOf(IUIAutomationElementVtbl, "get_CurrentClassName") == 30 * 8 and
        @offsetOf(IUIAutomationElementVtbl, "get_CurrentNativeWindowHandle") == 36 * 8 and
        @offsetOf(IUIAutomationElementVtbl, "get_CurrentIsOffscreen") == 38 * 8 and
        @offsetOf(IUIAutomationElementVtbl, "get_CurrentBoundingRectangle") == 43 * 8 and
        @offsetOf(IUIAutomationElementVtbl, "get_CachedControlType") == 53 * 8 and
        @offsetOf(IUIAutomationElementVtbl, "get_CachedName") == 55 * 8 and
        @offsetOf(IUIAutomationElementVtbl, "get_CachedHasKeyboardFocus") == 58 * 8 and
        @offsetOf(IUIAutomationElementVtbl, "get_CachedIsEnabled") == 60 * 8 and
        @offsetOf(IUIAutomationElementVtbl, "get_CachedAutomationId") == 61 * 8 and
        @offsetOf(IUIAutomationElementVtbl, "get_CachedClassName") == 62 * 8 and
        @offsetOf(IUIAutomationElementVtbl, "get_CachedNativeWindowHandle") == 68 * 8 and
        @offsetOf(IUIAutomationElementVtbl, "get_CachedIsOffscreen") == 70 * 8 and
        @offsetOf(IUIAutomationElementVtbl, "GetClickablePoint") == 84 * 8);
    std.debug.assert(@sizeOf(IUIAutomationVtbl) == 464 and
        @offsetOf(IUIAutomationVtbl, "CompareElements") == 3 * 8 and
        @offsetOf(IUIAutomationVtbl, "GetRootElement") == 5 * 8 and
        @offsetOf(IUIAutomationVtbl, "ElementFromHandle") == 6 * 8 and
        @offsetOf(IUIAutomationVtbl, "ElementFromPoint") == 7 * 8 and
        @offsetOf(IUIAutomationVtbl, "GetFocusedElement") == 8 * 8 and
        @offsetOf(IUIAutomationVtbl, "ElementFromPointBuildCache") == 11 * 8 and
        @offsetOf(IUIAutomationVtbl, "GetFocusedElementBuildCache") == 12 * 8 and
        @offsetOf(IUIAutomationVtbl, "CreateTreeWalker") == 13 * 8 and
        @offsetOf(IUIAutomationVtbl, "get_ControlViewWalker") == 14 * 8 and
        @offsetOf(IUIAutomationVtbl, "get_RawViewWalker") == 16 * 8 and
        @offsetOf(IUIAutomationVtbl, "get_ControlViewCondition") == 18 * 8 and
        @offsetOf(IUIAutomationVtbl, "CreateCacheRequest") == 20 * 8 and
        @offsetOf(IUIAutomationVtbl, "CreatePropertyCondition") == 23 * 8 and
        @offsetOf(IUIAutomationVtbl, "CreateAndCondition") == 25 * 8 and
        @offsetOf(IUIAutomationVtbl, "CreateOrCondition") == 28 * 8);
    std.debug.assert(@sizeOf(IUIAutomation2Vtbl) == 512 and
        @offsetOf(IUIAutomation2Vtbl, "put_ConnectionTimeout") == 61 * 8 and
        @offsetOf(IUIAutomation2Vtbl, "put_TransactionTimeout") == 63 * 8);
    std.debug.assert(@sizeOf(IUIAutomationValuePatternVtbl) == 64 and
        @offsetOf(IUIAutomationValuePatternVtbl, "get_CurrentValue") == 4 * 8 and
        @offsetOf(IUIAutomationValuePatternVtbl, "get_CurrentIsReadOnly") == 5 * 8 and
        @offsetOf(IUIAutomationValuePatternVtbl, "get_CachedValue") == 6 * 8 and
        @offsetOf(IUIAutomationValuePatternVtbl, "get_CachedIsReadOnly") == 7 * 8);
    std.debug.assert(@sizeOf(IUIAutomationTextRangeVtbl) == 168 and
        @offsetOf(IUIAutomationTextRangeVtbl, "Clone") == 3 * 8 and
        @offsetOf(IUIAutomationTextRangeVtbl, "GetAttributeValue") == 9 * 8 and
        @offsetOf(IUIAutomationTextRangeVtbl, "MoveEndpointByRange") == 15 * 8);
    std.debug.assert(@sizeOf(IUIAutomationTextPatternVtbl) == 72 and @offsetOf(IUIAutomationTextPatternVtbl, "get_DocumentRange") == 7 * 8);
    std.debug.assert(@sizeOf(IUIAutomationInvokePatternVtbl) == 32 and @offsetOf(IUIAutomationInvokePatternVtbl, "Invoke") == 3 * 8);
    std.debug.assert(@sizeOf(IUIAutomationLegacyIAccessiblePatternVtbl) == 216 and
        @offsetOf(IUIAutomationLegacyIAccessiblePatternVtbl, "DoDefaultAction") == 4 * 8 and
        @offsetOf(IUIAutomationLegacyIAccessiblePatternVtbl, "get_CurrentRole") == 10 * 8 and
        @offsetOf(IUIAutomationLegacyIAccessiblePatternVtbl, "get_CachedRole") == 20 * 8);
}
