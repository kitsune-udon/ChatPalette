const std = @import("std");
const builtin = @import("builtin");
const domain = @import("domain");
const spec_constants = @import("spec_constants");
const reaction_domain = domain.reaction;
const fixed_lru = @import("fixed_lru.zig");
const win = @import("windows.zig");
const uia = @import("uia.zig");
const sdk = win.sdk;
const eq = std.mem.eql;

const Token = reaction_domain.Token;
const token_count = reaction_domain.token_count;
pub const Registration = reaction_domain.DecodedRegistration;
const Group = [token_count]win.ComPtr(win.Element);
const validTokens = reaction_domain.validTokens;
const labels = reaction_domain.labels;
const aliasMatches = reaction_domain.aliasMatches;

pub const Scope = struct { document: *win.Element, token: [32]u8 };
const CacheEntry = struct {
    hwnd: usize,
    page: ?[32]u8,
    video: uia.Video,
    browser_len: u8,
    browser_buf: [64]u8,
    group: Group,

    fn browser(self: *const CacheEntry) []const u8 {
        return self.browser_buf[0..self.browser_len];
    }

    fn init(hwnd: usize, page: ?[32]u8, video: uia.Video, browser_name: []const u8, group: Group) CacheEntry {
        var entry: CacheEntry = .{
            .hwnd = hwnd,
            .page = page,
            .video = video,
            .browser_len = @intCast(@min(browser_name.len, 64)),
            .browser_buf = undefined,
            .group = group,
        };
        @memcpy(entry.browser_buf[0..entry.browser_len], browser_name[0..entry.browser_len]);
        return entry;
    }
};

pub const Registry = struct {
    allocator: std.mem.Allocator,
    arena: ?std.heap.ArenaAllocator = null,
    profiles: []Registration = &.{},
    conditions: []win.ComPtr(win.Condition) = &.{},
    cache: fixed_lru.FixedLru(CacheEntry, spec_constants.reaction_group_cache_slots) = .{},
    capture_condition: win.ComPtr(win.Condition) = .{},

    fn deinitEntry(_: void, entry: *CacheEntry) void {
        deinitGroup(&entry.group);
    }

    fn clearCache(self: *Registry) void {
        self.cache.clear({}, deinitEntry);
    }

    /// Evicts any cached reaction button group bound to an evicted `(hwnd, page)` proof.
    pub fn evictPage(self: *Registry, hwnd: usize, page: [32]u8) void {
        const Ctx = struct {
            hwnd: usize,
            page: [32]u8,
            fn keep(c: @This(), entry: *const CacheEntry) bool {
                return !(entry.hwnd == c.hwnd and std.meta.eql(entry.page, c.page));
            }
            fn onRemove(_: @This(), entry: *CacheEntry) void {
                deinitEntry({}, entry);
            }
        };
        self.cache.prune(Ctx{ .hwnd = hwnd, .page = page }, Ctx.keep, Ctx.onRemove);
    }

    fn releaseConditions(self: *Registry) void {
        for (self.conditions) |*slot| slot.deinit();
        self.conditions = &.{};
    }

    pub fn deinit(self: *Registry) void {
        self.clearCache();
        self.releaseConditions();
        self.capture_condition.deinit();
        if (self.arena) |*arena| {
            arena.deinit();
            self.arena = null;
        }
        self.profiles = &.{};
    }

    fn getCaptureCondition(self: *Registry, client: *uia.Client) !*win.Condition {
        if (self.capture_condition.get()) |cond| return cond;
        const automation = client.automation.get().?;
        var invoke = try win.booleanConditionPtr(automation, sdk.UIA_IsInvokePatternAvailablePropertyId);
        defer invoke.deinit();
        var button = try win.integerConditionPtr(automation, sdk.UIA_ControlTypePropertyId, sdk.UIA_ButtonControlTypeId);
        defer button.deinit();
        var base = try win.objectPtr(win.Condition, "CreateOrCondition", automation, .{ invoke.get().?, button.get().? });
        defer base.deinit();
        self.capture_condition = try win.enabledVisibleConditionPtr(automation, base.get().?);
        return self.capture_condition.get().?;
    }

    pub fn capture(self: *Registry, allocator: std.mem.Allocator, client: *uia.Client, window: *uia.Window, point: win.Point, page: ?*win.Element) !Capture {
        const condition = try self.getCaptureCondition(client);
        const cache = try client.cacheFor(.reaction_capture);
        return captureWithResources(allocator, client, condition, cache, window, point, page);
    }

    const ResolvedCondition = struct {
        condition: *win.Condition,
        owned: win.ComPtr(win.Condition) = .{},

        fn deinit(self: *ResolvedCondition) void {
            self.owned.deinit();
        }
    };

    fn getCondition(self: *Registry, client: *uia.Client, profile: Registration) !ResolvedCondition {
        for (self.profiles, self.conditions) |entry, *slot| {
            if (!eq(u8, entry.browser, profile.browser)) continue;
            if (slot.get()) |cached| return .{ .condition = cached };
            slot.* = try buildTokensCondition(client, profile.tokens);
            return .{ .condition = slot.get().? };
        }
        var built = try buildTokensCondition(client, profile.tokens);
        return .{ .condition = built.get().?, .owned = built };
    }

    pub fn configure(self: *Registry, json: []const u8) !void {
        var check_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer check_arena.deinit();
        const temp = check_arena.allocator();

        var candidate = std.heap.ArenaAllocator.init(self.allocator);
        errdefer candidate.deinit();
        const arena = candidate.allocator();
        const profiles = try reaction_domain.parseRegistrationSnapshot(arena, temp, json);
        const conditions = try arena.alloc(win.ComPtr(win.Condition), profiles.len);
        @memset(conditions, .{});
        self.clearCache();
        self.releaseConditions();
        if (self.arena) |*previous| previous.deinit();
        self.arena = candidate;
        self.profiles = profiles;
        self.conditions = conditions;
    }

    pub fn registration(self: Registry, browser: []const u8) ?Registration {
        for (self.profiles) |profile| if (eq(u8, browser, profile.browser)) return profile;
        return null;
    }

    // Returned group borrows references owned by this registry.
    pub fn find(self: *Registry, allocator: std.mem.Allocator, client: *uia.Client, window: *uia.Window, video: uia.Video, profile: Registration, page: ?Scope, target_index: ?usize) !Lookup {
        const page_token = if (page) |scope| scope.token else null;
        const check_belongs = page == null;
        const cache = try client.cacheFor(if (target_index != null) .reaction_send else .reaction_check);
        var i = self.cache.len;
        while (i > 0) {
            i -= 1;
            const entry = &self.cache.items[i];
            if (!win.isWindowAlive(entry.hwnd)) {
                self.cache.removeAt(i, {}, deinitEntry);
                continue;
            }
            if (entry.hwnd != window.hwnd) continue;
            const same_context = std.meta.eql(entry.page, page_token) and
                eq(u8, &entry.video, &video) and
                eq(u8, entry.browser(), profile.browser);
            if (!same_context) continue;
            if (target_index) |index| {
                const send_cached = try client.cacheFor(.reaction_send_cached);
                var stack = std.heap.stackFallback(2048, allocator);
                var scratch = std.heap.ArenaAllocator.init(stack.get());
                defer scratch.deinit();
                var refreshed = validElement(scratch.allocator(), send_cached, window, entry.group[index].get().?, profile.tokens[index], check_belongs) catch |err| if (win.isTransientElementError(err)) win.ComPtr(win.Element){} else return err;
                if (refreshed.take()) |updated| {
                    entry.group[index].reset(updated);
                    return .{ .group = &self.cache.promote(i).group, .cached = true };
                }
            } else {
                const ok = validGroup(allocator, cache, window, &entry.group, profile.tokens, check_belongs) catch |err| if (win.isTransientElementError(err)) false else return err;
                if (ok) {
                    return .{ .group = &self.cache.promote(i).group, .cached = true };
                }
            }
            // Only remove the matching context entry when its elements fail validation.
            self.cache.removeAt(i, {}, deinitEntry);
        }
        var resolved = try self.getCondition(client, profile);
        defer resolved.deinit();
        const found = try lookup(allocator, client, resolved.condition, cache, window, profile.tokens, if (page) |scope| scope.document else null);
        if (found.group) |group| {
            const pushed = self.cache.push(CacheEntry.init(window.hwnd, page_token, video, profile.browser, group), {}, deinitEntry);
            return .{ .group = &pushed.group, .cached = false };
        }
        return .{ .detail = found.detail };
    }
};

fn deinitGroup(group: *Group) void {
    for (group) |*element| element.deinit();
}

fn queryProcessBrowser(allocator: std.mem.Allocator, pid: u32) ![]const u8 {
    if (pid == 0) return error.WindowUnavailable;
    const process = sdk.OpenProcess(sdk.PROCESS_QUERY_LIMITED_INFORMATION, sdk.FALSE, pid) orelse return error.BrowserUnavailable;
    defer _ = sdk.CloseHandle(process);
    var stack_path: [1024]u16 = undefined;
    var heap_path: ?[]u16 = null;
    defer if (heap_path) |buf| allocator.free(buf);
    var len: u32 = stack_path.len;
    const path: []const u16 = if (sdk.QueryFullProcessImageNameW(process, 0, &stack_path, &len) != sdk.FALSE)
        stack_path[0..len]
    else blk: {
        if (sdk.GetLastError() != sdk.ERROR_INSUFFICIENT_BUFFER) return error.BrowserUnavailable;
        const wide = try allocator.alloc(u16, 32768);
        heap_path = wide;
        len = @intCast(wide.len);
        if (sdk.QueryFullProcessImageNameW(process, 0, wide.ptr, &len) == sdk.FALSE) return error.BrowserUnavailable;
        break :blk wide[0..len];
    };
    const name = path[if (std.mem.lastIndexOfScalar(u16, path, '\\')) |slash| slash + 1 else 0..];
    const without_extension = if (std.mem.lastIndexOfScalar(u16, name, '.')) |dot| name[0..dot] else name;
    const result = try std.unicode.utf16LeToUtf8Alloc(allocator, without_extension);
    errdefer allocator.free(result);
    for (result) |*ch| ch.* = std.ascii.toLower(ch.*);
    if (!reaction_domain.validateBrowserName(result)) return error.BrowserUnavailable;
    return result;
}

pub fn browserName(allocator: std.mem.Allocator, hwnd: usize) ![]const u8 {
    return queryProcessBrowser(allocator, win.windowProcessId(hwnd));
}

pub fn windowBrowserName(allocator: std.mem.Allocator, window: *uia.Window) ![]const u8 {
    if (builtin.is_test and window.browser_len != 0) return window.browser_buf[0..window.browser_len];
    const pid = win.windowProcessId(window.hwnd);
    if (pid == 0) return error.WindowUnavailable;
    if (window.cachedBrowser(pid)) |cached| return cached;
    const resolved = try queryProcessBrowser(allocator, pid);
    defer allocator.free(resolved);
    return window.storeBrowser(pid, resolved);
}

fn record(allocator: std.mem.Allocator, element: *win.Element) !Token {
    return .{
        .name = try win.string(allocator, "get_CachedName", element),
        .id = try win.string(allocator, "get_CachedAutomationId", element),
        .class = try win.string(allocator, "get_CachedClassName", element),
        .type = try win.get(i32, "get_CachedControlType", element, .{}),
    };
}

fn validElement(temp: std.mem.Allocator, cache: *sdk.IUIAutomationCacheRequest, window: *uia.Window, element: *win.Element, token: Token, check_belongs: bool) !win.ComPtr(win.Element) {
    var updated = win.ComPtr(win.Element).fromOwned(try win.object(win.Element, "BuildUpdatedCache", element, .{cache}));
    defer updated.deinit();
    const el = updated.get().?;
    if (!try win.flag("get_CachedIsEnabled", el) or try win.flag("get_CachedIsOffscreen", el)) return .{};
    if (!token.equal(try record(temp, el))) return .{};
    if (check_belongs and !try window.belongs(el)) return .{};
    return win.ComPtr(win.Element).fromOwned(updated.take());
}

fn validGroup(allocator: std.mem.Allocator, cache: *sdk.IUIAutomationCacheRequest, window: *uia.Window, group: *Group, tokens: [token_count]Token, check_belongs: bool) !bool {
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
    if (win.call("GetCachedPropertyValue", element, .{ sdk.UIA_RuntimeIdPropertyId, &variant.raw }) == sdk.S_OK) {
        defer variant.deinit();
        if (variant.i32SafeArray()) |array| {
            return copyRuntimeIdArray(allocator, array);
        }
    }
    var array = win.SafeArray.fromOwned(try win.get([*c]sdk.SAFEARRAY, "GetRuntimeId", element, .{}));
    defer array.deinit();
    return copyRuntimeIdArray(allocator, array.raw);
}

pub const Lookup = struct { group: ?*const Group = null, detail: []const u8 = "", cached: bool = false };
const OwnedLookup = struct { group: ?Group = null, detail: []const u8 = "" };

fn buildTokensCondition(client: *uia.Client, tokens: [token_count]Token) !win.ComPtr(win.Condition) {
    const automation = client.automation.get().?;
    var condition: win.ComPtr(win.Condition) = .{};
    errdefer condition.deinit();
    for (tokens) |token| {
        var name = try win.textConditionPtr(automation, sdk.UIA_NamePropertyId, token.name);
        defer name.deinit();
        var control = try win.integerConditionPtr(automation, sdk.UIA_ControlTypePropertyId, token.type);
        defer control.deinit();
        var both = try win.objectPtr(win.Condition, "CreateAndCondition", automation, .{ name.get().?, control.get().? });
        defer both.deinit();
        if (condition.get()) |previous| {
            condition.reset(try win.object(win.Condition, "CreateOrCondition", automation, .{ previous, both.get().? }));
        } else {
            condition = both.move();
        }
    }
    return condition;
}

fn lookup(allocator: std.mem.Allocator, client: *uia.Client, condition: *win.Condition, cache: *sdk.IUIAutomationCacheRequest, window: *uia.Window, tokens: [token_count]Token, page: ?*win.Element) !OwnedLookup {
    var owned_root: win.ComPtr(win.Element) = .{};
    defer owned_root.deinit();
    const root = page orelse blk: {
        owned_root = try client.root(window.hwnd);
        break :blk owned_root.get().?;
    };
    var iter = try uia.ElementArrayIter.init(root, sdk.TreeScope_Descendants, condition, cache);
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
    var counts = [_]usize{0} ** token_count;
    var identities = [_]std.ArrayList([]const i32){.empty} ** token_count;
    while (try iter.next()) |owned_el| {
        _ = row_arena.reset(.retain_capacity);
        var element_ptr = owned_el;
        defer element_ptr.deinit();
        const element = element_ptr.get().?;
        const actual = record(row_temp, element) catch |err| if (win.isTransientElementError(err)) continue else return err;
        for (tokens, 0..) |expected, n| {
            if (!expected.equal(actual)) continue;
            counts[n] += 1;
            const enabled = win.get(sdk.BOOL, "get_CachedIsEnabled", element, .{}) catch |err| if (win.isTransientElementError(err)) 0 else return err;
            if (enabled == 0) break;
            const offscreen = win.get(sdk.BOOL, "get_CachedIsOffscreen", element, .{}) catch |err| if (win.isTransientElementError(err)) 1 else return err;
            if (offscreen != 0) break;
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
    var passed = true;
    var distinct_flags = [_]bool{true} ** token_count;
    for (0..token_count) |n| {
        const visible = identities[n].items;
        if (visible.len != 1) {
            passed = false;
            continue;
        }
        var distinct = visible[0].len != 0;
        for (identities[0..n]) |previous| {
            if (previous.items.len == 1 and eq(i32, previous.items[0], visible[0])) distinct = false;
        }
        if (!distinct) {
            distinct_flags[n] = false;
            passed = false;
        }
    }
    if (passed) {
        var group: Group = @splat(.{});
        for (&selected, &group) |*entry, *slot| slot.* = win.ComPtr(win.Element).fromOwned(entry.take());
        return .{ .group = group };
    }
    // Format diagnostic detail only on failure to keep the hot success path allocation-free.
    var detail: std.ArrayList(u8) = .empty;
    defer detail.deinit(allocator);
    try detail.appendSlice(allocator, "登録したボタンを直接検索: ");
    for (tokens, 0..) |token, n| {
        if (n != 0) try detail.appendSlice(allocator, " / ");
        try detail.print(allocator, "[{s}] 一致={d}、表示中={d}", .{ token.name, counts[n], identities[n].items.len });
        if (!distinct_flags[n]) {
            try detail.print(allocator, " / [{s}] 識別情報が不明または重複", .{token.name});
        }
    }
    return .{ .detail = try detail.toOwnedSlice(allocator) };
}

pub const Capture = struct { tokens: ?[token_count]Token = null, detail: []const u8 = "" };

const CaptureRecord = struct { token: Token, element: win.ComPtr(win.Element), bounds: ?sdk.RECT = null };

fn horizontallyNear(a: sdk.RECT, b: sdk.RECT) bool {
    const width = @as(i64, a.right) - a.left;
    return @abs(@as(i64, a.left) - b.left) <= width;
}

fn appendLimited(text: *std.ArrayList(u8), allocator: std.mem.Allocator, value: []const u8, limit: usize) !void {
    var length = @min(value.len, limit);
    if (length < value.len) {
        while (length > 0 and value[length] & 0xc0 == 0x80) length -= 1;
    }
    try text.appendSlice(allocator, value[0..length]);
}

fn cachedBounds(element: *win.Element) !?sdk.RECT {
    if (element.lpVtbl.*.get_CachedBoundingRectangle != null) {
        return win.get(sdk.RECT, "get_CachedBoundingRectangle", element, .{}) catch |err| {
            if (win.isTransientElementError(err)) return null;
            return err;
        };
    }
    return null;
}

fn captureDetail(
    allocator: std.mem.Allocator,
    candidates: []CaptureRecord,
    matches: [5]usize,
    selected: [5]usize,
    out: *std.ArrayList(u8),
) !void {
    var recognized: usize = 0;
    for (matches) |count| if (count == 1) {
        recognized += 1;
    };
    try out.print(allocator, "操作対象={d}、識別={d}/5、不足=", .{ candidates.len, recognized });
    for ([_]bool{ false, true }) |duplicate| {
        if (duplicate) try out.appendSlice(allocator, "、重複=");
        var comma = false;
        for (labels, matches) |label, count| {
            if (if (duplicate) count > 1 else count == 0) {
                if (comma) try out.append(allocator, ',');
                try out.appendSlice(allocator, label);
                comma = true;
            }
        }
    }
    var reference: ?sdk.RECT = null;
    var top: i64 = std.math.maxInt(i32);
    var bottom: i64 = std.math.minInt(i32);
    if (recognized >= 2) {
        for (matches, selected) |count, index| {
            if (count != 1) continue;
            const rect = (try cachedBounds(candidates[index].element.get().?)) orelse {
                reference = null;
                break;
            };
            candidates[index].bounds = rect;
            if (reference == null and rect.right > rect.left) reference = rect;
            top = @min(top, rect.top);
            bottom = @max(bottom, rect.bottom);
        }
    }
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(allocator);
    try out.appendSlice(allocator, "、近くのボタン名=[");
    for (candidates, 0..) |*candidate, n| {
        if (reference) |ref| {
            const rect = candidate.bounds orelse ((try cachedBounds(candidate.element.get().?)) orelse continue);
            const height = @as(i64, ref.bottom) - ref.top;
            if (!horizontallyNear(ref, rect) or rect.top < top - height or rect.bottom > bottom + height) continue;
        } else if (n >= 40) break;
        if (names.items.len != 0) try names.appendSlice(allocator, " | ");
        var label_stack = std.heap.stackFallback(256, allocator);
        const label_alloc = label_stack.get();
        const label = try std.fmt.allocPrint(label_alloc, "{s} {{{s}}}", .{ candidate.token.name, candidate.token.id });
        defer label_alloc.free(label);
        try appendLimited(&names, allocator, label, 80);
        if (names.items.len >= 700) break;
    }
    try appendLimited(out, allocator, names.items, 700);
    try out.append(allocator, ']');
}

fn imageBelongsToButton(client: *uia.Client, image: *win.Element, button: *win.Element) !bool {
    const cache = try client.documentCache();
    var first_parent = try win.objectOrNullPtr(win.Element, "GetParentElementBuildCache", client.raw.get().?, .{ image, cache });
    defer first_parent.deinit();
    const start = first_parent.get() orelse return false;
    var walk = uia.AncestorWalker.init(client.raw.get().?, cache, start, 7);
    defer walk.deinit();
    while (walk.node()) |element| {
        if (try client.same(element, button)) return true;
        if (try walk.controlType() == sdk.UIA_ButtonControlTypeId) return false;
        try walk.advance();
    }
    return false;
}

fn matchingButton(client: *uia.Client, candidates: []const CaptureRecord, first: usize, second: usize, reaction_kind: usize) !?usize {
    const button, const image = if (candidates[first].token.type == sdk.UIA_ButtonControlTypeId)
        .{ first, second }
    else
        .{ second, first };
    if (candidates[button].token.type != sdk.UIA_ButtonControlTypeId or candidates[image].token.type != sdk.UIA_ImageControlTypeId)
        return null;
    for (0..labels.len) |kind| {
        if (kind != reaction_kind and (aliasMatches(candidates[button].token, kind) or aliasMatches(candidates[image].token, kind)))
            return null;
    }
    // Some providers expose an invokable image with the same label inside its button.
    const belongs = imageBelongsToButton(client, candidates[image].element.get().?, candidates[button].element.get().?) catch |err| {
        if (!win.isTransientElementError(err)) return err;
        return null;
    };
    if (!belongs) return null;
    return button;
}

fn dupeToken(allocator: std.mem.Allocator, token: Token) !Token {
    const name = try allocator.dupe(u8, token.name);
    errdefer allocator.free(name);
    const id = try allocator.dupe(u8, token.id);
    errdefer allocator.free(id);
    const class = try allocator.dupe(u8, token.class);
    return .{ .name = name, .id = id, .class = class, .type = token.type };
}

fn freeToken(allocator: std.mem.Allocator, token: Token) void {
    allocator.free(token.name);
    allocator.free(token.id);
    allocator.free(token.class);
}

pub fn freeTokens(allocator: std.mem.Allocator, tokens: [token_count]Token) void {
    for (tokens) |token| freeToken(allocator, token);
}

fn captureWithResources(
    allocator: std.mem.Allocator,
    client: *uia.Client,
    condition: *win.Condition,
    cache: *sdk.IUIAutomationCacheRequest,
    window: *uia.Window,
    point: win.Point,
    page: ?*win.Element,
) !Capture {
    const nav_cache = try client.documentCache();
    var current = win.ComPtr(win.Element).fromOwned(try win.objectOrNull(win.Element, "ElementFromPointBuildCache", client.automation.get().?, .{ point, nav_cache }));
    defer current.deinit();
    if (current.get() == null) return error.WrongWindow;
    if (page) |doc| {
        if (!try client.inDocumentCached(window, current.get().?, doc)) return error.WrongWindow;
    } else if (!try window.belongs(current.get().?)) {
        return error.WrongWindow;
    }
    const FailedTier = struct {
        depth: usize,
        candidates: []CaptureRecord,
        matches: [token_count]usize,
        selected: [token_count]usize,
    };
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const temp = scratch.allocator();
    var failed_tiers: [7]FailedTier = undefined;
    var failed_len: usize = 0;
    defer {
        for (failed_tiers[0..failed_len]) |tier| {
            for (tier.candidates) |*candidate| candidate.element.deinit();
        }
    }
    for (0..7) |depth| {
        const element = current.get() orelse break;
        const at_doc_boundary = if (page) |doc|
            (element == doc or
                ((win.get(i32, "get_CachedControlType", element, .{}) catch 0) == sdk.UIA_DocumentControlTypeId and
                    try client.same(element, doc)))
        else blk: {
            if (depth > 0 and !try window.belongs(element)) break;
            break :blk false;
        };
        var iter = try uia.ElementArrayIter.init(element, sdk.TreeScope_Descendants, condition, cache);
        defer iter.deinit();
        var candidates: std.ArrayList(CaptureRecord) = .empty;
        errdefer for (candidates.items) |*candidate| candidate.element.deinit();
        var matches: [token_count]usize = [_]usize{0} ** token_count;
        var selected: [token_count]usize = [_]usize{0} ** token_count;
        var tokens: [token_count]Token = undefined;
        var duplicates: [token_count]usize = undefined;
        while (try iter.next()) |owned_row| {
            var row_ptr = owned_row;
            defer row_ptr.deinit();
            const row = row_ptr.get().?;
            const enabled = win.get(sdk.BOOL, "get_CachedIsEnabled", row, .{}) catch |err| if (win.isTransientElementError(err)) 0 else return err;
            if (enabled == 0) continue;
            const offscreen = win.get(sdk.BOOL, "get_CachedIsOffscreen", row, .{}) catch |err| if (win.isTransientElementError(err)) 1 else return err;
            if (offscreen != 0) continue;
            const token = record(temp, row) catch |err| if (win.isTransientElementError(err)) continue else return err;
            const index = candidates.items.len;
            try candidates.ensureUnusedCapacity(temp, 1);
            candidates.appendAssumeCapacity(.{ .token = token, .element = win.ComPtr(win.Element).initRetained(row) });
            for (0..token_count) |n| {
                if (!aliasMatches(token, n)) continue;
                matches[n] += 1;
                if (matches[n] == 1) {
                    tokens[n] = token;
                    selected[n] = index;
                }
                if (matches[n] == 2) duplicates[n] = index;
            }
        }
        for (0..token_count) |n| {
            if (matches[n] != 2) continue;
            const button_index = (try matchingButton(client, candidates.items, selected[n], duplicates[n], n)) orelse continue;
            matches[n] = 1;
            selected[n] = button_index;
            tokens[n] = candidates.items[button_index].token;
        }
        if (std.mem.allEqual(usize, &matches, 1) and validTokens(tokens)) {
            defer for (candidates.items) |*candidate| candidate.element.deinit();
            var owned: [token_count]Token = undefined;
            var copied: usize = 0;
            errdefer for (owned[0..copied]) |token| freeToken(allocator, token);
            for (tokens, &owned) |token, *slot| {
                slot.* = try dupeToken(allocator, token);
                copied += 1;
            }
            return .{ .tokens = owned };
        }
        // Defer expensive bounding-rectangle queries and diagnostic formatting until all tiers fail.
        failed_tiers[failed_len] = .{
            .depth = depth,
            .candidates = candidates.items,
            .matches = matches,
            .selected = selected,
        };
        failed_len += 1;
        candidates = .empty;
        if (at_doc_boundary) break;
        current.reset(try win.objectOrNull(win.Element, "GetParentElementBuildCache", client.control.get().?, .{ element, nav_cache }));
    }
    var diagnostics: std.ArrayList(u8) = .empty;
    defer diagnostics.deinit(allocator);
    for (failed_tiers[0..failed_len]) |tier| {
        if (diagnostics.items.len >= 5000) break;
        if (tier.depth != 0) try diagnostics.appendSlice(allocator, " / ");
        try diagnostics.print(allocator, "階層{d}: ", .{tier.depth});
        try captureDetail(allocator, tier.candidates, tier.matches, tier.selected, &diagnostics);
    }
    if (diagnostics.items.len <= 5000) return .{ .detail = try diagnostics.toOwnedSlice(allocator) };
    var limit: std.ArrayList(u8) = .empty;
    defer limit.deinit(allocator);
    try appendLimited(&limit, allocator, diagnostics.items, 5000);
    return .{ .detail = try limit.toOwnedSlice(allocator) };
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

test "a bad registration cannot replace live selectors and aliases cover all five kinds" {
    const json =
        \\{"version":1,"profiles":[{"browser":"brave","tokens":[{"name":"ハート","id":"","class":"btn","type":50000},{"name":"😀","id":"","class":"btn","type":50000},{"name":"お祝い","id":"","class":"btn","type":50000},{"name":"😯","id":"","class":"btn","type":50000},{"name":"100 points","id":"","class":"btn","type":50000}]}]}
    ;
    var registry: Registry = .{ .allocator = std.testing.allocator };
    defer registry.deinit();
    try registry.configure(json);
    try std.testing.expectError(error.InvalidRegistrationSnapshot, registry.configure("{\"version\":2,\"profiles\":[]}"));
    try std.testing.expectError(error.InvalidRegistrationSnapshot, registry.configure("{\"Version\":1,\"version\":1,\"profiles\":[]}"));
    try std.testing.expectError(error.InvalidRegistrationSnapshot, registry.configure("{\"version\":1,\"profiles\":[],\"bad\":\"a\\u0000b\"}"));
    const saved = registry.registration("brave").?;
    for (saved.tokens, 0..) |token, kind| try std.testing.expect(aliasMatches(token, kind));
    try std.testing.expect(registry.registration("Brave") == null);
}

test "registration requires a JSON integer control type and preserves empty class names" {
    const allocator = std.testing.allocator;
    const registration =
        \\{"version":1,"profiles":[{"browser":"firefox","tokens":[
        \\{"name":"Heart","id":"","class":"","type":50000,"extension":{"keep":true}},
        \\{"name":"Smile","id":"","class":"","type":50000},
        \\{"name":"Party","id":"","class":"","type":50000},
        \\{"name":"Surprise","id":"","class":"","type":50000},
        \\{"name":"100 points","id":"","class":"","type":50000}]}]}
    ;
    var registry: Registry = .{ .allocator = allocator };
    defer registry.deinit();
    try registry.configure(registration);

    const changed = try std.mem.replaceOwned(u8, allocator, registration, "Heart", "Rejected");
    defer allocator.free(changed);
    for ([_][]const u8{ "\"50000\"", "50000.0", "5e4", "true", "null", "2147483648" }) |invalid_type| {
        const payload = try std.mem.replaceOwned(u8, allocator, changed, "50000", invalid_type);
        defer allocator.free(payload);
        try std.testing.expectError(error.InvalidRegistrationEntry, registry.configure(payload));
        const token = registry.registration("firefox").?.tokens[0];
        try std.testing.expectEqualStrings("Heart", token.name);
        try std.testing.expectEqualStrings("", token.class);
        try std.testing.expectEqual(@as(i32, 50000), token.type);
    }
}
