//! Level-2 Worker UIA window LRU and browser address-bar URL resolution.
const std = @import("std");
const domain = @import("domain");
const spec_constants = @import("spec_constants");
const youtube = domain.youtube;
const uia_doc = @import("uia_document.zig");
const win = @import("windows.zig");
const sdk = win.sdk;
const objectPtr = win.objectPtr;
const objectOrNullPtr = win.objectOrNullPtr;
const flag = win.flag;
const string = win.string;

pub const address_cache_max: usize = spec_constants.address_cache_max;
const Window = uia_doc.Window;
const Address = uia_doc.Address;
const AncestorWalker = uia_doc.AncestorWalker;

fn deinitWindow(_: void, window: *Window) void {
    window.deinit();
}

pub fn windowFor(client: anytype, hwnd: usize) !*Window {
    const Ctx = struct {
        hwnd: usize,
        fn visit(c: @This(), window: *Window) @TypeOf(client.windows).ScanAction {
            if (window.hwnd == c.hwnd) {
                return if (win.isWindowAlive(window.hwnd)) .hit else .remove_and_stop;
            }
            if (!win.isWindowAlive(window.hwnd)) return .remove;
            return .skip;
        }
        fn onRemove(_: @This(), window: *Window) void {
            deinitWindow({}, window);
        }
    };
    if (client.windows.scanMru(Ctx{ .hwnd = hwnd }, Ctx.visit, Ctx.onRemove)) |hit| return hit;
    if (!win.isWindowAlive(hwnd)) return error.WindowUnavailable;
    const automation = client.automation.get().?;
    var condition = try win.integerConditionPtr(automation, sdk.UIA_NativeWindowHandlePropertyId, @bitCast(@as(u32, @truncate(hwnd))));
    defer condition.deinit();
    var walker = try objectPtr(win.Walker, "CreateTreeWalker", automation, .{condition.get().?});
    errdefer walker.deinit();
    var doc_or_hwnd = try objectPtr(win.Condition, "CreateOrCondition", automation, .{ condition.get().?, try client.documentCondition() });
    defer doc_or_hwnd.deinit();
    var document_walker = try objectPtr(win.Walker, "CreateTreeWalker", automation, .{doc_or_hwnd.get().?});
    errdefer document_walker.deinit();
    return client.windows.push(.{
        .hwnd = hwnd,
        .walker = win.ComPtr(win.Walker).fromOwned(walker.take()),
        .document_walker = win.ComPtr(win.Walker).fromOwned(document_walker.take()),
    }, {}, deinitWindow);
}

pub fn addressCondition(automation: *win.Automation) !win.ComPtr(win.Condition) {
    var edit = try win.integerConditionPtr(automation, sdk.UIA_ControlTypePropertyId, sdk.UIA_EditControlTypeId);
    defer edit.deinit();
    // Some browser chrome exposes the address input as a ComboBox with a known ID.
    var combo = try win.integerConditionPtr(automation, sdk.UIA_ControlTypePropertyId, sdk.UIA_ComboBoxControlTypeId);
    defer combo.deinit();
    var urlbar = try win.textConditionPtr(automation, sdk.UIA_AutomationIdPropertyId, "urlbar-input");
    defer urlbar.deinit();
    var address_combo = try objectPtr(win.Condition, "CreateAndCondition", automation, .{ combo.get().?, urlbar.get().? });
    defer address_combo.deinit();
    var controls = try objectPtr(win.Condition, "CreateOrCondition", automation, .{ edit.get().?, address_combo.get().? });
    defer controls.deinit();
    return win.enabledVisibleConditionPtr(automation, controls.get().?);
}

// A page can contain an Edit named "Address". Require the target's native
// window in the ancestry before crossing any Document boundary.
fn addressInWindow(client: anytype, window: *Window, element: *win.Element, scratch: std.mem.Allocator) !?struct { check_descendant_focus: bool } {
    const id = try string(scratch, "get_CachedAutomationId", element);
    const name = try string(scratch, "get_CachedName", element);
    if (!youtube.addressLabel(id, name)) return null;

    const cache = try client.documentCache();
    const walker = window.document_walker.get() orelse client.control.get().?;
    const max_depth: usize = if (window.document_walker.get() != null) 8 else 30;
    var walk = AncestorWalker.init(walker, cache, element, max_depth);
    defer walk.deinit();
    var check_descendant_focus = false;
    while (walk.node() != null) {
        const role = try walk.controlType();
        if (role == uia_doc.document_control_type) return null;
        if (walk.depth == 0) check_descendant_focus = role == sdk.UIA_ComboBoxControlTypeId;
        if (try walk.nativeHandle() == @as(sdk.UIA_HWND, @ptrFromInt(window.hwnd)))
            return .{ .check_descendant_focus = check_descendant_focus };
        try walk.advance();
    }
    return null;
}

fn currentVideoContext(client: anytype, element: *win.Element, check_descendant_focus: bool, use_existing_cache: bool, scratch: std.mem.Allocator) !?youtube.VideoContext {
    var updated: win.ComPtr(win.Element) = .{};
    defer updated.deinit();
    const cached_el = if (use_existing_cache) element else blk: {
        const cache = try client.addressValueCache();
        updated = try objectPtr(win.Element, "BuildUpdatedCache", element, .{cache});
        break :blk updated.get().?;
    };
    if (try flag("get_CachedIsOffscreen", cached_el)) return error.StaleAddress;
    if (try flag("get_CachedHasKeyboardFocus", cached_el)) return null;
    if (check_descendant_focus) {
        // An editable combo can give keyboard focus to an inner field.
        const condition = client.focused_descendant.get() orelse focus: {
            client.focused_descendant = try win.booleanConditionPtr(client.automation.get().?, sdk.UIA_HasKeyboardFocusPropertyId);
            break :focus client.focused_descendant.get().?;
        };
        var child = try objectOrNullPtr(win.Element, "FindFirst", element, .{ sdk.TreeScope_Descendants, condition });
        defer child.deinit();
        if (child.get() != null) return null;
    }
    const url = win.addressCached(scratch, cached_el) catch |err| switch (err) {
        error.InvalidElementText => return null,
        else => return err,
    };
    return youtube.videoContext(url);
}

const ChromeLookup = union(enum) {
    not_found,
    found: ?youtube.VideoContext,
};

fn isChromeLeafRole(role: i32) bool {
    return role == uia_doc.document_control_type or
        role == sdk.UIA_TabControlTypeId or
        role == sdk.UIA_TabItemControlTypeId or
        role == sdk.UIA_ButtonControlTypeId or
        role == sdk.UIA_TextControlTypeId or
        role == sdk.UIA_ImageControlTypeId;
}

/// Level-wise chrome-only BFS using `FindAllBuildCache(TreeScope_Children)` with a lightweight
/// 3-property cache (`ControlType`, `IsEnabled`, `IsOffscreen`), pruning leaf controls, tab strips,
/// and `Document` subtrees, budgeting by expanded container count rather than skipped leaves.
fn findAddressInChrome(
    client: anytype,
    window: *Window,
    root_element: *win.Element,
    address_cache: *win.CacheRequest,
    arena: *std.heap.ArenaAllocator,
) !ChromeLookup {
    const automation = client.automation.get() orelse return .not_found;
    if (root_element.lpVtbl.*.FindAllBuildCache == null or automation.lpVtbl.*.get_ControlViewCondition == null) {
        return .not_found;
    }
    const control_cond = try client.controlViewCondition();
    const light_cache = try client.cacheFor(.chrome_light);
    const max_chrome_depth: usize = 14;
    const max_chrome_containers: usize = 256;

    const NodeEntry = struct {
        element: win.ComPtr(win.Element),
        depth: usize,
    };
    var queue: [max_chrome_containers]NodeEntry = undefined;
    var head: usize = 0;
    var tail: usize = 0;
    defer {
        for (queue[head..tail]) |*entry| entry.element.deinit();
    }
    queue[0] = .{ .element = win.ComPtr(win.Element).initRetained(root_element), .depth = 0 };
    tail = 1;

    var expanded: usize = 0;
    while (head < tail and expanded < max_chrome_containers) {
        var parent_entry = queue[head];
        head += 1;
        expanded += 1;
        defer parent_entry.element.deinit();
        const parent = parent_entry.element.get().?;

        var iter = uia_doc.ElementArrayIter.init(parent, sdk.TreeScope_Children, control_cond, light_cache) catch |err|
            if (win.isTransientElementError(err)) continue else return err;
        defer iter.deinit();

        while (try iter.next()) |owned_child| {
            var child_ptr = owned_child;
            defer child_ptr.deinit();

            const child = child_ptr.get().?;
            const role = win.get(i32, "get_CachedControlType", child, .{}) catch |err| {
                if (win.isTransientElementError(err)) continue;
                return err;
            };
            if (isChromeLeafRole(role)) continue;

            if (role == sdk.UIA_EditControlTypeId or role == sdk.UIA_ComboBoxControlTypeId) blk: {
                const enabled = flag("get_CachedIsEnabled", child) catch |err| if (win.isTransientElementError(err)) false else return err;
                const offscreen = flag("get_CachedIsOffscreen", child) catch |err| if (win.isTransientElementError(err)) true else return err;
                if (!enabled or offscreen) break :blk;

                _ = arena.reset(.retain_capacity);
                const scratch = arena.allocator();
                var full = objectPtr(win.Element, "BuildUpdatedCache", child, .{address_cache}) catch |err|
                    if (win.isTransientElementError(err)) break :blk else return err;
                defer full.deinit();
                const full_el = full.get().?;

                const id = string(scratch, "get_CachedAutomationId", full_el) catch |err| if (win.isTransientElementError(err)) break :blk else return err;
                if (role == sdk.UIA_ComboBoxControlTypeId and !std.mem.eql(u8, id, "urlbar-input")) break :blk;
                const name = string(scratch, "get_CachedName", full_el) catch |err| if (win.isTransientElementError(err)) break :blk else return err;
                if (!youtube.addressLabel(id, name)) break :blk;
                const in_window = window.belongs(full_el) catch |err| if (win.isTransientElementError(err)) false else return err;
                if (!in_window) break :blk;
                const is_combo = role == sdk.UIA_ComboBoxControlTypeId;
                const context = currentVideoContext(client, full_el, is_combo, true, scratch) catch |err|
                    if (err == error.StaleAddress or win.isTransientElementError(err)) break :blk else return err;
                window.address = .{
                    .element = win.ComPtr(win.Element).initRetained(full_el),
                    .check_descendant_focus = is_combo,
                };
                return .{ .found = context };
            }
            if (role == sdk.UIA_EditControlTypeId) continue;

            if (parent_entry.depth + 1 < max_chrome_depth and tail < max_chrome_containers) {
                queue[tail] = .{ .element = child_ptr.move(), .depth = parent_entry.depth + 1 };
                tail += 1;
            }
        }
    }
    return .not_found;
}

pub fn readVideoContext(client: anytype, window: *Window) !?youtube.VideoContext {
    var stack = std.heap.stackFallback(4096, std.heap.c_allocator);
    var arena = std.heap.ArenaAllocator.init(stack.get());
    defer arena.deinit();

    if (window.address) |*address| {
        const addr_el = address.element.get().?;
        const belongs = window.belongs(addr_el) catch |err| if (win.isTransientElementError(err)) false else return err;
        if (belongs) {
            // A focused address bar or a non-video URL is a valid empty result.
            if (currentVideoContext(client, addr_el, address.check_descendant_focus, false, arena.allocator())) |context| {
                return context;
            } else |err| {
                if (err != error.StaleAddress and !win.isTransientElementError(err)) return err;
            }
        }
        address.deinit();
        window.address = null;
    }
    var root_element = try client.root(window.hwnd);
    defer root_element.deinit();
    const cache = try client.addressCache();
    switch (try findAddressInChrome(client, window, root_element.get().?, cache, &arena)) {
        .found => |context| return context,
        .not_found => {},
    }
    var iter = try uia_doc.ElementArrayIter.init(root_element.get().?, sdk.TreeScope_Descendants, client.address_controls.get().?, cache);
    defer iter.deinit();
    while (try iter.next()) |owned_el| {
        _ = arena.reset(.retain_capacity);
        const scratch = arena.allocator();
        var element_ptr = owned_el;
        defer element_ptr.deinit();
        const element = element_ptr.get().?;
        const matched = (addressInWindow(client, window, element, scratch) catch |err| if (win.isTransientElementError(err)) null else return err) orelse continue;
        const context = currentVideoContext(client, element, matched.check_descendant_focus, true, scratch) catch |err| if (err == error.StaleAddress or win.isTransientElementError(err)) continue else return err;
        window.address = .{
            .element = win.ComPtr(win.Element).initRetained(element),
            .check_descendant_focus = matched.check_descendant_focus,
        };
        return context;
    }
    return null;
}
