//! Level-3 Worker UIA facade: Client cache lifecycle and re-exports over the UIA DAG sub-modules.
const std = @import("std");
const domain = @import("domain");
const youtube = domain.youtube;
const fixed_lru = @import("fixed_lru.zig");
const wait_budget = @import("wait_budget.zig");
const uia_doc = @import("uia_document.zig");
const uia_addr = @import("uia_address.zig");
const uia_in = @import("uia_input.zig");
const win = @import("windows.zig");
const sdk = win.sdk;
const objectPtr = win.objectPtr;
const objectOrNullPtr = win.objectOrNullPtr;

pub const WaitBudget = wait_budget.WaitBudget;
pub const default_cold_document_wait_ms = wait_budget.default_cold_document_wait_ms;
pub const default_cold_document_poll_ms = wait_budget.default_cold_document_poll_ms;
pub const Video = uia_doc.Video;
pub const DocumentLookup = uia_doc.DocumentLookup;
pub const Address = uia_doc.Address;
pub const Window = uia_doc.Window;
pub const AncestorWalker = uia_doc.AncestorWalker;
pub const ElementArrayIter = uia_doc.ElementArrayIter;
pub const RequestObservation = uia_doc.RequestObservation;
pub const address_cache_max = uia_addr.address_cache_max;
pub const max_dom_ancestor_depth = uia_doc.max_dom_ancestor_depth;

pub const CacheKind = enum {
    document,
    chrome_light,
    still_focused,
    focused,
    address,
    address_value,
    ancestor,
    chat,
    launcher,
    reaction_check,
    reaction_send,
    reaction_send_cached,
    reaction_capture,
};

const CacheSpec = struct {
    properties: []const i32,
    patterns: []const i32 = &.{},
};

const cache_specs = std.EnumArray(CacheKind, CacheSpec).init(.{
    .document = .{
        .properties = &.{
            sdk.UIA_IsOffscreenPropertyId,
            sdk.UIA_ControlTypePropertyId,
            sdk.UIA_NativeWindowHandlePropertyId,
        },
    },
    .chrome_light = .{
        .properties = &.{
            sdk.UIA_ControlTypePropertyId,
            sdk.UIA_IsEnabledPropertyId,
            sdk.UIA_IsOffscreenPropertyId,
        },
    },
    .still_focused = .{
        .properties = &.{
            sdk.UIA_HasKeyboardFocusPropertyId,
            sdk.UIA_IsEnabledPropertyId,
            sdk.UIA_IsOffscreenPropertyId,
            sdk.UIA_ValueIsReadOnlyPropertyId,
        },
        .patterns = &.{ sdk.UIA_ValuePatternId, sdk.UIA_TextPatternId },
    },
    .focused = .{
        .properties = &.{
            sdk.UIA_HasKeyboardFocusPropertyId,
            sdk.UIA_AutomationIdPropertyId,
            sdk.UIA_NamePropertyId,
            sdk.UIA_ClassNamePropertyId,
            sdk.UIA_IsEnabledPropertyId,
            sdk.UIA_IsOffscreenPropertyId,
            sdk.UIA_ControlTypePropertyId,
            sdk.UIA_NativeWindowHandlePropertyId,
            sdk.UIA_ValueIsReadOnlyPropertyId,
        },
        .patterns = &.{ sdk.UIA_ValuePatternId, sdk.UIA_TextPatternId },
    },
    .address = .{
        .properties = &.{
            sdk.UIA_AutomationIdPropertyId,
            sdk.UIA_NamePropertyId,
            sdk.UIA_ControlTypePropertyId,
            sdk.UIA_NativeWindowHandlePropertyId,
            sdk.UIA_IsEnabledPropertyId,
            sdk.UIA_IsOffscreenPropertyId,
            sdk.UIA_HasKeyboardFocusPropertyId,
            sdk.UIA_ValueValuePropertyId,
        },
        .patterns = &.{sdk.UIA_ValuePatternId},
    },
    .address_value = .{
        .properties = &.{
            sdk.UIA_IsOffscreenPropertyId,
            sdk.UIA_HasKeyboardFocusPropertyId,
            sdk.UIA_ValueValuePropertyId,
        },
        .patterns = &.{sdk.UIA_ValuePatternId},
    },
    .ancestor = .{
        .properties = &.{
            sdk.UIA_ControlTypePropertyId,
            sdk.UIA_NativeWindowHandlePropertyId,
            sdk.UIA_AutomationIdPropertyId,
            sdk.UIA_ClassNamePropertyId,
            sdk.UIA_IsOffscreenPropertyId,
        },
    },
    .chat = .{
        .properties = &.{
            sdk.UIA_AutomationIdPropertyId,
            sdk.UIA_ClassNamePropertyId,
            sdk.UIA_NamePropertyId,
            sdk.UIA_IsEnabledPropertyId,
            sdk.UIA_IsOffscreenPropertyId,
            sdk.UIA_ControlTypePropertyId,
            sdk.UIA_NativeWindowHandlePropertyId,
            sdk.UIA_ValueIsReadOnlyPropertyId,
        },
        .patterns = &.{ sdk.UIA_ValuePatternId, sdk.UIA_TextPatternId },
    },
    .launcher = .{
        .properties = &.{
            sdk.UIA_IsEnabledPropertyId,
            sdk.UIA_IsOffscreenPropertyId,
            sdk.UIA_AutomationIdPropertyId,
            sdk.UIA_ClassNamePropertyId,
            sdk.UIA_NamePropertyId,
            sdk.UIA_ControlTypePropertyId,
            sdk.UIA_NativeWindowHandlePropertyId,
        },
    },
    .reaction_check = .{
        .properties = &.{
            sdk.UIA_NamePropertyId,
            sdk.UIA_AutomationIdPropertyId,
            sdk.UIA_ClassNamePropertyId,
            sdk.UIA_ControlTypePropertyId,
            sdk.UIA_RuntimeIdPropertyId,
            sdk.UIA_IsOffscreenPropertyId,
            sdk.UIA_IsEnabledPropertyId,
        },
    },
    .reaction_send = .{
        .properties = &.{
            sdk.UIA_NamePropertyId,
            sdk.UIA_AutomationIdPropertyId,
            sdk.UIA_ClassNamePropertyId,
            sdk.UIA_ControlTypePropertyId,
            sdk.UIA_RuntimeIdPropertyId,
            sdk.UIA_IsOffscreenPropertyId,
            sdk.UIA_IsEnabledPropertyId,
            sdk.UIA_LegacyIAccessibleRolePropertyId,
        },
        .patterns = &.{ sdk.UIA_InvokePatternId, sdk.UIA_LegacyIAccessiblePatternId },
    },
    .reaction_send_cached = .{
        .properties = &.{
            sdk.UIA_NamePropertyId,
            sdk.UIA_AutomationIdPropertyId,
            sdk.UIA_ClassNamePropertyId,
            sdk.UIA_ControlTypePropertyId,
            sdk.UIA_IsOffscreenPropertyId,
            sdk.UIA_IsEnabledPropertyId,
        },
        .patterns = &.{sdk.UIA_InvokePatternId},
    },
    .reaction_capture = .{
        .properties = &.{
            sdk.UIA_NamePropertyId,
            sdk.UIA_AutomationIdPropertyId,
            sdk.UIA_ClassNamePropertyId,
            sdk.UIA_ControlTypePropertyId,
            sdk.UIA_IsOffscreenPropertyId,
            sdk.UIA_IsEnabledPropertyId,
            sdk.UIA_BoundingRectanglePropertyId,
        },
    },
});

pub const Client = struct {
    automation: win.ComPtr(win.Automation),
    raw: win.ComPtr(win.Walker),
    control: win.ComPtr(win.Walker),
    address_controls: win.ComPtr(win.Condition),
    caches: std.EnumArray(CacheKind, win.ComPtr(win.CacheRequest)) = std.EnumArray(CacheKind, win.ComPtr(win.CacheRequest)).initFill(.{}),
    control_view_condition: win.ComPtr(win.Condition) = .{},
    focused_descendant: win.ComPtr(win.Condition) = .{},
    document_condition: win.ComPtr(win.Condition) = .{},
    visible_document_condition: win.ComPtr(win.Condition) = .{},
    chat_condition: win.ComPtr(win.Condition) = .{},
    launcher_condition: win.ComPtr(win.Condition) = .{},
    windows: fixed_lru.FixedLru(Window, address_cache_max) = .{},
    cold_document_wait_ms: u64 = default_cold_document_wait_ms,
    cold_document_poll_ms: u64 = default_cold_document_poll_ms,

    pub const InspectedInput = uia_in.InspectedInput;
    pub const DocumentLookupResult = uia_doc.DocumentLookupResult;
    pub const ForegroundDocument = uia_doc.ForegroundDocument;
    pub const DocumentActiveState = uia_doc.DocumentActiveState;
    pub const FocusedInput = uia_in.FocusedInput;
    pub const FocusedInputResult = uia_in.FocusedInputResult;

    pub fn init() !Client {
        var automation = win.ComPtr(win.Automation).fromOwned(try win.acquire());
        errdefer {
            automation.deinit();
            sdk.CoUninitialize();
        }
        var raw = try objectPtr(win.Walker, "get_RawViewWalker", automation.get().?, .{});
        errdefer raw.deinit();
        var control = try objectPtr(win.Walker, "get_ControlViewWalker", automation.get().?, .{});
        errdefer control.deinit();
        var address_controls = try uia_addr.addressCondition(automation.get().?);
        errdefer address_controls.deinit();
        return .{
            .automation = win.ComPtr(win.Automation).fromOwned(automation.take()),
            .raw = win.ComPtr(win.Walker).fromOwned(raw.take()),
            .control = win.ComPtr(win.Walker).fromOwned(control.take()),
            .address_controls = win.ComPtr(win.Condition).fromOwned(address_controls.take()),
        };
    }

    pub fn deinit(self: *Client) void {
        self.clearWindows();
        self.launcher_condition.deinit();
        self.chat_condition.deinit();
        self.visible_document_condition.deinit();
        self.document_condition.deinit();
        self.focused_descendant.deinit();
        self.control_view_condition.deinit();
        for (&self.caches.values) |*slot| slot.deinit();
        self.address_controls.deinit();
        self.control.deinit();
        self.raw.deinit();
        self.automation.deinit();
        sdk.CoUninitialize();
    }

    fn deinitWindow(_: void, window: *Window) void {
        window.deinit();
    }

    fn clearWindows(self: *Client) void {
        self.windows.clear({}, deinitWindow);
    }

    pub fn windowFor(self: *Client, hwnd: usize) !*Window {
        return uia_addr.windowFor(self, hwnd);
    }

    pub fn cacheFor(self: *Client, kind: CacheKind) !*win.CacheRequest {
        const slot = self.caches.getPtr(kind);
        if (slot.get()) |cached| return cached;
        const spec = cache_specs.get(kind);
        slot.* = try win.cacheRequestWithPatternsPtr(self.automation.get().?, spec.properties, spec.patterns);
        return slot.get().?;
    }

    pub fn documentCondition(self: *Client) !*win.Condition {
        if (self.document_condition.get()) |condition| return condition;
        self.document_condition = try win.integerConditionPtr(self.automation.get().?, sdk.UIA_ControlTypePropertyId, uia_doc.document_control_type);
        return self.document_condition.get().?;
    }

    pub fn visibleDocumentCondition(self: *Client) !*win.Condition {
        if (self.visible_document_condition.get()) |condition| return condition;
        const automation = self.automation.get().?;
        const doc = try self.documentCondition();
        var onscreen = try win.booleanConditionValuePtr(automation, sdk.UIA_IsOffscreenPropertyId, false);
        defer onscreen.deinit();
        self.visible_document_condition = try objectPtr(win.Condition, "CreateAndCondition", automation, .{ doc, onscreen.get().? });
        return self.visible_document_condition.get().?;
    }

    pub fn controlViewCondition(self: *Client) !*win.Condition {
        if (self.control_view_condition.get()) |condition| return condition;
        self.control_view_condition = try objectPtr(win.Condition, "get_ControlViewCondition", self.automation.get().?, .{});
        return self.control_view_condition.get().?;
    }

    pub fn documentCache(self: *Client) !*win.CacheRequest {
        return self.cacheFor(.document);
    }

    pub fn addressCache(self: *Client) !*win.CacheRequest {
        return self.cacheFor(.address);
    }

    pub fn addressValueCache(self: *Client) !*win.CacheRequest {
        return self.cacheFor(.address_value);
    }

    pub fn chatCondition(self: *Client) !*win.Condition {
        if (self.chat_condition.get()) |condition| return condition;
        const automation = self.automation.get().?;
        var focusable = try win.booleanConditionPtr(automation, sdk.UIA_IsKeyboardFocusablePropertyId);
        defer focusable.deinit();
        var value = try win.booleanConditionPtr(automation, sdk.UIA_IsValuePatternAvailablePropertyId);
        defer value.deinit();
        var text = try win.booleanConditionPtr(automation, sdk.UIA_IsTextPatternAvailablePropertyId);
        defer text.deinit();
        var editable = try objectPtr(win.Condition, "CreateOrCondition", automation, .{ value.get().?, text.get().? });
        defer editable.deinit();
        var base = try objectPtr(win.Condition, "CreateAndCondition", automation, .{ focusable.get().?, editable.get().? });
        defer base.deinit();
        self.chat_condition = try win.enabledVisibleConditionPtr(automation, base.get().?);
        return self.chat_condition.get().?;
    }

    pub fn ancestorCache(self: *Client) !*win.CacheRequest {
        return self.cacheFor(.ancestor);
    }

    pub fn chatCache(self: *Client) !*win.CacheRequest {
        return self.cacheFor(.chat);
    }

    pub fn launcherCondition(self: *Client) !*win.Condition {
        if (self.launcher_condition.get()) |condition| return condition;
        const automation = self.automation.get().?;
        var button = try win.integerConditionPtr(automation, sdk.UIA_ControlTypePropertyId, sdk.UIA_ButtonControlTypeId);
        defer button.deinit();
        var panel = try win.textConditionPtr(automation, sdk.UIA_AutomationIdPropertyId, "reaction-control-panel");
        defer panel.deinit();
        var base = try objectPtr(win.Condition, "CreateOrCondition", automation, .{ button.get().?, panel.get().? });
        defer base.deinit();
        self.launcher_condition = try win.enabledVisibleConditionPtr(automation, base.get().?);
        return self.launcher_condition.get().?;
    }

    pub fn launcherCache(self: *Client) !*win.CacheRequest {
        return self.cacheFor(.launcher);
    }

    pub fn readVideo(self: *Client, window: *Window) !?Video {
        const context = (try self.readVideoContext(window)) orelse return null;
        return context.id;
    }

    pub fn readVideoContext(self: *Client, window: *Window) !?youtube.VideoContext {
        return uia_addr.readVideoContext(self, window);
    }

    pub fn resolveInputAncestry(
        self: *Client,
        field: *win.Element,
        window: *Window,
        allocator: std.mem.Allocator,
        hints: youtube.CandidateHints,
        id: []const u8,
        want_document: bool,
        in_bound_page: bool,
    ) !InspectedInput {
        return uia_in.resolveInputAncestry(self, field, window, allocator, hints, id, want_document, in_bound_page);
    }

    pub fn documentOfWithCache(self: *Client, window: *Window, element: *win.Element) !win.ComPtr(win.Element) {
        return uia_doc.documentOfWithCache(self, window, element);
    }

    pub fn findDocumentObserved(self: *Client, window: *Window, lookup: DocumentLookup, obs: *RequestObservation) !ForegroundDocument {
        return self.findDocumentObservedBudgeted(window, lookup, obs, .{
            .max_wait_ms = self.cold_document_wait_ms,
            .poll_ms = self.cold_document_poll_ms,
        });
    }

    pub fn findDocumentObservedBudgeted(
        self: *Client,
        window: *Window,
        lookup: DocumentLookup,
        obs: *RequestObservation,
        initial_budget: WaitBudget,
    ) !ForegroundDocument {
        return uia_doc.findDocumentObservedBudgeted(self, window, lookup, obs, initial_budget);
    }

    pub fn documentIsActive(self: *Client, window: *Window, expected: *win.Element) !bool {
        return try self.documentActiveState(window, expected) == .active;
    }

    pub fn documentActiveState(self: *Client, window: *Window, expected: *win.Element) !DocumentActiveState {
        return self.documentActiveStateObserved(window, expected, null);
    }

    pub fn documentActiveStateObserved(self: *Client, window: *Window, expected: *win.Element, obs: ?*RequestObservation) !DocumentActiveState {
        return uia_doc.documentActiveStateObserved(self, window, expected, obs);
    }

    pub fn inDocumentCached(self: *Client, window: *Window, element: *win.Element, expected: *win.Element) !bool {
        return uia_doc.inDocumentCached(self, window, element, expected);
    }

    pub fn stillFocused(self: *Client, _: *Window, original: *win.Element) !bool {
        return uia_in.stillFocused(self, original);
    }

    pub fn root(self: *Client, hwnd: usize) !win.ComPtr(win.Element) {
        return objectPtr(win.Element, "ElementFromHandle", self.automation.get().?, .{@as(sdk.UIA_HWND, @ptrFromInt(hwnd))});
    }

    pub fn stillFocusedBuildCache(self: *Client) !win.ComPtr(win.Element) {
        const cache = try self.cacheFor(.still_focused);
        return objectOrNullPtr(win.Element, "GetFocusedElementBuildCache", self.automation.get().?, .{cache});
    }

    pub fn focusedBuildCache(self: *Client) !win.ComPtr(win.Element) {
        const cache = try self.cacheFor(.focused);
        return objectOrNullPtr(win.Element, "GetFocusedElementBuildCache", self.automation.get().?, .{cache});
    }

    pub fn foregroundObserved(self: *Client, window: *Window, obs: ?*RequestObservation) !bool {
        if (!window.isForeground()) return false;
        if (obs) |cache| {
            switch (cache.focused_doc_state) {
                .in_document, .no_document => return window.isForeground(),
                .outside_window => return false,
                .unknown => {},
            }
        }
        var element = try uia_doc.observeFocused(self, obs);
        defer element.deinit();
        const el = element.get() orelse return false;
        return (try window.belongs(el)) and window.isForeground();
    }

    pub fn same(self: *Client, a: *win.Element, b: *win.Element) !bool {
        return try win.get(sdk.BOOL, "CompareElements", self.automation.get().?, .{ a, b }) != sdk.FALSE;
    }

    pub fn focusedInputScoped(self: *Client, window: *Window, expected: ?*win.Element, expected_document: ?*win.Element) !FocusedInputResult {
        return self.focusedInputObserved(window, expected, expected, expected_document, null);
    }

    pub fn focusedInputObserved(
        self: *Client,
        window: *Window,
        expected: ?*win.Element,
        cached_chat: ?*win.Element,
        expected_document: ?*win.Element,
        obs: ?*RequestObservation,
    ) !FocusedInputResult {
        return uia_in.focusedInputObserved(self, window, expected, cached_chat, expected_document, obs);
    }

    pub fn tryObservedFocusedChat(
        self: *Client,
        window: *Window,
        cached_chat: ?*win.Element,
        expected_document: ?*win.Element,
        obs: *RequestObservation,
    ) !win.ComPtr(win.Element) {
        return uia_in.tryObservedFocusedChat(self, window, cached_chat, expected_document, obs);
    }
};

test {
    _ = wait_budget;
}

test "documentOfDetailed uses document_walker to skip intermediate nodes and distinguish window membership" {
    const provider = @import("uia_test_provider.zig");
    const Node = provider.Node;
    var root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
    var outer_doc: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var dom_a: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &outer_doc };
    var dom_b: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &dom_a };
    var inner_doc: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &dom_b };
    var chat_a: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &inner_doc };
    var chat_b: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &chat_a };
    var leaf_button: Node = .{ .kind = sdk.UIA_ButtonControlTypeId, .parent = &chat_b };
    var toolbar_group: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &root };
    var toolbar_button: Node = .{ .kind = sdk.UIA_ButtonControlTypeId, .parent = &toolbar_group };
    var foreign_root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd + 1 };
    var foreign_doc: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &foreign_root };
    var foreign_leaf: Node = .{ .kind = sdk.UIA_ButtonControlTypeId, .parent = &foreign_doc };

    var client = provider.client();
    var window = provider.windowWithDocumentWalker();

    // Nested iframe leaf jumps straight across intermediate DOM groups: leaf -> inner_doc -> outer_doc -> root (3 walker steps).
    const nested = try uia_doc.documentOfDetailed(&client, &window, &leaf_button.element);
    switch (nested) {
        .document => |doc| {
            var owned = doc;
            defer owned.deinit();
            try std.testing.expectEqual(&outer_doc.element, owned.get().?);
        },
        else => return error.ExpectedOuterDocument,
    }
    try std.testing.expectEqual(@as(usize, 3), provider.document_walker_steps);

    // Browser chrome/toolbar button inside same HWND returns in_window_no_document in 1 step.
    provider.document_walker_steps = 0;
    try std.testing.expectEqual(Client.DocumentLookupResult.in_window_no_document, try uia_doc.documentOfDetailed(&client, &window, &toolbar_button.element));
    try std.testing.expectEqual(@as(usize, 1), provider.document_walker_steps);

    // Element belonging to another HWND returns outside_window without matching outer_doc.
    provider.document_walker_steps = 0;
    try std.testing.expectEqual(Client.DocumentLookupResult.outside_window, try uia_doc.documentOfDetailed(&client, &window, &foreign_leaf.element));

    for ([_]*Node{
        &root,          &outer_doc,     &dom_a,         &dom_b,
        &inner_doc,     &chat_a,        &chat_b,        &leaf_button,
        &toolbar_group, &toolbar_button, &foreign_root, &foreign_doc,
        &foreign_leaf,
    }) |node| try node.expectReleased();
}

test "inspectInput uses document_walker for direct and ancestor-classified inputs" {
    const provider = @import("uia_test_provider.zig");
    const Node = provider.Node;
    var root: Node = .{ .kind = sdk.UIA_WindowControlTypeId, .handle = provider.hwnd };
    var outer_doc: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &root };
    var dom_a: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &outer_doc };
    var dom_b: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &dom_a };
    var inner_doc: Node = .{ .kind = sdk.UIA_DocumentControlTypeId, .parent = &dom_b };
    var chat_wrap_a: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &inner_doc };
    var chat_wrap_b: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &chat_wrap_a };
    var chat_group: Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &chat_wrap_b, .class = provider.text("yt-live-chat-text-input-field-renderer") };
    var direct_input: Node = .{
        .kind = sdk.UIA_EditControlTypeId,
        .parent = &chat_group,
        .name = provider.text("チャット…"),
        .editable = true,
    };
    var ancestor_input: Node = .{
        .kind = sdk.UIA_EditControlTypeId,
        .parent = &chat_group,
        .id = provider.text("input"),
        .editable = true,
    };

    var client = provider.client();
    var window = provider.windowWithDocumentWalker();

    {
        var direct = try uia_in.inspectInput(&client, &direct_input.element, &window, true, false);
        defer direct.deinit();
        try std.testing.expectEqual(@as(?youtube.InputKind, .chat), direct.kind);
        try std.testing.expectEqual(&outer_doc.element, direct.document.get().?);
        try std.testing.expectEqual(@as(usize, 3), provider.document_walker_steps);

        // Ancestor-classified input finds chat_group via raw walker, then switches to
        // document_walker across chat_wrap_b/a -> inner_doc (1) -> outer_doc (2) -> root (3).
        provider.document_walker_steps = 0;
        var ancestor = try uia_in.inspectInput(&client, &ancestor_input.element, &window, true, false);
        defer ancestor.deinit();
        try std.testing.expectEqual(@as(?youtube.InputKind, .chat), ancestor.kind);
        try std.testing.expectEqual(&outer_doc.element, ancestor.document.get().?);
        try std.testing.expectEqual(@as(usize, 3), provider.document_walker_steps);
    }
    for ([_]*Node{ &root, &outer_doc, &dom_a, &dom_b, &inner_doc, &chat_wrap_a, &chat_wrap_b, &chat_group, &direct_input, &ancestor_input }) |node|
        try node.expectReleased();
}
