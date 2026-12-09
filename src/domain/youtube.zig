const std = @import("std");
const text = @import("text.zig");

const equalFold = std.ascii.eqlIgnoreCase;

pub const video_id_len: usize = 11;
pub const VideoId = [video_id_len]u8;

pub fn videoId(value: []const u8) ?VideoId {
    if (value.len != video_id_len) return null;
    for (value) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return null;
    }
    return value[0..video_id_len].*;
}

pub const VideoContext = struct {
    id: VideoId,
    page: enum { watch, popout },
};

fn among(value: []const u8, options: []const []const u8) bool {
    for (options) |option| {
        if (equalFold(value, option)) return true;
    }
    return false;
}

/// Parses a browser address bar value (with or without scheme) into a normalized YouTube video context
/// without heap allocation or large stack buffers.
pub fn videoContext(raw_address: []const u8) ?VideoContext {
    const address = std.mem.trim(u8, raw_address, " \t\r\n");
    if (address.len == 0) return null;
    for (address) |ch| {
        if (ch <= 0x20 or ch == 0x7f) return null;
    }
    const start: usize = if (std.ascii.startsWithIgnoreCase(address, "https://"))
        8
    else if (std.ascii.startsWithIgnoreCase(address, "http://"))
        7
    else
        0;
    const rest = address[start..];
    const query_or_frag = std.mem.indexOfAny(u8, rest, "?#") orelse rest.len;
    const path_start = std.mem.indexOfAny(u8, rest[0..query_or_frag], "/\\") orelse query_or_frag;
    const authority = rest[0..path_start];
    if (authority.len == 0) return null;
    if (std.mem.indexOfAny(u8, authority, "@[]%") != null) return null;
    const host = if (std.mem.indexOfScalar(u8, authority, ':')) |colon| blk: {
        const port_str = authority[colon + 1 ..];
        // Allow empty port ("youtube.com:/...") matching WHATWG URL parser, but reject a second colon ("youtube.com:80:").
        if (port_str.len != 0) {
            for (port_str) |ch| if (!std.ascii.isDigit(ch)) return null;
            _ = std.fmt.parseUnsigned(u16, port_str, 10) catch return null;
        }
        break :blk authority[0..colon];
    } else authority;

    const is_short = equalFold(host, "youtu.be");
    if (!is_short and !among(host, &.{ "youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com" }))
        return null;

    const raw_path = rest[path_start..query_or_frag];
    var segs: [64][]const u8 = undefined;
    var seg_count: usize = 0;
    var trailing_slash = false;
    if (raw_path.len > 0) {
        // Strip leading '/' or '\'.
        var pos: usize = 1;
        while (true) {
            const sep = std.mem.indexOfAnyPos(u8, raw_path, pos, "/\\");
            const part = raw_path[pos .. sep orelse raw_path.len];
            const is_last = sep == null;
            if (std.mem.eql(u8, part, "..")) {
                if (seg_count > 0) seg_count -= 1;
                if (is_last) trailing_slash = true;
            } else if (std.mem.eql(u8, part, ".")) {
                if (is_last) trailing_slash = true;
            } else {
                if (seg_count == segs.len) return null;
                segs[seg_count] = part;
                seg_count += 1;
            }
            if (sep) |idx| {
                pos = idx + 1;
            } else break;
        }
    }

    if (is_short) {
        // Accept `youtu.be/<id>` with at most one optional trailing slash; reject repeated slashes (`//`).
        if (seg_count == 0 or seg_count > 2) return null;
        if (seg_count == 2 and (segs[1].len != 0 or trailing_slash)) return null;
        return .{
            .id = videoId(segs[0]) orelse return null,
            .page = .watch,
        };
    }

    if (seg_count >= 2 and among(segs[0], &.{ "live", "shorts", "embed" })) {
        // Accept `/<kind>/<id>` with at most one optional trailing slash; reject repeated slashes (`//`).
        if (seg_count > 3) return null;
        if (seg_count == 3 and (segs[2].len != 0 or trailing_slash)) return null;
        return .{
            .id = videoId(segs[1]) orelse return null,
            .page = .watch,
        };
    }
    if (seg_count != 1 or trailing_slash) return null;
    const page: @FieldType(VideoContext, "page") = if (equalFold(segs[0], "watch"))
        .watch
    else if (among(segs[0], &.{ "live_chat", "live_chat_replay" }))
        .popout
    else
        return null;

    if (query_or_frag >= rest.len or rest[query_or_frag] != '?') return null;
    const query_and_frag = rest[query_or_frag + 1 ..];
    const query_end = std.mem.indexOfScalar(u8, query_and_frag, '#') orelse query_and_frag.len;
    const query = std.mem.trimStart(u8, query_and_frag[0..query_end], "?");
    var pairs = std.mem.splitScalar(u8, query, '&');
    while (pairs.next()) |pair| {
        if (std.mem.startsWith(u8, pair, "v=")) return .{
            .id = videoId(pair[2..]) orelse return null,
            .page = page,
        };
    }
    return null;
}

/// Validates an HTTPS YouTube channel URL and returns an allocator-owned canonical channel key path.
pub fn channelKey(allocator: std.mem.Allocator, address: []const u8) ![]u8 {
    for (address) |ch| {
        if (ch <= 0x20 or ch == 0x7f or ch == '\\') return error.InvalidChannel;
    }
    const uri = std.Uri.parse(address) catch return error.InvalidChannel;
    if (uri.user != null or uri.password != null or uri.port != null or uri.query != null or uri.fragment != null) return error.InvalidChannel;
    const host = switch (uri.host orelse return error.InvalidChannel) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https") or
        !(std.ascii.eqlIgnoreCase(host, "youtube.com") or std.ascii.eqlIgnoreCase(host, "www.youtube.com"))) return error.InvalidChannel;
    const original_path = switch (uri.path) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
    if (uri.path == .percent_encoded) {
        var i: usize = 0;
        while (i < original_path.len) : (i += 1) {
            if (original_path[i] == '%') {
                if (i + 2 >= original_path.len or
                    !std.ascii.isHex(original_path[i + 1]) or
                    !std.ascii.isHex(original_path[i + 2]))
                {
                    return error.InvalidChannel;
                }
                i += 2;
            }
        }
    }
    // Trim only literal trailing slashes and match the channel prefix BEFORE percent-decoding
    // so encoded delimiters like `/channel%2FUC123` or `/%40handle` are always rejected.
    const trimmed_orig = std.mem.trimEnd(u8, original_path, "/");
    var stack = std.heap.stackFallback(512, allocator);
    const scratch = stack.get();
    for ([_][]const u8{ "/@", "/channel/", "/user/", "/c/" }) |prefix| {
        if (!std.ascii.startsWithIgnoreCase(trimmed_orig, prefix)) continue;
        const encoded_segment = trimmed_orig[prefix.len..];
        const seg_comp: std.Uri.Component = switch (uri.path) {
            .raw => .{ .raw = encoded_segment },
            .percent_encoded => .{ .percent_encoded = encoded_segment },
        };
        const segment = try seg_comp.toRawMaybeAlloc(scratch);
        const allocated_seg = segment.ptr != encoded_segment.ptr;
        defer if (allocated_seg) scratch.free(segment);
        if (!isValidChannelSegment(segment)) return error.InvalidChannel;
        const out = try allocator.alloc(u8, prefix.len + segment.len);
        @memcpy(out[0..prefix.len], prefix);
        @memcpy(out[prefix.len..], segment);
        return out;
    }
    return error.InvalidChannel;
}

fn isValidChannelSegment(segment: []const u8) bool {
    if (segment.len == 0) return false;
    if (std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return false;
    var pos: usize = 0;
    var units: usize = 0;
    while (pos < segment.len) {
        const b = segment[pos];
        if (b < 0x80) {
            if (b <= 0x20 or b == 0x7F or b == '/' or b == '\\') return false;
            units += 1;
            if (units > text.max_utf16_units) return false;
            pos += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch return false;
        if (pos + seq_len > segment.len) return false;
        const cp = std.unicode.utf8Decode(segment[pos .. pos + seq_len]) catch return false;
        if ((cp >= 0x80 and cp <= 0x9F) or text.isUnicodeWhitespace(cp)) return false;
        units += if (cp > 0xFFFF) 2 else 1;
        if (units > text.max_utf16_units) return false;
        pos += seq_len;
    }
    return true;
}

/// Returns true when `value` is a normalized YouTube channel key produced by `channelKey`
/// (`/@handle`, `/channel/UC...`, `/user/...`, or `/c/...`).
pub fn isValidChannelKey(value: []const u8) bool {
    for ([_][]const u8{ "/@", "/channel/", "/user/", "/c/" }) |prefix| {
        if (!std.mem.startsWith(u8, value, prefix)) continue;
        return isValidChannelSegment(value[prefix.len..]);
    }
    return false;
}

pub fn addressLabel(id: []const u8, name: []const u8) bool {
    if (among(id, &.{ "addressEditBox", "urlbar-input", "urlbar" })) return true;
    for ([_][]const u8{ "address", "アドレス", "search or enter" }) |word| {
        if (std.ascii.indexOfIgnoreCase(name, word) != null) return true;
    }
    const term = "検索または";
    const index = std.mem.indexOf(u8, name, term) orelse return false;
    return std.ascii.indexOfIgnoreCase(name[index + term.len ..], "URL") != null;
}

pub fn rejectField(id: []const u8, name: []const u8) bool {
    for ([_][]const u8{ "search", "urlbar", "address" }) |word| {
        if (std.ascii.indexOfIgnoreCase(id, word) != null) return true;
    }
    for ([_][]const u8{ "検索", "Search" }) |prefix| {
        if (std.ascii.startsWithIgnoreCase(name, prefix) and text.startsWithUnicodeSpace(name[prefix.len..])) return true;
    }
    return false;
}

pub fn chatAncestor(value: []const u8) bool {
    return std.ascii.indexOfIgnoreCase(value, "yt-live-chat-text-input-field-renderer") != null;
}

pub fn commentAncestor(value: []const u8) bool {
    for ([_][]const u8{ "ytd-comment-simplebox-renderer", "ytd-comment-reply-renderer", "ytd-comment-dialog-renderer" }) |name| {
        if (std.ascii.indexOfIgnoreCase(value, name) != null) return true;
    }
    return false;
}

fn trimPunctuation(name: []const u8, allow_full_stop: bool) []const u8 {
    var s = name;
    while (s.len > 0) {
        if (s[s.len - 1] == '.') {
            s = s[0 .. s.len - 1];
        } else if (std.mem.endsWith(u8, s, "…") or (allow_full_stop and std.mem.endsWith(u8, s, "。"))) {
            s = s[0 .. s.len - 3];
        } else break;
    }
    return s;
}

pub const InputKind = enum {
    chat,
    comment,
};

pub const CandidateHints = struct {
    possible: bool = false,
    direct_kind: ?InputKind = null,
    chat: bool = false,
    comment: bool = false,

    pub fn resolve(self: CandidateHints, chat_ancestor: bool, comment_ancestor: bool) ?InputKind {
        if (!self.possible) return null;
        if (self.chat and chat_ancestor) return .chat;
        if (self.direct_kind) |kind| return kind;
        if (self.comment and comment_ancestor) return .comment;
        return null;
    }
};

fn isChatLabel(name: []const u8) bool {
    const label = trimPunctuation(name, true);
    return among(label, &.{ "チャット", "チャットを入力", "メッセージを入力" }) or
        among(trimPunctuation(name, false), &.{ "Chat", "Say something", "Type a message" });
}

fn isCommentLabel(name: []const u8) bool {
    const label = trimPunctuation(name, true);
    return among(label, &.{ "コメントを追加", "公開コメントを入力", "返信を追加", "返信を入力" }) or
        among(trimPunctuation(name, false), &.{ "Add a comment", "Add a public comment", "Add a reply", "Write a reply" });
}

pub fn inspectCandidate(id: []const u8, name: []const u8) CandidateHints {
    if (rejectField(id, name)) return .{};
    if (isChatLabel(name)) return .{ .possible = true, .direct_kind = .chat };
    const need_chat = equalFold(id, "input");
    if (isCommentLabel(name)) {
        // Structural chat ancestry (`id == "input"` under chat renderer) takes priority over comment labels.
        return .{ .possible = true, .direct_kind = .comment, .chat = need_chat };
    }
    const need_comment = equalFold(id, "contenteditable-root");
    return .{
        .possible = need_chat or need_comment,
        .chat = need_chat,
        .comment = need_comment,
    };
}

pub const Launcher = enum { collapsed, panel, labelled };

pub fn classifyLauncher(id: []const u8, class: []const u8, name: []const u8) ?Launcher {
    if (text.containsWord(class, "yt-reaction-control-panel-button-view-model")) return .collapsed;
    if (std.ascii.eqlIgnoreCase(id, "reaction-control-panel") or std.ascii.eqlIgnoreCase(id, "reaction-button")) return .panel;
    for ([_][]const u8{ "リアクション", "リアクションを送信", "リアクションを表示", "Send a reaction", "Show reactions", "React" }) |label| {
        if (std.ascii.eqlIgnoreCase(name, label)) return .labelled;
    }
    return null;
}

test "youtube domain unifies video context, channel key, input hints, and launcher classification" {
    const t = std.testing;
    for ([_][]const u8{
        "www.YouTube.com/watch?list=1&v=Abc-def_012#comments",
        "https://www.youtube.com/a/../watch?v=Abc-def_012",
        "https://www.youtube.com/a\\..\\watch?v=Abc-def_012",
        "https://www.youtube.com:/watch?v=Abc-def_012",
        "https://www.youtube.com/watch?v=Abc-def_012 ",
        "www.youtube.com/watch?v=Abc-def_012 ",
        "https://www.youtube.com:443/watch??v=Abc-def_012&v=ZigTest0002",
        "https://music.youtube.com/embed/Abc-def_012",
        "https://youtube.com/shorts/Abc-def_012",
        "https://youtube.com/live/Abc-def_012/",
        "youtu.be/Abc-def_012/",
        " https://www.youtube.com/watch?v=Abc-def_012 ",
    }) |url| try t.expectEqualDeep(VideoContext{ .id = "Abc-def_012".*, .page = .watch }, videoContext(url) orelse return error.MissingVideoContext);
    for ([_][]const u8{
        "https://youtube.com/live_chat?v=Abc-def_012",
        "http://m.youtube.com/live_chat_replay?v=Abc-def_012",
        "https://www.youtube.com/a/../LIVE_CHAT?v=Abc-def_012",
        "www.youtube.com/a\\..\\live_chat_replay?v=Abc-def_012",
    }) |url| try t.expectEqualDeep(VideoContext{ .id = "Abc-def_012".*, .page = .popout }, videoContext(url) orelse return error.MissingVideoContext);
    for ([_][]const u8{
        "https://youtube.com.example.org/watch?v=Abc-def_012",
        "https://youtube.com@invalid.example/watch?v=Abc-def_012",
        "https://youtube.com:+443/watch?v=Abc-def_012",
        "https://youtube.com:80:/watch?v=Abc-def_012",
        "https://youtube.com:4_43/watch?v=Abc-def_012",
        "https://invalid.example\\@youtube.com/watch?v=Abc-def_012",
        "https://youtube.com/watch?V=Abc-def_012",
        "https://youtube.com/watch?v=&v=Abc-def_012",
        "https://youtube.com/watch?v=short&v=Abc-def_012",
        "https://youtube.com/a/%2e%2e/watch?v=Abc-def_012",
        "https://youtube.com/a/..//watch?v=Abc-def_012",
        "https://youtube.com/live/Abc-def_012/../../other",
        "https://youtube.com/live/Abc-def_012/extra",
        "https://youtube.com/shorts/Abc-def_012/details",
        "https://youtube.com/watch#v=Abc-def_012",
        "https://youtube.com/live/Abc-def_012//",
        "https://youtube.com/shorts//Abc-def_012",
        "https://youtube.com/embed/Abc-def_012///",
        "https://youtu.be//Abc-def_012",
        "https://youtu.be/Abc-def_012//",
        "https://youtu.be/Abc-def_012//.",
        "https://www.youtube.com/live/Abc-def_012//.",
        "https://www.youtube.com/shorts/Abc-def_012//a/..",
    }) |url| try t.expect(videoContext(url) == null);
    try t.expectEqualStrings("Abc-def_012", &videoContext("https://youtu.be/Abc-def_012/.").?.id);
    try t.expectEqualStrings("Abc-def_012", &videoContext("https://www.youtube.com/live/Abc-def_012/.").?.id);

    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try t.expectEqualStrings("/@日本語", try channelKey(arena.allocator(), "https://www.youtube.com/@%E6%97%A5%E6%9C%AC%E8%AA%9E/"));
    try t.expectEqualStrings("/channel/UCAbC123", try channelKey(arena.allocator(), "https://www.youtube.com/CHANNEL/UCAbC123/"));
    try t.expectError(error.InvalidChannel, channelKey(arena.allocator(), "http://youtube.com/@name"));
    try t.expectError(error.InvalidChannel, channelKey(arena.allocator(), "https://user@youtube.com/@name"));
    try t.expectError(error.InvalidChannel, channelKey(arena.allocator(), "https://youtube.com:8443/@name"));
    try t.expectError(error.InvalidChannel, channelKey(arena.allocator(), "https://youtube.com/@bad%07name"));
    try t.expectError(error.InvalidChannel, channelKey(arena.allocator(), "https://youtube.com/@bad\x07name"));
    try t.expectError(error.InvalidChannel, channelKey(arena.allocator(), "not a valid uri"));
    try t.expectError(error.InvalidChannel, channelKey(arena.allocator(), "https://youtube.com:badport/@name"));
    try t.expectError(error.InvalidChannel, channelKey(arena.allocator(), "https://www.youtube.com/channel/.."));
    try t.expectError(error.InvalidChannel, channelKey(arena.allocator(), "https://www.youtube.com/channel/."));
    try t.expectError(error.InvalidChannel, channelKey(arena.allocator(), "https://www.youtube.com/@name?x=1"));
    try t.expectError(error.InvalidChannel, channelKey(arena.allocator(), "https://www.youtube.com/@name#frag"));
    // V32 16A: reject raw space, percent-decoded backslash, malformed percent sequences, and percent-encoded trailing slash.
    try t.expectError(error.InvalidChannel, channelKey(arena.allocator(), "https://www.youtube.com/@bad name"));
    try t.expectError(error.InvalidChannel, channelKey(arena.allocator(), "https://www.youtube.com/@bad%20name"));
    try t.expectError(error.InvalidChannel, channelKey(arena.allocator(), "https://www.youtube.com/@a%5Cb"));
    try t.expectError(error.InvalidChannel, channelKey(arena.allocator(), "https://www.youtube.com/@foo%ZZ"));
    try t.expectError(error.InvalidChannel, channelKey(arena.allocator(), "https://www.youtube.com/@foo%"));
    try t.expectError(error.InvalidChannel, channelKey(arena.allocator(), "https://www.youtube.com/@foo%2F"));
    // V36 20C-2: prefix must match literally before percent-decoding; English comment labels reject Japanese full-stop.
    try t.expectError(error.InvalidChannel, channelKey(arena.allocator(), "https://www.youtube.com/channel%2FUCAbC123"));
    try t.expectError(error.InvalidChannel, channelKey(arena.allocator(), "https://www.youtube.com/%40handle"));
    try t.expectError(error.InvalidChannel, channelKey(arena.allocator(), "https://www.youtube.com/@bad%C2%85name"));
    try t.expect(!isValidChannelKey("/@bad\u{0085}name"));

    try t.expectEqual(@as(?InputKind, .chat), inspectCandidate("", "チャットを入力。…").resolve(false, false));
    try t.expectEqual(@as(?InputKind, .chat), inspectCandidate("Input", "").resolve(true, false));
    try t.expectEqual(@as(?InputKind, .chat), inspectCandidate("input", "Add a comment").resolve(true, false));
    try t.expectEqual(@as(?InputKind, .comment), inspectCandidate("input", "Add a comment").resolve(false, false));
    try t.expectEqual(@as(?InputKind, .comment), inspectCandidate("contenteditable-root", "").resolve(false, true));
    try t.expectEqual(@as(?InputKind, .comment), inspectCandidate("", "Add a reply...").resolve(false, false));
    try t.expectEqual(@as(?InputKind, null), inspectCandidate("", "Add a comment。").resolve(false, false));
    try t.expectEqual(@as(?InputKind, null), inspectCandidate("search-box", "チャット").resolve(true, false));
    try t.expectEqual(@as(?InputKind, null), inspectCandidate("input", "検索　動画").resolve(true, false));
    try t.expectEqual(@as(?InputKind, null), inspectCandidate("", "Chat。").resolve(false, false));

    try t.expectEqual(Launcher.collapsed, classifyLauncher("reaction-control-panel", "icon yt-reaction-control-panel-button-view-model active", "React").?);
    try t.expectEqual(Launcher.panel, classifyLauncher("reaction-control-panel", "", "Other").?);
    try t.expectEqual(Launcher.labelled, classifyLauncher("", "", "リアクションを表示").?);
}
