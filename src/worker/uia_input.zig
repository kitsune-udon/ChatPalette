//! Level-2 Worker UIA input inspection and focused-input verification.
const std = @import("std");
const domain = @import("domain");
const youtube = domain.youtube;
const uia_doc = @import("uia_document.zig");
const win = @import("windows.zig");
const sdk = win.sdk;
const flag = win.flag;
const string = win.string;

const Window = uia_doc.Window;
const AncestorWalker = uia_doc.AncestorWalker;
const RequestObservation = uia_doc.RequestObservation;

pub const InspectedInput = struct {
    kind: ?youtube.InputKind = null,
    document: win.ComPtr(win.Element) = .{},

    pub fn deinit(self: *InspectedInput) void {
        self.document.deinit();
    }
};

pub const FocusedInput = struct {
    kind: youtube.InputKind,
    element: win.ComPtr(win.Element),
    document: win.ComPtr(win.Element) = .{},

    pub fn deinit(self: *FocusedInput) void {
        self.element.deinit();
        self.document.deinit();
    }
};

pub const FocusedInputResult = union(enum) {
    wrong_input,
    document_changed,
    matched: FocusedInput,
};

/// Resolves input classification for an element whose `hints`, `id`, and editability
/// have already been checked, avoiding duplicate BSTR and ValuePattern COM round-trips.
pub fn resolveInputAncestry(
    client: anytype,
    field: *win.Element,
    window: *Window,
    allocator: std.mem.Allocator,
    hints: youtube.CandidateHints,
    id: []const u8,
    want_document: bool,
    in_bound_page: bool,
) !InspectedInput {
    const target_hwnd: sdk.UIA_HWND = @ptrFromInt(window.hwnd);
    if (!hints.chat and !hints.comment) {
        const kind = hints.resolve(false, false) orelse return .{};
        if (want_document) {
            return switch (try uia_doc.documentOfDetailed(client, window, field)) {
                .document => |doc| .{ .kind = kind, .document = doc },
                .outside_window, .in_window_no_document => .{},
            };
        }
        if (in_bound_page) return .{ .kind = kind };
        if (!try window.belongs(field)) return .{};
        const cache = try client.documentCache();
        const walker = window.document_walker.get() orelse client.raw.get().?;
        const max_depth: usize = if (window.document_walker.get() != null) 24 else uia_doc.max_dom_ancestor_depth;
        var walk = AncestorWalker.init(walker, cache, field, max_depth);
        defer walk.deinit();
        while (walk.node() != null) {
            if (try walk.controlType() == uia_doc.document_control_type) return .{ .kind = kind };
            if (try walk.nativeHandle() == target_hwnd) break;
            try walk.advance();
        }
        return .{};
    }

    const cache = try client.ancestorCache();
    var walk = AncestorWalker.init(client.raw.get().?, cache, field, uia_doc.max_dom_ancestor_depth);
    defer walk.deinit();
    var chat = false;
    var comment = false;
    var resolved_kind: ?youtube.InputKind = null;
    var kind_rejected = false;
    var outer_doc: win.ComPtr(win.Element) = .{};
    defer outer_doc.deinit();
    while (walk.node()) |node| {
        if (resolved_kind == null and !kind_rejected and ((hints.chat and !chat) or (hints.comment and !comment))) {
            const node_id = if (walk.depth == 0) id else walk.automationId(allocator) catch |err| switch (err) {
                error.InvalidElementText => "",
                else => return err,
            };
            if (hints.chat and !chat) chat = youtube.chatAncestor(node_id);
            if (hints.comment and !comment) comment = youtube.commentAncestor(node_id);
            if ((hints.chat and !chat) or (hints.comment and !comment)) {
                const class = walk.className(allocator) catch |err| switch (err) {
                    error.InvalidElementText => "",
                    else => return err,
                };
                if (hints.chat and !chat) chat = youtube.chatAncestor(class);
                if (hints.comment and !comment) comment = youtube.commentAncestor(class);
            }
        }
        if (try walk.controlType() == uia_doc.document_control_type) {
            if (resolved_kind == null and !kind_rejected) {
                if (hints.resolve(chat, comment)) |found_kind| {
                    resolved_kind = found_kind;
                    if (!want_document) {
                        if (!in_bound_page and !try window.belongs(field)) return .{};
                        return .{ .kind = resolved_kind };
                    }
                } else {
                    if (!want_document) return .{};
                    kind_rejected = true;
                }
                if (window.document_walker.get()) |doc_walker| {
                    walk.walker = doc_walker;
                    walk.cache = try client.documentCache();
                } else {
                    walk.cache = try client.documentCache();
                }
            }
            outer_doc.resetRetained(node);
        }
        if (try walk.nativeHandle() == target_hwnd) {
            if (outer_doc.get() == null) return .{};
            return .{ .kind = resolved_kind, .document = outer_doc.move() };
        }
        if (resolved_kind == null and !kind_rejected and (!hints.chat or chat) and (!hints.comment or comment)) {
            if (!want_document and in_bound_page) {
                return .{ .kind = hints.resolve(chat, comment) };
            }
            if (window.document_walker.get()) |doc_walker| {
                walk.walker = doc_walker;
                walk.cache = try client.documentCache();
            }
        }
        try walk.advance();
    }
    return .{};
}

pub fn inspectInput(client: anytype, field: *win.Element, window: *Window, want_document: bool, in_bound_page: bool) !InspectedInput {
    var stack = std.heap.stackFallback(4096, std.heap.c_allocator);
    var arena = std.heap.ArenaAllocator.init(stack.get());
    defer arena.deinit();
    const allocator = arena.allocator();
    if (!try flag("get_CachedIsEnabled", field) or try flag("get_CachedIsOffscreen", field)) return .{};
    const id = string(allocator, "get_CachedAutomationId", field) catch |err| switch (err) {
        error.InvalidElementText => return .{},
        else => return err,
    };
    const name = string(allocator, "get_CachedName", field) catch |err| switch (err) {
        error.InvalidElementText => return .{},
        else => return err,
    };
    const hints = youtube.inspectCandidate(id, name);
    if (!hints.possible) return .{};
    if (!hints.chat and !hints.comment and hints.resolve(false, false) == null) return .{};
    if (!try win.editableCached(field)) return .{};
    return resolveInputAncestry(client, field, window, allocator, hints, id, want_document, in_bound_page);
}

pub fn stillFocused(client: anytype, original: *win.Element) !bool {
    var latest_ptr = try client.stillFocusedBuildCache();
    defer latest_ptr.deinit();
    const latest = latest_ptr.get() orelse return false;
    if (!try client.same(original, latest)) return false;
    return try flag("get_CachedHasKeyboardFocus", latest) and
        try flag("get_CachedIsEnabled", latest) and
        !try flag("get_CachedIsOffscreen", latest) and
        try win.editableCached(latest);
}

const DocumentMatch = enum { matched, missing, changed };

fn matchExpectedDocument(
    client: anytype,
    window: *Window,
    element: *win.Element,
    known_doc: ?*win.Element,
    expected_doc: *win.Element,
) !DocumentMatch {
    if (known_doc) |current_doc| {
        return if (expected_doc == current_doc or try client.same(expected_doc, current_doc)) .matched else .changed;
    }
    var current_doc = try uia_doc.documentOfWithCache(client, window, element);
    defer current_doc.deinit();
    const doc = current_doc.get() orelse return .missing;
    return if (expected_doc == doc or try client.same(expected_doc, doc)) .matched else .changed;
}

fn resolveElementDocumentCached(
    client: anytype,
    window: *Window,
    element: *win.Element,
    known_doc: ?*win.Element,
    obs: ?*RequestObservation,
) !win.ComPtr(win.Element) {
    if (known_doc) |kd| return win.ComPtr(win.Element).initRetained(kd);
    switch (try uia_doc.documentOfDetailed(client, window, element)) {
        .document => |owned_doc| {
            if (obs) |cache| {
                if (owned_doc.get()) |doc_el| cache.recordFocusedDocument(doc_el);
            }
            return owned_doc;
        },
        .in_window_no_document => {
            if (obs) |cache| cache.focused_doc_state = .no_document;
            return .{};
        },
        .outside_window => {
            if (obs) |cache| cache.focused_doc_state = .outside_window;
            return .{};
        },
    }
}

pub fn focusedInputObserved(
    client: anytype,
    window: *Window,
    expected: ?*win.Element,
    cached_chat: ?*win.Element,
    expected_document: ?*win.Element,
    obs: ?*RequestObservation,
) !FocusedInputResult {
    var element = try uia_doc.observeFocused(client, obs);
    defer element.deinit();
    const el = element.get() orelse return .wrong_input;
    if (!try flag("get_CachedHasKeyboardFocus", el)) return .wrong_input;
    var known_doc: ?*win.Element = null;
    if (obs) |cache| {
        switch (cache.focused_doc_state) {
            .in_document => known_doc = cache.focused_document.get(),
            .no_document, .outside_window => return .wrong_input,
            .unknown => {},
        }
    }
    var matched_expected = false;
    if (expected) |exp| {
        if (!window.isForeground()) return .wrong_input;
        if (exp != el and !try client.same(exp, el)) {
            if (expected_document) |expected_doc| {
                if (try matchExpectedDocument(client, window, el, known_doc, expected_doc) == .changed)
                    return .document_changed;
            }
            return .wrong_input;
        }
        matched_expected = true;
    }
    if (cached_chat) |cached| {
        const same_as_cached = (matched_expected and expected.? == cached) or
            cached == el or
            try client.same(cached, el);
        if (same_as_cached and
            try flag("get_CachedIsEnabled", el) and
            !try flag("get_CachedIsOffscreen", el) and
            try win.editableCached(el))
        {
            if (expected_document) |expected_doc| {
                var resolved = try resolveElementDocumentCached(client, window, el, known_doc, obs);
                defer resolved.deinit();
                const doc = resolved.get() orelse return .wrong_input;
                const already_matched = obs != null and obs.?.matchesExpectedCached(expected_doc, doc);
                if (!already_matched and expected_doc != doc and !try client.same(expected_doc, doc)) return .document_changed;
                if (obs) |cache| cache.recordExpectedMatch(expected_doc, doc);
                return .{ .matched = .{ .kind = .chat, .element = element.move(), .document = resolved.move() } };
            }
            if (known_doc == null and !try window.belongs(el)) return .wrong_input;
            const resolved_doc = if (known_doc) |kd| win.ComPtr(win.Element).initRetained(kd) else win.ComPtr(win.Element){};
            return .{ .matched = .{ .kind = .chat, .element = element.move(), .document = resolved_doc } };
        }
    }
    const need_doc = expected_document != null and known_doc == null;
    var inspected = try inspectInput(client, el, window, need_doc, known_doc != null);
    defer inspected.deinit();
    if (known_doc == null) {
        if (inspected.document.get()) |doc_el| {
            known_doc = doc_el;
            if (obs) |cache| cache.recordFocusedDocument(doc_el);
        }
    }
    const kind = inspected.kind orelse {
        if (expected_document) |expected_doc| {
            const already_matched = obs != null and obs.?.matchesExpectedCached(expected_doc, known_doc);
            if (!already_matched and try matchExpectedDocument(client, window, el, known_doc, expected_doc) == .changed)
                return .document_changed;
        }
        return .wrong_input;
    };
    var resolved_doc: win.ComPtr(win.Element) = if (inspected.document.get() != null)
        inspected.document.move()
    else if (known_doc) |kd|
        win.ComPtr(win.Element).initRetained(kd)
    else
        .{};
    defer resolved_doc.deinit();
    if (expected_document) |expected_doc| {
        const doc = resolved_doc.get() orelse return .wrong_input;
        const already_matched = obs != null and obs.?.matchesExpectedCached(expected_doc, doc);
        if (!already_matched and expected_doc != doc and !try client.same(expected_doc, doc)) return .document_changed;
        if (obs) |cache| cache.recordExpectedMatch(expected_doc, doc);
    }
    return .{ .matched = .{ .kind = kind, .element = element.move(), .document = resolved_doc.move() } };
}

/// Thin wrapper over `focusedInputObserved` returning the focused chat element while keeping
/// `obs.focused_document` updated and enforcing `expected_document` uniformly.
pub fn tryObservedFocusedChat(
    client: anytype,
    window: *Window,
    cached_chat: ?*win.Element,
    expected_document: ?*win.Element,
    obs: *RequestObservation,
) !win.ComPtr(win.Element) {
    if (!window.isForeground()) return .{};
    return switch (try focusedInputObserved(client, window, null, cached_chat, expected_document, obs)) {
        .matched => |found| blk: {
            var owned = found;
            defer owned.deinit();
            break :blk if (owned.kind == .chat) owned.element.move() else .{};
        },
        .wrong_input, .document_changed => .{},
    };
}
