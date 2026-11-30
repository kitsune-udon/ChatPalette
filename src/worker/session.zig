//! Level-4 Worker session state: page/focus proof cache, reply payload, and shared context validation.
const std = @import("std");
const domain = @import("domain");
const spec_constants = @import("spec_constants");
const framing = @import("worker_frame");
const resolution = @import("resolve_deadline");
const input_channel = @import("input_channel");
const fixed_lru = @import("fixed_lru.zig");
const uia = @import("uia.zig");
const win = @import("windows.zig");

const eq = std.mem.eql;

pub const chat_cache_slots: usize = spec_constants.chat_cache_slots;

pub const Reply = struct {
    state: framing.State = .unavailable,
    video: ?uia.Video = null,
    author: []const u8 = "",
    channel: []const u8 = "",
    detail: []const u8 = "",
    page: ?[32]u8 = null,
};

pub const FocusProof = struct {
    hwnd: usize,
    element: win.ComPtr(win.Element),
    token: [32]u8,
    video: uia.Video,

    pub fn deinit(self: *FocusProof) void {
        self.element.deinit();
    }
};

pub const PageProof = struct {
    hwnd: usize,
    element: win.ComPtr(win.Element),
    token: [32]u8,
    video: uia.Video,

    pub fn deinit(self: *PageProof) void {
        self.element.deinit();
    }
};

pub const PreparedInput = struct {
    element: win.ComPtr(win.Element),
    page_token: [32]u8,
    kind: domain.youtube.InputKind,
    used_focus_proof: bool,

    pub fn deinit(self: *PreparedInput) void {
        self.element.deinit();
    }
};

pub const ChatCacheEntry = struct {
    hwnd: usize,
    page: ?[32]u8,
    video: uia.Video,
    element: win.ComPtr(win.Element),
};

pub const RequestContext = struct {
    mode: framing.Mode,
    req: framing.ParsedRequest,
    window: *uia.Window,
    video: uia.Video,
    binding: ?uia.DocumentLookup,
    existing: ?*const PageProof,
    page: ?*win.Element,
    page_token: ?[32]u8,
    proof: ?*const FocusProof,
    prepared_input: ?*const PreparedInput,
    committed_state: ?framing.State,
    permit: ?*const input_channel.Authorization = null,
    obs: *uia.RequestObservation,
    verified_chat: ?*win.ComPtr(win.Element) = null,
};

pub const PageSessionCache = struct {
    pub const EvictHook = struct {
        ctx: *anyopaque,
        onEvict: *const fn (*anyopaque, usize, [32]u8) void,
    };

    page_proofs: fixed_lru.FixedLru(PageProof, chat_cache_slots) = .{},
    chat_cache: fixed_lru.FixedLru(ChatCacheEntry, chat_cache_slots) = .{},
    evict_hook: ?EvictHook = null,

    fn deinitPageOnly(_: void, proof: *PageProof) void {
        proof.deinit();
    }

    fn deinitChat(_: void, entry: *ChatCacheEntry) void {
        entry.element.deinit();
    }

    fn evictPageWithChat(self: *PageSessionCache, proof: *PageProof) void {
        const evicted_hwnd = proof.hwnd;
        const evicted_token = proof.token;
        proof.deinit();
        self.evictChat(evicted_hwnd, evicted_token);
        if (self.evict_hook) |hook| hook.onEvict(hook.ctx, evicted_hwnd, evicted_token);
    }

    pub fn deinit(self: *PageSessionCache) void {
        self.page_proofs.clear({}, deinitPageOnly);
        self.chat_cache.clear({}, deinitChat);
    }

    /// Evicts the page proof matching `(hwnd, token)` and cascades cleanup to `chat_cache` and `evict_hook`.
    pub fn evictPage(self: *PageSessionCache, hwnd: usize, token: [32]u8) void {
        var i: usize = 0;
        while (i < self.page_proofs.len) {
            const proof = &self.page_proofs.items[i];
            if (proof.hwnd == hwnd and eq(u8, &proof.token, &token)) {
                self.page_proofs.removeAt(i, self, evictPageWithChat);
                return;
            }
            i += 1;
        }
    }

    pub fn pageProof(self: *PageSessionCache, hwnd: usize, token: []const u8) ?*const PageProof {
        const Ctx = struct {
            cache: *PageSessionCache,
            hwnd: usize,
            token: []const u8,
            fn visit(c: @This(), proof: *PageProof) fixed_lru.FixedLru(PageProof, chat_cache_slots).ScanAction {
                if (!win.isWindowAlive(proof.hwnd)) {
                    return if (proof.hwnd == c.hwnd and eq(u8, c.token, &proof.token)) .remove_and_stop else .remove;
                }
                if (proof.hwnd == c.hwnd and eq(u8, c.token, &proof.token)) return .hit;
                return .skip;
            }
            fn onRemove(c: @This(), proof: *PageProof) void {
                c.cache.evictPageWithChat(proof);
            }
        };
        return self.page_proofs.scanMru(Ctx{ .cache = self, .hwnd = hwnd, .token = token }, Ctx.visit, Ctx.onRemove);
    }

    /// Single MRU-first pass over `page_proofs`: returns an existing proof token for `(hwnd, doc, video)` (promoting it to MRU),
    /// evicts dead HWNDs and `ElementNotAvailable` closed-tab proofs, propagates fatal COM errors,
    /// and stops immediately after SPA-evicting a mismatched-video proof for the same `(hwnd, doc)`.
    pub fn resolveDocToken(self: *PageSessionCache, client: *uia.Client, hwnd: usize, doc: *win.Element, video: uia.Video) !?[32]u8 {
        var fatal_err: ?anyerror = null;
        const Ctx = struct {
            cache: *PageSessionCache,
            client: *uia.Client,
            hwnd: usize,
            doc: *win.Element,
            video: uia.Video,
            fatal: *?anyerror,
            fn visit(c: @This(), saved: *PageProof) fixed_lru.FixedLru(PageProof, chat_cache_slots).ScanAction {
                if (!win.isWindowAlive(saved.hwnd)) return .remove;
                if (saved.hwnd != c.hwnd) return .skip;
                const same = c.client.same(saved.element.get().?, c.doc) catch |err| {
                    if (err == error.ElementNotAvailable) return .remove;
                    if (win.isTransientElementError(err)) return .skip;
                    c.fatal.* = err;
                    return .stop;
                };
                if (!same) return .skip;
                if (eq(u8, &saved.video, &c.video)) return .hit;
                return .remove_and_stop;
            }
            fn onRemove(c: @This(), proof: *PageProof) void {
                c.cache.evictPageWithChat(proof);
            }
        };
        const hit = self.page_proofs.scanMru(
            Ctx{ .cache = self, .client = client, .hwnd = hwnd, .doc = doc, .video = video, .fatal = &fatal_err },
            Ctx.visit,
            Ctx.onRemove,
        );
        if (fatal_err) |err| return err;
        return if (hit) |found| found.token else null;
    }

    /// Inserts a fresh page proof for a document already verified absent by `resolveDocToken`,
    /// avoiding a redundant `CompareElements` pass and skipping guaranteed-miss bound-chat scans.
    pub fn insertPageProof(
        self: *PageSessionCache,
        client: *uia.Client,
        window: *uia.Window,
        doc: *win.Element,
        video: uia.Video,
        deadline: ?u64,
    ) ![32]u8 {
        if (deadline) |value| try resolution.check(value);
        var bytes: [16]u8 = undefined;
        std.crypto.random.bytes(&bytes);
        const token = std.fmt.bytesToHex(bytes, .lower);
        _ = self.page_proofs.push(.{
            .hwnd = window.hwnd,
            .element = win.ComPtr(win.Element).initRetained(doc),
            .token = token,
            .video = video,
        }, self, evictPageWithChat);
        self.promoteUnboundChatChecked(client, window, doc, video, token, false);
        return token;
    }

    pub fn promoteUnboundChat(
        self: *PageSessionCache,
        client: *uia.Client,
        window: *uia.Window,
        doc: *win.Element,
        video: uia.Video,
        token: [32]u8,
    ) void {
        self.promoteUnboundChatChecked(client, window, doc, video, token, true);
    }

    fn promoteUnboundChatChecked(
        self: *PageSessionCache,
        client: *uia.Client,
        window: *uia.Window,
        doc: *win.Element,
        video: uia.Video,
        token: [32]u8,
        check_existing_bound: bool,
    ) void {
        var has_bound: ?bool = null;
        var i: usize = 0;
        while (i < self.chat_cache.len) {
            const entry = &self.chat_cache.items[i];
            if (entry.hwnd == window.hwnd and entry.page == null and eq(u8, &entry.video, &video)) {
                const belongs = client.inDocumentCached(window, entry.element.get().?, doc) catch false;
                if (belongs) {
                    if (has_bound == null) {
                        has_bound = check_existing_bound and self.cachedChat(window.hwnd, token, video) != null;
                    }
                    if (has_bound.?) {
                        self.chat_cache.removeAt(i, {}, deinitChat);
                        continue;
                    }
                    entry.page = token;
                    _ = self.chat_cache.promote(i);
                    return;
                }
            }
            i += 1;
        }
    }

    pub fn cachedChat(self: *PageSessionCache, hwnd: usize, page: ?[32]u8, video: uia.Video) ?*win.Element {
        const Ctx = struct {
            hwnd: usize,
            page: ?[32]u8,
            video: uia.Video,
            fn visit(c: @This(), entry: *ChatCacheEntry) fixed_lru.FixedLru(ChatCacheEntry, chat_cache_slots).ScanAction {
                if (!win.isWindowAlive(entry.hwnd)) return .remove;
                if (entry.hwnd == c.hwnd and std.meta.eql(entry.page, c.page) and eq(u8, &entry.video, &c.video)) return .hit;
                return .skip;
            }
            fn onRemove(_: @This(), entry: *ChatCacheEntry) void {
                entry.element.deinit();
            }
        };
        const hit = self.chat_cache.scanMru(Ctx{ .hwnd = hwnd, .page = page, .video = video }, Ctx.visit, Ctx.onRemove) orelse return null;
        return hit.element.get();
    }

    pub fn storeChat(self: *PageSessionCache, hwnd: usize, page: ?[32]u8, video: uia.Video, element: *win.Element) void {
        const Ctx = struct {
            hwnd: usize,
            page: ?[32]u8,
            video: uia.Video,
            element: *win.Element,
            fn visit(c: @This(), entry: *ChatCacheEntry) fixed_lru.FixedLru(ChatCacheEntry, chat_cache_slots).ScanAction {
                if (!win.isWindowAlive(entry.hwnd)) return .remove;
                if (entry.hwnd == c.hwnd and std.meta.eql(entry.page, c.page)) {
                    entry.video = c.video;
                    entry.element.resetRetained(c.element);
                    return .hit;
                }
                return .skip;
            }
            fn onRemove(_: @This(), entry: *ChatCacheEntry) void {
                entry.element.deinit();
            }
        };
        if (self.chat_cache.scanMru(
            Ctx{ .hwnd = hwnd, .page = page, .video = video, .element = element },
            Ctx.visit,
            Ctx.onRemove,
        ) != null) return;
        _ = self.chat_cache.push(.{
            .hwnd = hwnd,
            .page = page,
            .video = video,
            .element = win.ComPtr(win.Element).initRetained(element),
        }, {}, deinitChat);
    }

    pub fn evictChat(self: *PageSessionCache, hwnd: usize, page: ?[32]u8) void {
        var i: usize = 0;
        while (i < self.chat_cache.len) {
            const entry = &self.chat_cache.items[i];
            if (entry.hwnd == hwnd and std.meta.eql(entry.page, page)) {
                self.chat_cache.removeAt(i, {}, deinitChat);
                continue;
            }
            i += 1;
        }
    }
};

pub fn sameVideo(client: *uia.Client, window: *uia.Window, video: uia.Video) !bool {
    const latest = try client.readVideo(window) orelse return false;
    return eq(u8, &latest, &video);
}

pub fn validContextObserved(client: *uia.Client, window: *uia.Window, video: uia.Video, obs: ?*uia.RequestObservation, reply: *Reply) !bool {
    if (!try sameVideo(client, window, video)) {
        reply.state = .changed;
        return false;
    }
    if (!try client.foregroundObserved(window, obs)) {
        reply.state = .wrong_window;
        return false;
    }
    return true;
}

pub fn activePageMatchesObserved(client: *uia.Client, window: *uia.Window, page: ?*win.Element, obs: ?*uia.RequestObservation, reply: *Reply) !bool {
    const doc = page orelse return true;
    return switch (try client.documentActiveStateObserved(window, doc, obs)) {
        .active => true,
        .wrong_window => blk: {
            reply.state = .wrong_window;
            break :blk false;
        },
        .changed => blk: {
            reply.state = .changed;
            break :blk false;
        },
    };
}

pub fn activePageMatches(client: *uia.Client, window: *uia.Window, page: ?*win.Element, reply: *Reply) !bool {
    return activePageMatchesObserved(client, window, page, null, reply);
}

pub fn validPageContextObserved(client: *uia.Client, window: *uia.Window, video: uia.Video, page: ?*win.Element, obs: ?*uia.RequestObservation, reply: *Reply) !bool {
    if (page == null) return validContextObserved(client, window, video, obs, reply);
    if (!try sameVideo(client, window, video)) {
        reply.state = .changed;
        return false;
    }
    return activePageMatchesObserved(client, window, page, obs, reply);
}

pub fn validPageContext(client: *uia.Client, window: *uia.Window, video: uia.Video, page: ?*win.Element, reply: *Reply) !bool {
    return validPageContextObserved(client, window, video, page, null, reply);
}

pub fn requireForeground(window: *const uia.Window, reply: *Reply) bool {
    // UI Automation can observe old focus while Windows changes the foreground during a COM call.
    if (window.isForeground()) return true;
    reply.state = .wrong_window;
    return false;
}
