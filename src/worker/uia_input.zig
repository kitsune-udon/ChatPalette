//! Level-4 Worker UIA input inspection and focused-input verification.
const std = @import("std");
const domain = @import("domain");
const youtube = domain.youtube;
const protocol = @import("protocol.zig");
const uia_core = @import("uia_core.zig");
const uia_chrome = @import("uia_chrome.zig");
const win = @import("windows.zig");
const sdk = win.sdk;
const flag = win.flag;
const string = win.string;

const UiaCore = uia_core.UiaCore;
const Window = uia_core.Window;
const AncestorWalker = uia_core.AncestorWalker;
const RequestObservation = uia_chrome.RequestObservation;

pub const InspectedInput = struct {
    kind: ?youtube.InputKind = null,
    host: win.ComPtr(win.Element) = .{},
    document: win.ComPtr(win.Element) = .{},

    pub fn deinit(self: *InspectedInput) void {
        self.host.deinit();
        self.document.deinit();
    }
};

pub const FocusedInput = struct {
    kind: youtube.InputKind,
    element: win.ComPtr(win.Element),

    pub fn deinit(self: *FocusedInput) void {
        self.element.deinit();
    }
};

pub const CachedInput = struct {
    element: *win.Element,
    kind: youtube.InputKind,
};

pub const FocusedInputResult = union(enum) {
    wrong_input,
    document_changed,
    matched: FocusedInput,
};

/// Resolves input classification for an element whose `hints`, `id`, and editability
/// have already been checked, avoiding duplicate BSTR and ValuePattern COM round-trips.
pub fn resolveInputAncestry(
    core: *UiaCore,
    field: *win.Element,
    window: *Window,
    allocator: std.mem.Allocator,
    hints: youtube.CandidateHints,
    id: []const u8,
    want_document: bool,
    in_bound_page: bool,
    exec: protocol.ExecutionToken,
) !InspectedInput {
    const target_hwnd: sdk.UIA_HWND = @ptrFromInt(window.hwnd);
    if (!hints.chat and !hints.comment) {
        const kind = hints.resolve(false, false) orelse return .{};
        if (want_document) {
            return switch (try uia_chrome.documentOfDetailed(core, window, field, exec)) {
                .document => |doc| .{ .kind = kind, .document = doc },
                .outside_window, .in_window_no_document => .{},
            };
        }
        if (in_bound_page) return .{ .kind = kind };
        if (!try window.belongs(field)) return .{};
        const cache = try core.cacheFor(.nav);
        const walker = window.document_walker.get() orelse core.raw.get().?;
        const max_depth: usize = if (window.document_walker.get() != null) 24 else uia_core.max_dom_ancestor_depth;
        var walk = AncestorWalker.init(walker, cache, field, max_depth, exec);
        defer walk.deinit();
        while (walk.node() != null) {
            if (try walk.controlType() == uia_core.document_control_type) return .{ .kind = kind };
            if (try walk.nativeHandle() == target_hwnd) break;
            try walk.advance();
        }
        return .{};
    }

    const cache = try core.cacheFor(.ancestor);
    var walk = AncestorWalker.init(core.raw.get().?, cache, field, uia_core.max_dom_ancestor_depth, exec);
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
        if (try walk.controlType() == uia_core.document_control_type) {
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
                try walk.switchToDocumentWalker(core, window, true);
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
            try walk.switchToDocumentWalker(core, window, false);
        }
        try walk.advance();
    }
    return .{};
}

pub const max_editable_host_ascent: usize = 4;

fn inspectMatchedElement(
    core: *UiaCore,
    element: *win.Element,
    window: *Window,
    allocator: std.mem.Allocator,
    hints: youtube.CandidateHints,
    id: []const u8,
    want_document: bool,
    in_bound_page: bool,
    exec: protocol.ExecutionToken,
) !InspectedInput {
    if (!hints.possible) return .{};
    if (!hints.chat and !hints.comment and hints.resolve(false, false) == null) return .{};
    if (!try win.editableCached(element)) return .{};
    var inspected = try resolveInputAncestry(core, element, window, allocator, hints, id, want_document, in_bound_page, exec);
    if (inspected.kind != null) inspected.host = win.ComPtr(win.Element).initRetained(element);
    return inspected;
}

const CandidateProbe = union(enum) {
    none,
    rejected,
    matched: struct {
        hints: youtube.CandidateHints,
        id: []const u8,
    },
};

fn probeCandidateHost(el: *win.Element, allocator: std.mem.Allocator) !CandidateProbe {
    const id = string(allocator, "get_CachedAutomationId", el) catch |err| switch (err) {
        error.InvalidElementText => return .rejected,
        else => return err,
    };
    const name = string(allocator, "get_CachedName", el) catch |err| switch (err) {
        error.InvalidElementText => return .rejected,
        else => return err,
    };
    if (youtube.rejectField(id, name)) return .rejected;
    const hints = youtube.inspectCandidate(id, name);
    if (hints.possible and (hints.chat or hints.comment or hints.resolve(false, false) != null)) {
        if (!try win.isEnabledOnscreenCached(el)) return .rejected;
        return .{ .matched = .{ .hints = hints, .id = id } };
    }
    return .none;
}

pub fn stillFocused(core: *UiaCore, window: *const Window, original: *win.Element, exec: protocol.ExecutionToken) !bool {
    var latest_ptr = try core.focusedBuildCache(.focus_edit);
    defer latest_ptr.deinit();
    const latest = latest_ptr.get() orelse return false;
    if (!try flag("get_CachedHasKeyboardFocus", latest)) {
        return false;
    }
    var walk = try AncestorWalker.initHostBounded(core, window, .focus_edit, latest, max_editable_host_ascent, exec);
    defer walk.deinit();
    while (walk.node()) |el| {
        switch (try core.sameOrStale(original, el)) {
            .equal => return try win.isEnabledOnscreenCached(el) and try win.editableCached(el),
            .stale => return false,
            .not_equal => {},
        }
        try walk.advance();
    }
    return false;
}

fn isExpectedDocChanged(
    core: *UiaCore,
    window: *Window,
    element: *win.Element,
    known_doc: ?*win.Element,
    expected_doc: *win.Element,
    obs: ?*RequestObservation,
    exec: protocol.ExecutionToken,
) !bool {
    if (obs) |cache| if (cache.matchesExpectedCached(expected_doc, known_doc)) return false;
    if (known_doc) |current_doc| {
        return try core.sameOrStale(expected_doc, current_doc) != .equal;
    }
    var current_doc = try uia_chrome.documentOfWithCache(core, window, element, exec);
    defer current_doc.deinit();
    const doc = current_doc.get() orelse return false;
    return try core.sameOrStale(expected_doc, doc) != .equal;
}

fn resolveElementDocumentCached(
    core: *UiaCore,
    window: *Window,
    element: *win.Element,
    known_doc: ?*win.Element,
    obs: ?*RequestObservation,
    exec: protocol.ExecutionToken,
) !win.ComPtr(win.Element) {
    if (known_doc) |kd| return win.ComPtr(win.Element).initRetained(kd);
    switch (try uia_chrome.documentOfDetailed(core, window, element, exec)) {
        .document => |owned_doc| {
            if (obs) |cache| {
                if (owned_doc.get()) |doc_el| cache.setFocusedDoc(.{ .in_document = win.ComPtr(win.Element).initRetained(doc_el) });
            }
            return owned_doc;
        },
        .in_window_no_document => {
            if (obs) |cache| cache.setFocusedDoc(.no_document);
            return .{};
        },
        .outside_window => {
            if (obs) |cache| cache.setFocusedDoc(.outside_window);
            return .{};
        },
    }
}

fn completeCachedMatch(
    core: *UiaCore,
    window: *Window,
    host_el: *win.Element,
    kind: youtube.InputKind,
    expected_document: ?*win.Element,
    known_doc: ?*win.Element,
    obs: ?*RequestObservation,
    exec: protocol.ExecutionToken,
) !FocusedInputResult {
    if (expected_document) |expected_doc| {
        var resolved = try resolveElementDocumentCached(core, window, host_el, known_doc, obs, exec);
        defer resolved.deinit();
        const doc = resolved.get() orelse return .wrong_input;
        const already_matched = obs != null and obs.?.matchesExpectedCached(expected_doc, doc);
        if (!already_matched and try core.sameOrStale(expected_doc, doc) != .equal) return .document_changed;
        if (obs) |cache| cache.recordExpectedMatch(expected_doc, doc);
        return .{ .matched = .{
            .kind = kind,
            .element = win.ComPtr(win.Element).initRetained(host_el),
        } };
    }
    if (known_doc == null and !try window.belongs(host_el)) return .wrong_input;
    return .{ .matched = .{
        .kind = kind,
        .element = win.ComPtr(win.Element).initRetained(host_el),
    } };
}

pub fn focusedInputObserved(
    core: *UiaCore,
    window: *Window,
    expected: ?*win.Element,
    cached_input: ?CachedInput,
    expected_document: ?*win.Element,
    obs: ?*RequestObservation,
    exec: protocol.ExecutionToken,
    backing_allocator: std.mem.Allocator,
    stale_cache_evicted: ?*bool,
) !FocusedInputResult {
    var element = try uia_chrome.observeFocusedInput(core, obs);
    defer element.deinit();
    const el = element.get() orelse return .wrong_input;
    if (!try flag("get_CachedHasKeyboardFocus", el)) return .wrong_input;
    var known_doc: ?*win.Element = null;
    if (obs) |cache| {
        switch (cache.focusedDocState()) {
            .in_document => known_doc = cache.focusedDocument(),
            .no_document, .outside_window => return .wrong_input,
            .unknown => {},
        }
    }
    if (expected != null and !window.isForeground()) return .wrong_input;

    var stack = std.heap.stackFallback(4096, backing_allocator);
    var arena = std.heap.ArenaAllocator.init(stack.get());
    defer arena.deinit();
    const allocator = arena.allocator();

    // Single `.input`-cached host ascent checks `expected`, `cached_input` fast-path, and
    // candidate host matching in one pass so a cache miss never repeats parent COM calls.
    var matched_expected_el: win.ComPtr(win.Element) = .{};
    defer matched_expected_el.deinit();
    var expected_stale = false;
    var live_cached = cached_input;
    var candidate_host: win.ComPtr(win.Element) = .{};
    defer candidate_host.deinit();
    var candidate_hints: youtube.CandidateHints = undefined;
    var candidate_id: []const u8 = "";
    var candidate_decided = false;

    var walk = try AncestorWalker.initHostBounded(core, window, .input, el, max_editable_host_ascent, exec);
    defer walk.deinit();
    while (walk.node()) |node| {
        if (expected) |exp| {
            if (matched_expected_el.get() == null and !expected_stale) {
                switch (try core.sameOrStale(exp, node)) {
                    .equal => matched_expected_el.resetRetained(node),
                    .stale => expected_stale = true,
                    .not_equal => {},
                }
            }
        }
        if (live_cached) |cached| {
            if (expected == null or matched_expected_el.get() == node) {
                const cached_res: uia_core.SameResult = if (matched_expected_el.get() != null and expected.? == cached.element)
                    .equal
                else
                    try core.sameOrStale(cached.element, node);
                if (cached_res == .stale) {
                    if (stale_cache_evicted) |evicted| evicted.* = true;
                    live_cached = null;
                } else if (cached_res == .equal and
                    try win.isEnabledOnscreenCached(node) and
                    try win.editableCached(node))
                {
                    return completeCachedMatch(core, window, node, cached.kind, expected_document, known_doc, obs, exec);
                }
            }
        }
        if (!candidate_decided) {
            switch (try probeCandidateHost(node, allocator)) {
                // Fail closed immediately on rejected fields (search/address bar) without continuing
                // ancestor ascent or matching an enclosing cached host.
                .rejected => return .wrong_input,
                .matched => |m| {
                    candidate_host.resetRetained(node);
                    candidate_hints = m.hints;
                    candidate_id = m.id;
                    candidate_decided = true;
                },
                .none => {},
            }
        }
        const expected_done = expected == null or matched_expected_el.get() != null or expected_stale;
        const cache_done = live_cached == null or
            (expected == null and candidate_host.get() != null) or
            (expected != null and matched_expected_el.get() != null);
        if (candidate_decided and expected_done and cache_done) break;
        try walk.advance();
    }

    // Falling through to DOM ancestry inspection incurs cross-process COM round-trips,
    // so mark the cached focus sample stale for side-effect commit reconfirmation.
    if (obs) |cache| cache.markFocusStaleForCommit();
    const need_doc = expected_document != null and known_doc == null;
    var inspected: InspectedInput = if (candidate_host.get()) |host|
        try inspectMatchedElement(core, host, window, allocator, candidate_hints, candidate_id, need_doc, known_doc != null, exec)
    else
        .{};
    defer inspected.deinit();
    if (known_doc == null) {
        if (inspected.document.get()) |doc_el| {
            known_doc = doc_el;
            if (obs) |cache| cache.setFocusedDoc(.{ .in_document = win.ComPtr(win.Element).initRetained(doc_el) });
        }
    }
    const kind = inspected.kind orelse {
        if (expected_document) |expected_doc| {
            if (try isExpectedDocChanged(core, window, el, known_doc, expected_doc, obs, exec)) return .document_changed;
        }
        return .wrong_input;
    };
    const host_el = inspected.host.get() orelse el;
    if (expected != null) {
        const exp_ok = matched_expected_el.get() == host_el;
        if (!exp_ok) {
            if (expected_document) |expected_doc| {
                const doc_probe = inspected.document.get() orelse known_doc;
                if (try isExpectedDocChanged(core, window, el, doc_probe, expected_doc, null, exec)) return .document_changed;
            }
            return .wrong_input;
        }
    }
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
        if (!already_matched and try core.sameOrStale(expected_doc, doc) != .equal) return .document_changed;
        if (obs) |cache| cache.recordExpectedMatch(expected_doc, doc);
    }
    var normalized_host = if (inspected.host.get() != null) inspected.host.move() else element.move();
    return .{ .matched = .{ .kind = kind, .element = normalized_host.move() } };
}
