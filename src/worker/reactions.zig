//! Worker reaction registry, button-group lookup, and point-targeted registration capture.
const std = @import("std");
const builtin = @import("builtin");
const domain = @import("domain");
const reaction_domain = domain.reaction;
const protocol = @import("protocol.zig");
const session = @import("session.zig");
const uia_core = @import("uia_core.zig");
const uia_chrome = @import("uia_chrome.zig");
const win = @import("windows.zig");
const sdk = win.sdk;
const eq = std.mem.eql;
const contains = std.ascii.indexOfIgnoreCase;
const Reply = session.Reply;
const RequestContext = session.RequestContext;

pub const Runtime = struct {
    client: *uia_core.UiaCore,
    sessions: *session.PageSessionCache,
    registry: *Registry,
};

pub const Token = reaction_domain.Token;
pub const token_count = reaction_domain.token_count;
pub const Registration = reaction_domain.Registration;
pub const Group = session.ReactionGroup;
const aliasMatches = reaction_domain.aliasMatches;

/// Reference-counted immutable registration snapshot shared directly between
/// `worker_host.HostCore` (GUI thread) and `worker.Worker` (COM/MTA thread) with zero second deep copy.
pub const RegSnapshot = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    entries: []const Registration,
    refs: protocol.RefCount = protocol.RefCount.init(1),

    pub fn create(allocator: std.mem.Allocator, entries: []const Registration) !*RegSnapshot {
        const self = try allocator.create(RegSnapshot);
        errdefer allocator.destroy(self);
        self.allocator = allocator;
        self.arena = std.heap.ArenaAllocator.init(allocator);
        errdefer self.arena.deinit();
        const alloc = self.arena.allocator();
        const copied = try alloc.alloc(Registration, entries.len);
        for (copied, entries) |*dst, src| dst.* = try src.dupe(alloc);
        self.entries = copied;
        self.refs = protocol.RefCount.init(1);
        return self;
    }

    pub fn retain(self: *RegSnapshot) *RegSnapshot {
        self.refs.retain();
        return self;
    }

    pub fn release(self: *RegSnapshot) void {
        if (self.refs.release()) {
            const alloc = self.allocator;
            self.arena.deinit();
            alloc.destroy(self);
        }
    }
};

pub const Registry = struct {
    allocator: std.mem.Allocator,
    snapshot: ?*RegSnapshot = null,
    conditions: []win.ComPtr(win.Condition) = &.{},

    fn releaseConditions(self: *Registry) void {
        for (self.conditions) |*slot| slot.deinit();
        if (self.conditions.len != 0) self.allocator.free(self.conditions);
        self.conditions = &.{};
    }

    /// Releases all COM `IUIAutomationCondition` proxies bound to the current apartment
    /// while preserving slice length to match `self.snapshot.entries` for lazy re-creation after COM reinit.
    pub fn resetConditions(self: *Registry) void {
        for (self.conditions) |*slot| slot.deinit();
    }

    pub fn deinit(self: *Registry) void {
        self.releaseConditions();
        if (self.snapshot) |prev| {
            prev.release();
            self.snapshot = null;
        }
    }

    const ResolvedCondition = struct {
        condition: *win.Condition,
        owned: win.ComPtr(win.Condition) = .{},

        fn deinit(self: *ResolvedCondition) void {
            self.owned.deinit();
        }
    };

    fn getCondition(self: *Registry, core: *uia_core.UiaCore, profile: Registration) !ResolvedCondition {
        if (self.snapshot) |snap| {
            for (snap.entries, self.conditions) |entry, *slot| {
                if (!eq(u8, entry.browser, profile.browser)) continue;
                if (slot.get()) |cached| return .{ .condition = cached };
                slot.* = try buildTokensCondition(core, profile.tokens);
                return .{ .condition = slot.get().? };
            }
        }
        var built = try buildTokensCondition(core, profile.tokens);
        return .{ .condition = built.get().?, .owned = built };
    }

    /// Installs a shared ref-counted registration snapshot in O(1) pointer comparison.
    /// Returns `true` when the active snapshot changed (caller should clear cached reaction groups).
    pub fn setSnapshot(self: *Registry, next: ?*RegSnapshot) !bool {
        if (self.snapshot == next) return false;
        const count = if (next) |snap| snap.entries.len else 0;
        const conditions: []win.ComPtr(win.Condition) = if (count != 0) blk: {
            const buf = try self.allocator.alloc(win.ComPtr(win.Condition), count);
            @memset(buf, .{});
            break :blk buf;
        } else &.{};
        self.releaseConditions();
        if (self.snapshot) |prev| prev.release();
        self.snapshot = if (next) |snap| snap.retain() else null;
        self.conditions = conditions;
        return true;
    }

    /// Convenience helper for unit tests configuring registrations directly.
    pub fn configureDirect(self: *Registry, entries: []const Registration) !void {
        const snap = try RegSnapshot.create(self.allocator, entries);
        defer snap.release();
        _ = try self.setSnapshot(snap);
    }

    pub fn registration(self: Registry, browser: []const u8) ?Registration {
        const snap = self.snapshot orelse return null;
        for (snap.entries) |profile| if (eq(u8, browser, profile.browser)) return profile;
        return null;
    }

    /// Resolves and caches reaction buttons inside the unified `PageSession` when `page_token` is present.
    /// When `page_token == null` (e.g. 1-RTT `reaction_send(bind)`), searches under `page_doc` and returns
    /// the freshly-found group in `Lookup.group` so `commitPageBinding` attaches it to the new `PageSession`.
    /// When `target_index` is specified (`reaction_send`), validates/refreshes only that single target element on cache hit.
    pub fn findWithToken(
        self: *Registry,
        allocator: std.mem.Allocator,
        core: *uia_core.UiaCore,
        sessions: *session.PageSessionCache,
        window: *uia_core.Window,
        video: uia_core.Video,
        profile: Registration,
        page_doc: ?*win.Element,
        page_token: ?[32]u8,
        target_index: ?usize,
        exec_token: protocol.ExecutionToken,
    ) !Lookup {
        if (exec_token.isAborted()) return error.InputCancelled;
        const check_belongs = page_doc == null;
        const cache = try core.cacheFor(if (target_index != null) .reaction_send else .reaction);

        if (page_token) |tok| {
            if (sessions.findReactions(window.hwnd, tok, video, profile.browser)) |slot| {
                if (target_index) |index| {
                    var stack = std.heap.stackFallback(2048, allocator);
                    var scratch = std.heap.ArenaAllocator.init(stack.get());
                    defer scratch.deinit();
                    var refreshed = validElement(scratch.allocator(), cache, window, slot.group[index].get().?, profile.tokens[index], check_belongs) catch |err| blk: {
                        if (win.isTransientElementError(err)) break :blk win.ComPtr(win.Element){};
                        return err;
                    };
                    if (refreshed.take()) |updated| {
                        slot.group[index].reset(updated);
                        return .{ .target_element = slot.group[index].clone(), .cached = true };
                    }
                    slot.clear();
                } else {
                    const ok = validGroup(allocator, cache, window, &slot.group, profile.tokens, check_belongs) catch |err| blk: {
                        if (win.isTransientElementError(err)) break :blk false;
                        return err;
                    };
                    if (ok) return .{ .group = cloneGroup(&slot.group), .cached = true };
                    slot.clear();
                }
            }
        }
        return self.findUncached(allocator, core, sessions, window, video, profile, page_doc, page_token, target_index, cache, exec_token);
    }

    fn findUncached(
        self: *Registry,
        allocator: std.mem.Allocator,
        core: *uia_core.UiaCore,
        sessions: *session.PageSessionCache,
        window: *uia_core.Window,
        video: uia_core.Video,
        profile: Registration,
        page_doc: ?*win.Element,
        page_token: ?[32]u8,
        target_index: ?usize,
        cache: *sdk.IUIAutomationCacheRequest,
        exec_token: protocol.ExecutionToken,
    ) !Lookup {
        if (exec_token.isAborted()) return error.InputCancelled;
        var resolved = try self.getCondition(core, profile);
        defer resolved.deinit();
        const found = try lookup(allocator, core, resolved.condition, cache, window, profile.tokens, page_doc, exec_token);
        if (found) |group| {
            var owned_group = group;
            if (page_token) |tok| {
                if (target_index) |index| {
                    const target_clone = owned_group[index].clone();
                    sessions.storeReactions(window.hwnd, tok, video, profile.browser, owned_group);
                    return .{ .target_element = target_clone, .cached = false };
                }
                const group_clone = cloneGroup(&owned_group);
                sessions.storeReactions(window.hwnd, tok, video, profile.browser, owned_group);
                return .{ .group = group_clone, .cached = false };
            }
            if (target_index) |index| {
                const target_clone = owned_group[index].clone();
                // Return the full group in `group` so caller (`reaction_send(bind)`) can attach it to the new `PageSession`.
                return .{ .group = owned_group, .target_element = target_clone, .cached = false };
            }
            return .{ .group = owned_group, .cached = false };
        }
        return .{};
    }
};

const cloneGroup = session.cloneReactionGroup;
const deinitGroup = session.deinitReactionGroup;

pub fn windowBrowserName(allocator: std.mem.Allocator, window: *uia_core.Window) ![]const u8 {
    if (builtin.is_test and window.browser_len != 0) return window.browser_buf[0..window.browser_len];
    const pid = win.windowProcessId(window.hwnd);
    if (pid == 0) return error.WindowUnavailable;
    if (window.cachedBrowser(pid)) |cached| return cached;
    var buf: [64]u8 = undefined;
    const resolved = try win.queryProcessBrowserBuf(allocator, pid, &buf);
    return window.storeBrowser(pid, resolved);
}

pub fn readToken(allocator: std.mem.Allocator, element: *win.Element) !Token {
    return .{
        .name = try win.string(allocator, "get_CachedName", element),
        .id = try win.string(allocator, "get_CachedAutomationId", element),
        .class = try win.string(allocator, "get_CachedClassName", element),
        .type = try win.get(i32, "get_CachedControlType", element, .{}),
    };
}

/// Short-circuiting token comparison: checks cheap ControlType first, then decodes BSTRs
/// one by one (Name -> AutomationId -> ClassName), avoiding unnecessary UTF-16->UTF-8 work on mismatch.
fn matchesTokenShortCircuit(allocator: std.mem.Allocator, element: *win.Element, expected: Token) !bool {
    if (try win.get(i32, "get_CachedControlType", element, .{}) != expected.type) return false;
    const name = try win.string(allocator, "get_CachedName", element);
    if (!eq(u8, name, expected.name)) return false;
    const id = try win.string(allocator, "get_CachedAutomationId", element);
    if (!eq(u8, id, expected.id)) return false;
    const class = try win.string(allocator, "get_CachedClassName", element);
    return eq(u8, class, expected.class);
}

fn validElement(temp: std.mem.Allocator, cache: *sdk.IUIAutomationCacheRequest, window: *uia_core.Window, element: *win.Element, token: Token, check_belongs: bool) !win.ComPtr(win.Element) {
    var updated = try win.object(win.Element, "BuildUpdatedCache", element, .{cache});
    defer updated.deinit();
    const el = updated.get().?;
    if (!try win.isEnabledOnscreenCached(el)) return .{};
    if (!try matchesTokenShortCircuit(temp, el, token)) return .{};
    if (check_belongs and !try window.belongs(el)) return .{};
    return updated.move();
}

fn validGroup(allocator: std.mem.Allocator, cache: *sdk.IUIAutomationCacheRequest, window: *uia_core.Window, group: *Group, tokens: [token_count]Token, check_belongs: bool) !bool {
    var stack = std.heap.stackFallback(2048, allocator);
    var scratch = std.heap.ArenaAllocator.init(stack.get());
    defer scratch.deinit();
    const temp = scratch.allocator();
    var identities: [token_count][]const i32 = undefined;
    var updated_group: Group = @splat(.{});
    defer deinitGroup(&updated_group);
    for (group.*, tokens, 0..) |element, token, i| {
        var updated = try validElement(temp, cache, window, element.get().?, token, check_belongs);
        const updated_el = updated.get() orelse return false;
        updated_group[i] = updated;
        const identity = try runtimeId(temp, updated_el);
        if (identity.len == 0) return false;
        for (identities[0..i]) |other| if (eq(i32, other, identity)) return false;
        identities[i] = identity;
    }
    for (group, &updated_group) |*slot, *fresh| {
        slot.reset(fresh.take());
    }
    return true;
}

fn copyRuntimeIdArray(allocator: std.mem.Allocator, array: [*c]sdk.SAFEARRAY) ![]const i32 {
    var access = try win.SafeArray.accessI32(array);
    defer access.deinit();
    if (access.items.len == 0) return &.{};
    return allocator.dupe(i32, access.items);
}

fn runtimeId(allocator: std.mem.Allocator, element: *win.Element) ![]const i32 {
    var variant: win.Variant = .{};
    const hr = win.call("GetCachedPropertyValue", element, .{ sdk.UIA_RuntimeIdPropertyId, &variant.raw });
    if (hr == sdk.S_OK) {
        defer variant.deinit();
        if (variant.i32SafeArray()) |array| {
            return copyRuntimeIdArray(allocator, array);
        }
    } else if (hr != sdk.E_INVALIDARG and hr != sdk.UIA_E_NOTSUPPORTED and hr != sdk.E_FAIL) {
        try win.check(hr);
    }
    var array = win.SafeArray.fromOwned(try win.get([*c]sdk.SAFEARRAY, "GetRuntimeId", element, .{}));
    defer array.deinit();
    return copyRuntimeIdArray(allocator, array.raw);
}

pub const Lookup = struct {
    group: ?Group = null,
    target_element: win.ComPtr(win.Element) = .{},
    cached: bool = false,

    pub fn deinit(self: *Lookup) void {
        if (self.group) |*group| {
            deinitGroup(group);
            self.group = null;
        }
        self.target_element.deinit();
    }
};

fn buildTokensCondition(core: *uia_core.UiaCore, tokens: [token_count]Token) !win.ComPtr(win.Condition) {
    const automation = core.automation.get().?;
    var condition: win.ComPtr(win.Condition) = .{};
    defer condition.deinit();
    for (tokens) |token| {
        var name = try win.textCondition(automation, sdk.UIA_NamePropertyId, token.name);
        defer name.deinit();
        var control = try win.integerCondition(automation, sdk.UIA_ControlTypePropertyId, token.type);
        defer control.deinit();
        var both = try win.object(win.Condition, "CreateAndCondition", automation, .{ name.get().?, control.get().? });
        defer both.deinit();
        if (condition.get()) |previous| {
            var combined = try win.object(win.Condition, "CreateOrCondition", automation, .{ previous, both.get().? });
            condition.reset(combined.take());
        } else {
            condition = both.move();
        }
    }
    return win.enabledVisibleCondition(automation, condition.get().?);
}

fn lookup(allocator: std.mem.Allocator, core: *uia_core.UiaCore, condition: *win.Condition, cache: *sdk.IUIAutomationCacheRequest, window: *uia_core.Window, tokens: [token_count]Token, page: ?*win.Element, exec_token: protocol.ExecutionToken) !?Group {
    if (exec_token.isAborted()) return error.InputCancelled;
    var root_scope = try core.resolveRoot(page, window.hwnd);
    defer root_scope.deinit();
    var iter = try uia_core.ElementArrayIter.init(root_scope.element, sdk.TreeScope_Descendants, condition, cache);
    defer iter.deinit();
    var selected: Group = @splat(.{});
    defer deinitGroup(&selected);
    var stack = std.heap.stackFallback(2048, allocator);
    var scratch = std.heap.ArenaAllocator.init(stack.get());
    defer scratch.deinit();
    const temp = scratch.allocator();
    var row_stack = std.heap.stackFallback(1024, allocator);
    var row_arena = std.heap.ArenaAllocator.init(row_stack.get());
    defer row_arena.deinit();
    const row_temp = row_arena.allocator();
    var identities = [_]std.ArrayList([]const i32){.empty} ** token_count;
    var iter_idx: usize = 0;
    while (try iter.next()) |owned_el| {
        var element_ptr = owned_el;
        defer element_ptr.deinit();
        if (exec_token.isAbortedThrottled(iter_idx)) return error.InputCancelled;
        iter_idx += 1;
        _ = row_arena.reset(.retain_capacity);
        const element = element_ptr.get().?;
        // Check cheap cached booleans, ControlType, and Name before decoding AutomationId/ClassName BSTRs.
        const visible = win.isEnabledOnscreenCached(element) catch |err| if (win.isTransientElementError(err)) continue else return err;
        if (!visible) continue;
        const control_type = win.get(sdk.CONTROLTYPEID, "get_CachedControlType", element, .{}) catch |err| if (win.isTransientElementError(err)) continue else return err;
        var type_matches = false;
        for (tokens) |expected| {
            if (expected.type == control_type) {
                type_matches = true;
                break;
            }
        }
        if (!type_matches) continue;
        const name = win.string(row_temp, "get_CachedName", element) catch |err| if (win.isTransientElementError(err)) continue else return err;
        var name_matches = false;
        for (tokens) |expected| {
            if (expected.type == control_type and eq(u8, expected.name, name)) {
                name_matches = true;
                break;
            }
        }
        if (!name_matches) continue;
        const id = win.string(row_temp, "get_CachedAutomationId", element) catch |err| if (win.isTransientElementError(err)) continue else return err;
        const class = win.string(row_temp, "get_CachedClassName", element) catch |err| if (win.isTransientElementError(err)) continue else return err;
        const actual: Token = .{ .name = name, .id = id, .class = class, .type = control_type };
        for (tokens, 0..) |expected, n| {
            if (!expected.equal(actual)) continue;
            // When `page` is non-null, `FindAllBuildCache` already searched strictly under `page`.
            if (page == null) {
                const in_window = window.belongs(element) catch |err| if (win.isTransientElementError(err)) false else return err;
                if (!in_window) break;
            }
            const identity = runtimeId(temp, element) catch |err| if (win.isTransientElementError(err)) break else return err;
            for (identities[n].items) |previous| {
                if (eq(i32, previous, identity)) break;
            } else {
                try identities[n].append(temp, identity);
            }
            if (selected[n].get() == null) {
                selected[n] = win.ComPtr(win.Element).initRetained(element);
            }
            // All registered tokens are unique, so an element can match at most one slot.
            break;
        }
    }
    for (0..token_count) |n| {
        const visible = identities[n].items;
        if (visible.len != 1 or visible[0].len == 0) return null;
        for (identities[0..n]) |previous| {
            if (previous.items.len == 1 and eq(i32, previous.items[0], visible[0])) return null;
        }
    }
    var group: Group = @splat(.{});
    for (&selected, &group) |*entry, *slot| slot.* = entry.move();
    return group;
}

// ============================================================================
// Point-Targeted Reaction Registration Capture
// ============================================================================

pub const CaptureRecord = struct { token: Token, element: win.ComPtr(win.Element) };

fn checkCaptureExec(exec: protocol.ExecutionToken) error{ CaptureCancelled, CaptureTimedOut }!void {
    return switch (exec.status()) {
        .continued => {},
        .cancelled => error.CaptureCancelled,
        .timed_out => error.CaptureTimedOut,
    };
}

fn imageBelongsToButton(core: *uia_core.UiaCore, image: *win.Element, button: *win.Element) !bool {
    const cache = try core.cacheFor(.nav);
    var first_parent = try win.objectOrNull(win.Element, "GetParentElementBuildCache", core.raw.get().?, .{ image, cache });
    defer first_parent.deinit();
    const start = first_parent.get() orelse return false;
    var walk = uia_core.AncestorWalker.init(core.raw.get().?, cache, start, 7);
    defer walk.deinit();
    while (walk.node()) |element| {
        if (try core.sameOrStale(element, button) == .equal) return true;
        if (try walk.controlType() == sdk.UIA_ButtonControlTypeId) return false;
        try walk.advance();
    }
    return false;
}

pub fn matchingButton(core: *uia_core.UiaCore, candidates: []const CaptureRecord, first: usize, second: usize, reaction_kind: usize) !?usize {
    const button, const image = if (candidates[first].token.type == sdk.UIA_ButtonControlTypeId)
        .{ first, second }
    else
        .{ second, first };
    if (candidates[button].token.type != sdk.UIA_ButtonControlTypeId or candidates[image].token.type != sdk.UIA_ImageControlTypeId)
        return null;
    for (0..reaction_domain.labels.len) |kind| {
        if (kind != reaction_kind and (aliasMatches(candidates[button].token, kind) or aliasMatches(candidates[image].token, kind)))
            return null;
    }
    // Some providers expose an invokable image with the same label inside its button.
    const belongs = imageBelongsToButton(core, candidates[image].element.get().?, candidates[button].element.get().?) catch |err| {
        if (!win.isTransientElementError(err)) return err;
        return null;
    };
    if (!belongs) return null;
    return button;
}

pub fn captureWithResources(
    allocator: std.mem.Allocator,
    core: *uia_core.UiaCore,
    condition: *win.Condition,
    cache: *sdk.IUIAutomationCacheRequest,
    window: *uia_core.Window,
    point: win.Point,
    page: ?*win.Element,
    exec: protocol.ExecutionToken,
) !?[token_count]Token {
    try checkCaptureExec(exec);
    const nav_cache = try core.cacheFor(.nav);
    var current = try win.objectOrNull(win.Element, "ElementFromPointBuildCache", core.automation.get().?, .{ point, nav_cache });
    defer current.deinit();
    if (current.get() == null) return error.WrongWindow;
    if (page) |doc| {
        if (!try uia_chrome.inDocumentCached(core, window, current.get().?, doc)) return error.WrongWindow;
    } else if (!try window.belongs(current.get().?)) {
        return error.WrongWindow;
    }
    var tier_arena = std.heap.ArenaAllocator.init(allocator);
    defer tier_arena.deinit();
    var walk = uia_core.AncestorWalker.init(core.control.get().?, nav_cache, current.get().?, 7);
    defer walk.deinit();
    while (walk.node()) |element| {
        const depth = walk.depth;
        try checkCaptureExec(exec);
        _ = tier_arena.reset(.retain_capacity);
        const tier_temp = tier_arena.allocator();
        const at_doc_boundary = if (page) |doc| blk_doc: {
            const ctrl_type = walk.controlType() catch |err| {
                // Transient element disappearance stops ascent at the boundary; fatal COM errors propagate fail-closed.
                if (win.isTransientElementError(err)) break;
                return err;
            };
            break :blk_doc ctrl_type == sdk.UIA_DocumentControlTypeId and
                try core.sameOrStale(element, doc) == .equal;
        } else blk_win: {
            if (depth > 0 and !try window.belongs(element)) break;
            break :blk_win false;
        };
        const scope: sdk.TreeScope = if (depth == 0) sdk.TreeScope_Subtree else sdk.TreeScope_Descendants;
        var iter = try uia_core.ElementArrayIter.init(element, scope, condition, cache);
        defer iter.deinit();
        var candidates: [token_count * 2]CaptureRecord = undefined;
        var candidate_len: usize = 0;
        defer for (candidates[0..candidate_len]) |*candidate| candidate.element.deinit();
        var matches: [token_count]usize = [_]usize{0} ** token_count;
        var selected: [token_count]usize = [_]usize{0} ** token_count;
        var tokens: [token_count]Token = undefined;
        var duplicates: [token_count]usize = undefined;
        var iter_idx: usize = 0;
        while (try iter.next()) |owned_row| {
            var row_ptr = owned_row;
            defer row_ptr.deinit();
            if (exec.isAbortedThrottled(iter_idx)) try checkCaptureExec(exec);
            iter_idx += 1;
            const row = row_ptr.get().?;
            const visible = win.isEnabledOnscreenCached(row) catch |err| if (win.isTransientElementError(err)) continue else return err;
            if (!visible) continue;
            const token = readToken(tier_temp, row) catch |err| if (win.isTransientElementError(err)) continue else return err;
            var candidate_index: ?usize = null;
            for (0..token_count) |n| {
                if (!aliasMatches(token, n)) continue;
                matches[n] += 1;
                if (matches[n] <= 2) {
                    if (candidate_index == null) {
                        candidate_index = candidate_len;
                        candidates[candidate_len] = .{ .token = token, .element = win.ComPtr(win.Element).initRetained(row) };
                        candidate_len += 1;
                    }
                    if (matches[n] == 1) {
                        tokens[n] = token;
                        selected[n] = candidate_index.?;
                    } else {
                        duplicates[n] = candidate_index.?;
                    }
                }
            }
        }
        for (0..token_count) |n| {
            if (matches[n] != 2) continue;
            const button_index = (try matchingButton(core, candidates[0..candidate_len], selected[n], duplicates[n], n)) orelse continue;
            matches[n] = 1;
            selected[n] = button_index;
            tokens[n] = candidates[button_index].token;
        }
        if (std.mem.allEqual(usize, &matches, 1) and reaction_domain.validTokens(tokens)) {
            return try reaction_domain.dupeTokens(allocator, tokens);
        }
        if (at_doc_boundary) break;
        try walk.advance();
    }
    return null;
}

// ============================================================================
// Reaction Launcher Discovery & Worker Reaction Operations
// ============================================================================

const Launcher = domain.youtube.Launcher;
const Candidate = struct { kind: Launcher, panel_id: bool };
const classifyLauncher = domain.youtube.classifyLauncher;

fn launcherWithCache(core: *uia_core.UiaCore, window: *uia_core.Window, element: *win.Element, allocator: std.mem.Allocator, in_bound_page: bool) !?Candidate {
    if (!try win.isEnabledOnscreenCached(element)) return null;
    const id = try win.string(allocator, "get_CachedAutomationId", element);
    const class = try win.string(allocator, "get_CachedClassName", element);
    const name = try win.string(allocator, "get_CachedName", element);
    const kind = classifyLauncher(id, class, name) orelse return null;
    const cache = try core.cacheFor(.ancestor);
    var walk = uia_core.AncestorWalker.init(core.raw.get().?, cache, element, uia_core.max_dom_ancestor_depth);
    defer walk.deinit();
    const target_hwnd: sdk.UIA_HWND = @ptrFromInt(window.hwnd);
    var contextual = false;
    var collapsed = false;
    var saw_document = false;
    while (walk.node() != null) {
        if (!contextual or (kind == .collapsed and !collapsed)) {
            const found_id = if (walk.depth == 0) id else walk.automationId(allocator) catch |err| switch (err) {
                error.InvalidElementText => "",
                else => return err,
            };
            const found_class = if (walk.depth == 0) class else walk.className(allocator) catch |err| switch (err) {
                error.InvalidElementText => "",
                else => return err,
            };
            for ([_][]const u8{ found_id, found_class }) |value| {
                contextual = contextual or contains(value, "yt-live-chat") != null or contains(value, "yt-reaction-control-panel") != null;
                collapsed = collapsed or domain.text.containsWord(value, "collapsed-button");
            }
        }
        if (try walk.controlType() == sdk.UIA_DocumentControlTypeId) {
            if (!contextual or (kind == .collapsed and !collapsed)) return null;
            if (in_bound_page) {
                return .{ .kind = kind, .panel_id = std.ascii.eqlIgnoreCase(id, "reaction-control-panel") };
            }
            saw_document = true;
            try walk.switchToDocumentWalker(core, window, true);
        }
        if (try walk.nativeHandle() == target_hwnd) {
            if (saw_document) {
                return .{ .kind = kind, .panel_id = std.ascii.eqlIgnoreCase(id, "reaction-control-panel") };
            }
            break;
        }
        if (!walk.switched and contextual and (kind != .collapsed or collapsed)) {
            if (in_bound_page) {
                return .{ .kind = kind, .panel_id = std.ascii.eqlIgnoreCase(id, "reaction-control-panel") };
            }
            try walk.switchToDocumentWalker(core, window, false);
        }
        try walk.advance();
    }
    return null;
}

const Choice = struct {
    element: win.ComPtr(win.Element) = .{},
    count: usize = 0,

    fn record(self: *Choice, element: *win.Element) void {
        self.count += 1;
        if (self.count != 1) return;
        self.element = win.ComPtr(win.Element).initRetained(element);
    }

    fn result(self: *Choice) win.ComPtr(win.Element) {
        if (self.count != 1) return .{};
        return self.element.move();
    }

    fn deinit(self: *Choice) void {
        self.element.deinit();
    }
};

pub fn findLauncherInAllocWithToken(
    core: *uia_core.UiaCore,
    window: *uia_core.Window,
    page: ?*win.Element,
    exec_token: protocol.ExecutionToken,
    backing_allocator: std.mem.Allocator,
) !win.ComPtr(win.Element) {
    if (exec_token.isAborted()) return .{};
    var root_scope = try core.resolveRoot(page, window.hwnd);
    defer root_scope.deinit();
    const condition = try core.conditionFor(.launcher);
    const cache = try core.cacheFor(.reaction);
    if (exec_token.isAborted()) return .{};
    var iter = try uia_core.ElementArrayIter.init(root_scope.element, sdk.TreeScope_Descendants, condition, cache);
    defer iter.deinit();
    var buttons: Choice = .{};
    defer buttons.deinit();
    var panels: Choice = .{};
    defer panels.deinit();
    var all: Choice = .{};
    defer all.deinit();
    var stack = std.heap.stackFallback(4096, backing_allocator);
    var arena = std.heap.ArenaAllocator.init(stack.get());
    defer arena.deinit();
    const temp = arena.allocator();
    var iter_idx: usize = 0;
    while (try iter.next()) |owned_el| {
        var element_ptr = owned_el;
        defer element_ptr.deinit();
        if (exec_token.isAbortedThrottled(iter_idx)) return .{};
        iter_idx += 1;
        _ = arena.reset(.retain_capacity);
        const element = element_ptr.get().?;
        const match = (launcherWithCache(core, window, element, temp, page != null) catch |err| if (win.isTransientElementError(err)) continue else return err) orelse continue;
        if (match.kind == .collapsed) buttons.record(element);
        if (match.panel_id) panels.record(element);
        all.record(element);
    }
    if (buttons.count != 0) return buttons.result();
    const panel = panels.result();
    return if (panel.get() != null) panel else all.result();
}

pub fn hoverPoint(core: *uia_core.UiaCore, target: *win.Element) !?win.Point {
    var point: win.Point = undefined;
    var known: sdk.BOOL = sdk.FALSE;
    win.check(win.call("GetClickablePoint", target, .{ &point, &known })) catch |err| {
        if (win.isTransientElementError(err)) return null;
        return err;
    };
    if (known == sdk.FALSE) return null;
    const nav_cache = try core.cacheFor(.nav);
    var hit = win.objectOrNull(win.Element, "ElementFromPointBuildCache", core.automation.get().?, .{ point, nav_cache }) catch |err| {
        if (win.isTransientElementError(err)) return null;
        return err;
    };
    defer hit.deinit();
    const hit_el = hit.get() orelse return null;
    var walk = uia_core.AncestorWalker.init(core.raw.get().?, nav_cache, hit_el, 12);
    defer walk.deinit();
    while (walk.node()) |element| {
        const matched = (core.sameOrStale(target, element) catch |err| {
            if (win.isTransientElementError(err)) return null;
            return err;
        }) == .equal;
        if (matched) return point;
        const role = walk.controlType() catch |err| {
            if (win.isTransientElementError(err)) return null;
            return err;
        };
        if (role == sdk.UIA_WindowControlTypeId) return null;
        walk.advance() catch |err| {
            if (win.isTransientElementError(err)) return null;
            return err;
        };
    }
    return null;
}

pub fn hover(rt: Runtime, allocator: std.mem.Allocator, ctx: RequestContext, reply: *Reply) !void {
    const page = ctx.page.document;
    var target = try findLauncherInAllocWithToken(rt.client, ctx.window, page, ctx.exec, allocator);
    defer target.deinit();
    const target_el = target.get() orelse {
        if (!try ctx.recheck(rt.client, .{ .foreground = true, .page = true, .fresh = true, .fg_loss_state = .wrong_window }, reply)) return;
        reply.state = .unsupported;
        return;
    };
    const point = (try hoverPoint(rt.client, target_el)) orelse {
        if (!try ctx.recheck(rt.client, .{ .foreground = true, .page = true, .fresh = true, .fg_loss_state = .wrong_window }, reply)) return;
        reply.state = .unsupported;
        return;
    };
    // Intentional TOCTOU recheck (`fresh = true`) after `findLauncherInAlloc` + `hoverPoint` before cursor side effect.
    if (!try ctx.recheck(rt.client, .{ .video = true, .page = true, .foreground = true, .fresh = true, .fg_loss_state = .wrong_window }, reply)) return;
    if (win.core.SetPhysicalCursorPos(point.x, point.y) != win.core.FALSE) {
        ctx.obs.reset();
        reply.state = .hovered;
    } else {
        reply.state = .unavailable;
    }
}

pub fn captureReaction(
    rt: Runtime,
    out_alloc: std.mem.Allocator,
    allocator: std.mem.Allocator,
    ctx: RequestContext,
    point: win.Point,
    reply: *Reply,
) !void {
    const page = ctx.page.document;
    if (!try ctx.recheck(rt.client, .{ .page = true, .fg_loss_state = .wrong_window }, reply)) return;
    const capture_cond = try rt.client.conditionFor(.reaction_capture);
    const capture_cache = try rt.client.cacheFor(.reaction);
    const captured = captureWithResources(allocator, rt.client, capture_cond, capture_cache, ctx.window, point, page, ctx.exec) catch |err| switch (err) {
        error.CaptureCancelled => {
            reply.state = .cancelled;
            return;
        },
        error.CaptureTimedOut => {
            reply.state = .changed;
            return;
        },
        error.WrongWindow => {
            if (try ctx.recheck(rt.client, .{ .page = true, .fresh = true, .fg_loss_state = .wrong_window }, reply)) {
                reply.state = .wrong_window;
            }
            return;
        },
        else => return err,
    };
    defer if (captured) |tokens| domain.reaction.freeTokens(allocator, tokens);
    // Verify video & active page stability in a single fresh recheck so SPA navigation during
    // capture reports `.changed` rather than `.unsupported`.
    if (!try ctx.recheck(rt.client, .{ .video = true, .page = true, .fresh = true, .fg_loss_state = .wrong_window }, reply)) return;
    if (captured) |tokens| {
        const browser = try windowBrowserName(allocator, ctx.window);
        try reply.setCaptured(out_alloc, browser, tokens);
        reply.state = .captured;
    } else {
        reply.state = .unsupported;
    }
}

pub fn react(
    rt: Runtime,
    allocator: std.mem.Allocator,
    ctx: RequestContext,
    reaction_num: ?u8,
    pending_reactions_out: ?*session.ReactionGroupSlot,
    reply: *Reply,
) !void {
    const page_doc = ctx.page.document;
    const page_token = ctx.page.token;
    const send = reaction_num != null;
    const index: usize = if (reaction_num) |num| blk: {
        if (num < 1 or num > protocol.max_reaction_index) return;
        break :blk @as(usize, num - 1);
    } else 0;
    if (!try ctx.recheck(rt.client, .{ .foreground = true, .fg_loss_state = .wrong_window }, reply)) return;
    const browser = try windowBrowserName(allocator, ctx.window);
    const registration = rt.registry.registration(browser);
    // Always verify active page before Registry.find so `reaction_send` on an inactive tab fails
    // immediately with `.changed` instead of running a full DOM scan (uses `obs` cache with 0 extra RTT on hit).
    if (!try ctx.recheck(rt.client, .{ .page = true, .fg_loss_state = .wrong_window }, reply)) return;
    const reg = registration orelse {
        reply.state = .not_registered;
        return;
    };
    var found = rt.registry.findWithToken(allocator, rt.client, rt.sessions, ctx.window, ctx.video, reg, page_doc, page_token, if (send) index else null, ctx.exec) catch |err| switch (err) {
        error.InputCancelled => {
            reply.state = .cancelled;
            return;
        },
        else => return err,
    };
    defer found.deinit();
    const target_el: ?*win.Element = if (send) found.target_element.get() else null;
    if ((send and target_el == null) or (!send and found.group == null)) {
        if (!try ctx.recheck(rt.client, .{ .page = true, .fresh = true, .fg_loss_state = .wrong_window }, reply)) return;
        reply.state = .menu_closed;
        return;
    }
    if (!try ctx.recheck(rt.client, .{ .foreground = true, .fg_loss_state = .wrong_window }, reply)) return;
    var pattern: ?win.Invoker = null;
    defer if (pattern) |*invoke| invoke.deinit();
    if (send) {
        const element = target_el.?;
        // Both cache hits (BuildUpdatedCache) and cache misses (FindAllBuildCache)
        // already verified fresh IsEnabled && !IsOffscreen moments ago; avoid redundant live COM calls.
        pattern = try win.invokerCached(element);
        if (pattern == null) {
            if (!try ctx.recheck(rt.client, .{ .page = true, .fresh = true, .fg_loss_state = .wrong_window }, reply)) return;
            reply.state = .unsupported;
            return;
        }
    }
    // After a cold DOM scan (`!found.cached`), reconfirm both video and active page fresh.
    // On a cache-hit `reaction_send`, active page and video were just confirmed above before single-element
    // `BuildUpdatedCache`, so reuse the request's observed video (reading live if unqueried) and check foreground.
    if (!found.cached) {
        if (!try ctx.recheck(rt.client, .{ .video = true, .page = true, .fresh = true, .fg_loss_state = .wrong_window }, reply)) return;
    } else if (send) {
        if (!try ctx.recheck(rt.client, .{ .video = true, .foreground = true, .fg_loss_state = .wrong_window }, reply)) return;
    }
    // On 1-RTT `reaction_send(bind)` (no `page_token` yet), hand the freshly-found group to `commitPageBinding`
    // so it is stored atomically into the newly-created `PageSession`.
    if (page_token == null and found.group != null) {
        if (pending_reactions_out) |slot| {
            slot.set(browser, found.group.?);
            found.group = null;
        }
    }
    if (pattern) |invoke| {
        reply.state = .unknown;
        try invoke.operate();
        ctx.obs.reset();
        reply.state = .operated;
    } else reply.state = .ready;
}

test "launcher labels preserve priority and require complete class words" {
    try std.testing.expectEqual(Launcher.collapsed, classifyLauncher("reaction-control-panel", "icon yt-reaction-control-panel-button-view-model active", "React").?);
    try std.testing.expectEqual(Launcher.panel, classifyLauncher("reaction-control-panel", "", "Other").?);
    try std.testing.expectEqual(Launcher.labelled, classifyLauncher("", "", "リアクションを表示").?);
    try std.testing.expect(classifyLauncher("", "not_yt-reaction-control-panel-button-view-model", "") == null);
}

test "configureDirect installs typed registrations and aliases cover all five kinds" {
    const entries = [_]Registration{.{
        .browser = "brave",
        .tokens = .{
            .{ .name = "ハート", .id = "", .class = "btn", .type = 50000 },
            .{ .name = "😀", .id = "", .class = "btn", .type = 50000 },
            .{ .name = "お祝い", .id = "", .class = "btn", .type = 50000 },
            .{ .name = "😯", .id = "", .class = "btn", .type = 50000 },
            .{ .name = "100 points", .id = "", .class = "btn", .type = 50000 },
        },
    }};
    var registry: Registry = .{ .allocator = std.testing.allocator };
    defer registry.deinit();
    try registry.configureDirect(&entries);
    const saved = registry.registration("brave").?;
    for (saved.tokens, 0..) |token, kind| try std.testing.expect(aliasMatches(token, kind));
    try std.testing.expect(registry.registration("Brave") == null);
}

test "configureDirect preserves empty class names and replaces previous snapshot cleanly" {
    var registry: Registry = .{ .allocator = std.testing.allocator };
    defer registry.deinit();
    const first = [_]Registration{.{
        .browser = "firefox",
        .tokens = .{
            .{ .name = "Heart", .id = "", .class = "", .type = 50000 },
            .{ .name = "Smile", .id = "", .class = "", .type = 50000 },
            .{ .name = "Party", .id = "", .class = "", .type = 50000 },
            .{ .name = "Surprise", .id = "", .class = "", .type = 50000 },
            .{ .name = "100 points", .id = "", .class = "", .type = 50000 },
        },
    }};
    try registry.configureDirect(&first);
    const token = registry.registration("firefox").?.tokens[0];
    try std.testing.expectEqualStrings("Heart", token.name);
    try std.testing.expectEqualStrings("", token.class);
    try std.testing.expectEqual(@as(i32, 50000), token.type);
    try registry.configureDirect(&.{});
    try std.testing.expect(registry.registration("firefox") == null);
}

test "registration counts a reaction button and its image once but rejects other duplicates" {
    const provider = @import("uia_test_provider.zig");
    var client = provider.client();
    var menu: provider.Node = .{ .kind = sdk.UIA_GroupControlTypeId };
    var button: provider.Node = .{ .kind = sdk.UIA_ButtonControlTypeId, .parent = &menu };
    var other_button: provider.Node = .{ .kind = sdk.UIA_ButtonControlTypeId, .parent = &menu };
    var wrapper: provider.Node = .{ .kind = sdk.UIA_GroupControlTypeId, .parent = &button };
    var image: provider.Node = .{ .kind = sdk.UIA_ImageControlTypeId, .parent = &wrapper };
    var candidates = [_]CaptureRecord{
        .{ .token = .{ .name = "Heart", .id = "", .class = "", .type = button.kind }, .element = win.ComPtr(win.Element).fromOwned(&button.element) },
        .{ .token = .{ .name = "Heart", .id = "", .class = "", .type = image.kind }, .element = win.ComPtr(win.Element).fromOwned(&image.element) },
    };
    try std.testing.expectEqual(@as(?usize, 0), try matchingButton(&client, &candidates, 0, 1, 0));
    try std.testing.expectEqual(@as(?usize, 0), try matchingButton(&client, &candidates, 1, 0, 0));

    candidates[1].token.name = "Heart Smile";
    try std.testing.expect((try matchingButton(&client, &candidates, 0, 1, 0)) == null);
    candidates[1].token.name = "Heart";

    image.parent = &other_button;
    try std.testing.expect((try matchingButton(&client, &candidates, 0, 1, 0)) == null);
    image.parent = &wrapper;
    wrapper.parent_fails = true;
    try std.testing.expect((try matchingButton(&client, &candidates, 0, 1, 0)) == null);
    candidates[1].element = win.ComPtr(win.Element).fromOwned(&other_button.element);
    candidates[1].token.type = other_button.kind;
    try std.testing.expect((try matchingButton(&client, &candidates, 0, 1, 0)) == null);
    for ([_]*provider.Node{ &menu, &button, &other_button, &wrapper, &image }) |node|
        try node.expectReleased();
}
