//! Worker session state: 4-slot fixed-array `PageSession` cache (page proof + chat/comment inputs
//! + reaction button group), focus proof, reply payload, and shared context validation.
const std = @import("std");
const builtin = @import("builtin");
const domain = @import("domain");
const protocol = @import("protocol.zig");
const uia_core = @import("uia_core.zig");
const uia_chrome = @import("uia_chrome.zig");
const uia_input = @import("uia_input.zig");
const win = @import("windows.zig");

const eq = std.mem.eql;

pub const page_session_slots: usize = 4;
pub const ReactionGroup = [domain.reaction.token_count]win.ComPtr(win.Element);

pub fn cloneReactionGroup(group: *const ReactionGroup) ReactionGroup {
    var out: ReactionGroup = undefined;
    for (group, 0..) |slot, i| out[i] = slot.clone();
    return out;
}

pub fn deinitReactionGroup(group: *ReactionGroup) void {
    for (group) |*element| element.deinit();
}

pub const Reply = protocol.Reply;

pub const FocusProof = struct {
    hwnd: usize,
    window_pid: u32 = 0,
    element: win.ComPtr(win.Element),
    token: [32]u8,
    video: uia_core.Video,
    page_token: ?[32]u8 = null,

    pub fn deinit(self: *FocusProof) void {
        self.element.deinit();
    }
};

pub const ReactionGroupSlot = struct {
    browser_len: u8 = 0,
    browser_buf: [64]u8 = undefined,
    group: ReactionGroup = @splat(.{}),

    pub fn isSet(self: *const ReactionGroupSlot) bool {
        return self.browser_len != 0 and self.group[0].get() != null;
    }

    pub fn browser(self: *const ReactionGroupSlot) []const u8 {
        return self.browser_buf[0..self.browser_len];
    }

    pub fn set(self: *ReactionGroupSlot, browser_name: []const u8, next: ReactionGroup) void {
        self.clear();
        self.browser_len = @intCast(@min(browser_name.len, self.browser_buf.len));
        @memcpy(self.browser_buf[0..self.browser_len], browser_name[0..self.browser_len]);
        self.group = next;
    }

    pub fn clear(self: *ReactionGroupSlot) void {
        deinitReactionGroup(&self.group);
        self.browser_len = 0;
    }
};

pub const PageSession = struct {
    hwnd: usize,
    window_pid: u32 = 0,
    element: win.ComPtr(win.Element),
    token: [32]u8,
    video: uia_core.Video,
    chat_input: win.ComPtr(win.Element) = .{},
    comment_input: win.ComPtr(win.Element) = .{},
    reactions: ReactionGroupSlot = .{},

    pub fn deinit(self: *PageSession) void {
        self.reactions.clear();
        self.comment_input.deinit();
        self.chat_input.deinit();
        self.element.deinit();
    }
};

/// Flat page binding state passed through `RequestContext` without intermediate union conversions.
pub const BoundPage = struct {
    document: ?*win.Element = null,
    token: ?[32]u8 = null,
    token_resolved: bool = false,
    lookup: ?uia_chrome.DocumentLookup = null,
    polled: bool = false,
    saved_video: ?uia_core.Video = null,
};

pub const VerifiedInput = struct {
    element: win.ComPtr(win.Element) = .{},
    kind: domain.youtube.InputKind = .chat,
    stored: bool = false,

    pub fn set(self: *VerifiedInput, element: *win.Element, kind: domain.youtube.InputKind, already_stored: bool) void {
        self.element.resetRetained(element);
        self.kind = kind;
        self.stored = already_stored;
    }

    pub fn deinit(self: *VerifiedInput) void {
        self.element.deinit();
        self.stored = false;
    }
};

pub const RequestContext = struct {
    window: *uia_core.Window,
    video: uia_core.Video,
    page: BoundPage = .{},
    fg_loss_state: protocol.State = .wrong_window,
    exec: protocol.ExecutionToken = .{},
    obs: *uia_chrome.RequestObservation,
    scratch: std.mem.Allocator = std.heap.c_allocator,

    pub const RecheckOptions = struct {
        video: bool = false,
        page: bool = false,
        foreground: bool = false,
        fresh: bool = false,
        fg_loss_state: ?protocol.State = null,
    };

    fn checkExec(self: RequestContext, reply: *Reply) bool {
        if (self.exec.isCancelled()) {
            reply.state = .cancelled;
            reply.clearPayload();
            return false;
        }
        if (self.exec.isTimedOut()) {
            reply.state = .changed;
            return false;
        }
        return true;
    }

    pub fn recheck(self: RequestContext, core: *uia_core.UiaCore, opts: RecheckOptions, reply: *Reply) !bool {
        if (!self.checkExec(reply)) return false;
        const page_obs: ?*uia_chrome.RequestObservation = if (opts.fresh) null else self.obs;
        const fg_loss = opts.fg_loss_state orelse self.fg_loss_state;
        if (opts.video) {
            if (opts.fresh) self.obs.clearVideo();
            if (!try sameVideoObserved(core, self.window, self.video, self.obs, self.scratch)) {
                reply.state = .changed;
                return false;
            }
        }
        if (opts.page) {
            if (self.page.document) |doc| {
                switch (try uia_chrome.documentActiveStateObserved(core, self.window, doc, page_obs)) {
                    .active => {},
                    .wrong_window => {
                        reply.state = fg_loss;
                        return false;
                    },
                    .changed => {
                        reply.state = .changed;
                        return false;
                    },
                }
            } else if (opts.video) {
                if (!try uia_chrome.foregroundObserved(core, self.window, page_obs)) {
                    reply.state = fg_loss;
                    return false;
                }
            }
        }
        if (opts.foreground and !self.window.isForeground()) {
            reply.state = fg_loss;
            return false;
        }
        return self.checkExec(reply);
    }
};

/// Simple 4-slot address-stable fixed-array cache for per-page sessions,
/// owning the active `FocusProof` directly so evictions never need external focus-slot plumbing.
pub const PageSessionCache = struct {
    const Lru = uia_core.FixedLru(PageSession, page_session_slots);

    lru: Lru = .{},
    focus: ?FocusProof = null,

    fn isWindowAndPidAlive(hwnd: usize, window_pid: u32) bool {
        const alive = if (builtin.is_test) hwnd != 0 else win.isWindowAlive(hwnd);
        if (!alive) return false;
        if (!builtin.is_test and window_pid == 0) return false;
        if (window_pid != 0) {
            const live_pid = win.windowProcessId(hwnd);
            if (live_pid == 0 or live_pid != window_pid) return false;
        }
        return true;
    }

    fn isSessionAlive(page: *const PageSession) bool {
        return isWindowAndPidAlive(page.hwnd, page.window_pid);
    }

    pub fn setFocus(self: *PageSessionCache, next: FocusProof) void {
        self.clearFocus();
        self.focus = next;
    }

    pub fn clearFocus(self: *PageSessionCache) void {
        if (self.focus) |*saved| {
            saved.deinit();
            self.focus = null;
        }
    }

    pub fn consumeFocus(self: *PageSessionCache, preserve: bool, hwnd: usize) ?FocusProof {
        if (preserve) {
            if (self.focus) |saved| {
                if (saved.hwnd != hwnd) {
                    self.focus = null;
                    return saved;
                }
            }
            return null;
        }
        const saved = self.focus;
        self.focus = null;
        return saved;
    }

    pub fn clearFocusIfVideoDiffers(self: *PageSessionCache, video: uia_core.Video) void {
        if (self.focus) |saved| {
            if (!eq(u8, &saved.video, &video)) self.clearFocus();
        }
    }

    pub fn bindFocusPageToken(self: *PageSessionCache, hwnd: usize, tok: [32]u8) void {
        if (self.focus) |*saved| {
            if (saved.hwnd == hwnd and saved.page_token == null) {
                saved.page_token = tok;
            }
        }
    }

    pub fn clearFocusIfUnbound(self: *PageSessionCache, hwnd: usize) void {
        if (self.focus) |saved| {
            if (saved.hwnd == hwnd and saved.page_token == null) self.clearFocus();
        }
    }

    fn clearMatchingFocus(self: *PageSessionCache, hwnd: usize, token: [32]u8) void {
        if (self.focus) |saved| {
            if (saved.hwnd == hwnd and std.meta.eql(saved.page_token, token)) self.clearFocus();
        }
    }

    pub fn pruneDeadSessions(self: *PageSessionCache) void {
        for (0..page_session_slots) |i| {
            if (self.lru.slots[i]) |*page| {
                if (!isSessionAlive(page)) self.evictSlot(i);
            }
        }
        if (self.focus) |saved| {
            if (!isWindowAndPidAlive(saved.hwnd, saved.window_pid)) self.clearFocus();
        }
    }

    fn evictSlot(self: *PageSessionCache, idx: usize) void {
        if (self.lru.slots[idx]) |*page| {
            const evicted_hwnd = page.hwnd;
            const evicted_token = page.token;
            self.lru.evictSlot(idx);
            self.clearMatchingFocus(evicted_hwnd, evicted_token);
        }
    }

    pub fn deinit(self: *PageSessionCache) void {
        self.clearFocus();
        for (0..page_session_slots) |i| self.evictSlot(i);
    }

    pub fn len(self: *const PageSessionCache) usize {
        return self.lru.len;
    }

    pub fn evictWindow(self: *PageSessionCache, hwnd: usize) void {
        for (0..page_session_slots) |i| {
            if (self.lru.slots[i]) |*page| {
                if (page.hwnd == hwnd) self.evictSlot(i);
            }
        }
        if (self.focus) |saved| {
            if (saved.hwnd == hwnd) self.clearFocus();
        }
    }

    pub fn evictPage(self: *PageSessionCache, hwnd: usize, token: [32]u8) void {
        for (0..page_session_slots) |i| {
            if (self.lru.slots[i]) |*page| {
                if (page.hwnd == hwnd and eq(u8, &page.token, &token)) {
                    self.evictSlot(i);
                    return;
                }
            }
        }
    }

    pub fn pageProof(self: *PageSessionCache, hwnd: usize, token: [32]u8) ?*const PageSession {
        return self.findSessionMut(hwnd, token, null);
    }

    pub fn resolveDocToken(self: *PageSessionCache, core: *uia_core.UiaCore, hwnd: usize, doc: *win.Element, video: uia_core.Video) !?[32]u8 {
        // Scan in MRU order (at most 4 slots).
        var order: [page_session_slots]usize = undefined;
        var count: usize = 0;
        for (0..page_session_slots) |i| {
            if (self.lru.slots[i] != null) {
                order[count] = i;
                count += 1;
            }
        }
        for (0..count) |a| {
            var best = a;
            for (a + 1..count) |b| {
                if (self.lru.ticks[order[b]] > self.lru.ticks[order[best]]) best = b;
            }
            const tmp = order[a];
            order[a] = order[best];
            order[best] = tmp;
        }
        for (order[0..count]) |i| {
            const saved = &(self.lru.slots[i] orelse continue);
            if (!isSessionAlive(saved)) {
                self.evictSlot(i);
                continue;
            }
            if (saved.hwnd != hwnd) continue;
            const same = core.same(saved.element.get().?, doc) catch |err| {
                if (err == error.ElementNotAvailable) {
                    self.evictSlot(i);
                    continue;
                }
                if (win.isTransientElementError(err)) continue;
                return err;
            };
            if (!same) continue;
            if (eq(u8, &saved.video, &video)) {
                self.lru.touch(i);
                return saved.token;
            }
            self.evictSlot(i);
            return null;
        }
        return null;
    }

    pub fn insertPageSession(
        self: *PageSessionCache,
        hwnd: usize,
        doc: *win.Element,
        video: uia_core.Video,
        deadline: ?u64,
    ) ![32]u8 {
        if (deadline) |value| try protocol.checkDeadline(value);
        var bytes: [16]u8 = undefined;
        std.crypto.random.bytes(&bytes);
        const token = std.fmt.bytesToHex(bytes, .lower);
        const live_pid = win.windowProcessId(hwnd);

        const picked = self.lru.selectSlot();
        if (picked.occupied) self.evictSlot(picked.idx);
        self.lru.len += 1;
        self.lru.slots[picked.idx] = .{
            .hwnd = hwnd,
            .window_pid = live_pid,
            .element = win.ComPtr(win.Element).initRetained(doc),
            .token = token,
            .video = video,
        };
        self.lru.touch(picked.idx);
        return token;
    }

    fn findSessionMut(self: *PageSessionCache, hwnd: usize, page: [32]u8, video: ?uia_core.Video) ?*PageSession {
        for (0..page_session_slots) |i| {
            if (self.lru.slots[i]) |*entry| {
                if (!isSessionAlive(entry)) {
                    self.evictSlot(i);
                    continue;
                }
                if (entry.hwnd == hwnd and eq(u8, &entry.token, &page)) {
                    if (video) |v| {
                        if (!eq(u8, &entry.video, &v)) continue;
                    }
                    self.lru.touch(i);
                    return &self.lru.slots[i].?;
                }
            }
        }
        return null;
    }

    pub fn cachedInput(self: *PageSessionCache, hwnd: usize, page: ?[32]u8, video: uia_core.Video, kind: ?domain.youtube.InputKind) ?uia_input.CachedInput {
        const tok = page orelse return null;
        const entry = self.findSessionMut(hwnd, tok, video) orelse return null;
        if (kind) |want| {
            const ptr = switch (want) {
                .chat => entry.chat_input.get(),
                .comment => entry.comment_input.get(),
            } orelse return null;
            return .{ .element = ptr, .kind = want };
        }
        if (entry.chat_input.get()) |ptr| return .{ .element = ptr, .kind = .chat };
        if (entry.comment_input.get()) |ptr| return .{ .element = ptr, .kind = .comment };
        return null;
    }

    pub fn cachedChat(self: *PageSessionCache, hwnd: usize, page: ?[32]u8, video: uia_core.Video) ?*win.Element {
        const hit = self.cachedInput(hwnd, page, video, .chat) orelse return null;
        return hit.element;
    }

    pub fn storeInput(self: *PageSessionCache, hwnd: usize, page: ?[32]u8, video: uia_core.Video, element: *win.Element, kind: domain.youtube.InputKind) void {
        const tok = page orelse return;
        const entry = self.findSessionMut(hwnd, tok, video) orelse return;
        switch (kind) {
            .chat => entry.chat_input.resetRetained(element),
            .comment => entry.comment_input.resetRetained(element),
        }
    }

    pub fn evictInput(self: *PageSessionCache, hwnd: usize, page: ?[32]u8, kind: ?domain.youtube.InputKind) void {
        const tok = page orelse return;
        const entry = self.findSessionMut(hwnd, tok, null) orelse return;
        if (kind) |want| {
            switch (want) {
                .chat => entry.chat_input.deinit(),
                .comment => entry.comment_input.deinit(),
            }
            return;
        }
        entry.chat_input.deinit();
        entry.comment_input.deinit();
    }

    pub fn evictChat(self: *PageSessionCache, hwnd: usize, page: ?[32]u8) void {
        self.evictInput(hwnd, page, .chat);
    }

    pub fn findReactions(self: *PageSessionCache, hwnd: usize, page: [32]u8, video: uia_core.Video, browser: []const u8) ?*ReactionGroupSlot {
        const entry = self.findSessionMut(hwnd, page, video) orelse return null;
        if (!entry.reactions.isSet()) return null;
        if (!eq(u8, entry.reactions.browser(), browser)) return null;
        return &entry.reactions;
    }

    pub fn storeReactions(self: *PageSessionCache, hwnd: usize, page: [32]u8, video: uia_core.Video, browser: []const u8, group: ReactionGroup) void {
        const entry = self.findSessionMut(hwnd, page, video) orelse {
            var owned = group;
            deinitReactionGroup(&owned);
            return;
        };
        entry.reactions.set(browser, group);
    }

    pub fn clearAllReactions(self: *PageSessionCache) void {
        for (&self.lru.slots) |*slot| {
            if (slot.*) |*page| page.reactions.clear();
        }
    }
};

pub fn sameVideoObserved(core: *uia_core.UiaCore, window: *uia_core.Window, video: uia_core.Video, obs: ?*uia_chrome.RequestObservation, allocator: std.mem.Allocator) !bool {
    const latest = try uia_chrome.readVideoObserved(core, window, obs, allocator);
    const id = latest orelse return false;
    return eq(u8, &id, &video);
}
