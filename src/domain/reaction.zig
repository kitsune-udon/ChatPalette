const std = @import("std");
const spec_constants = @import("spec_constants");
const browser_domain = @import("browser.zig");
const json_check = @import("json_check.zig");
const text = @import("text.zig");

pub const Token = struct {
    name: []const u8,
    id: []const u8,
    class: []const u8,
    type: i32,

    pub fn equal(a: Token, b: Token) bool {
        return a.type == b.type and std.mem.eql(u8, a.name, b.name) and
            std.mem.eql(u8, a.id, b.id) and std.mem.eql(u8, a.class, b.class);
    }
};

pub const token_count: usize = spec_constants.reaction_token_count;
pub const kind_count: u8 = spec_constants.reaction_kind_count;
pub const max_registration_bytes: usize = spec_constants.max_registration_bytes;
pub const hydrated_browser_overhead: usize = ",\"browser\":\"\"".len;

pub const counts = [_]u32{ 1, 10, 100, 1_000, 10_000 };
pub const intervals = [_]u32{ 0, 25, 50, 100, 150, 200, 250, 500, 1000 };

pub fn validKind(kind: u8) bool {
    return kind >= 1 and kind <= kind_count;
}

pub fn validSlot(slot: u8) bool {
    return slot <= spec_constants.max_shortcut_slot;
}

/// Exact canonical byte length of a hydrated registration object when `"browser":"<value>"`
/// (ASCII-only browser name) is appended to a canonical stored payload without `"browser"`.
pub fn canonicalHydratedLen(stored_canonical_len: usize, browser_len: usize) usize {
    return stored_canonical_len + browser_len + hydrated_browser_overhead;
}

/// Hydrates a canonical DB-stored registration JSON (which always contains `"tokens":[...]`
/// and ends with `}`) by appending `,"browser":"<browser>"` without re-parsing.
pub fn hydrateCanonicalStoredPayload(out_allocator: std.mem.Allocator, stored_canonical_json: []const u8, browser: []const u8) ![]u8 {
    std.debug.assert(stored_canonical_json.len >= 2 and stored_canonical_json[stored_canonical_json.len - 1] == '}');
    const prefix = stored_canonical_json[0 .. stored_canonical_json.len - 1];
    const total = canonicalHydratedLen(stored_canonical_json.len, browser.len);
    const buf = try out_allocator.alloc(u8, total);
    var pos: usize = 0;
    @memcpy(buf[pos .. pos + prefix.len], prefix);
    pos += prefix.len;
    const tag = ",\"browser\":\"";
    @memcpy(buf[pos .. pos + tag.len], tag);
    pos += tag.len;
    @memcpy(buf[pos .. pos + browser.len], browser);
    pos += browser.len;
    buf[pos] = '"';
    buf[pos + 1] = '}';
    return buf;
}

pub const labels = [token_count][]const u8{ "ハート", "笑顔", "お祝い", "驚き", "100点" };
const aliases = [token_count][]const []const u8{
    &.{ "heart", "ハート", "❤", "♥" },
    &.{ "smil", "grin", "happy", "笑", "😀", "😁", "😄", "😊" },
    &.{ "party", "celebrat", "tada", "お祝い", "祝", "🎉" },
    &.{ "surpris", "shock", "astonish", "flushed", "openmouth", "open_mouth", "open-mouth", "open mouth", "驚", "びっくり", "赤面", "赤らめ", "😮", "😲", "😯", "😳" },
    &.{ "100", "hundred", "perfect", "💯" },
};

pub fn aliasMatches(token: Token, kind: usize) bool {
    for (aliases[kind]) |item| {
        if (std.ascii.indexOfIgnoreCase(token.name, item) != null or
            std.ascii.indexOfIgnoreCase(token.id, item) != null) return true;
    }
    return kind == 3 and (text.containsWord(token.name, "wow") or text.containsWord(token.id, "wow"));
}

pub const DecodedRegistration = struct {
    browser: []const u8,
    tokens: [token_count]Token,
};

pub fn validControlType(control_type: i64) bool {
    return control_type >= 50000 and control_type <= 50040;
}

pub fn validTokens(tokens: [token_count]Token) bool {
    for (tokens, 0..) |token, i| {
        if (!validControlType(token.type)) return false;
        for (tokens[0..i]) |previous| if (token.equal(previous)) return false;
    }
    return true;
}

pub fn validateBrowserName(value: []const u8) bool {
    return browser_domain.validName(value);
}

pub const parseStrictInt = json_check.parseStrictInt;

/// Closed sum type eliminating invalid combinations of canonical emission, browser stripping, and DB hydration.
pub const StreamMode = union(enum) {
    /// Validate and emit canonical JSON with top-level `"browser"` stripped (for DB5 storage).
    strip_browser_for_db,
    /// Validate a DB5-stored registration (`"browser"` forbidden) and emit hydrated canonical JSON.
    hydrate_from_db: []const u8,
    /// Validate a DB5-stored registration (`"browser"` forbidden) and enforce canonical hydrated length without buffering output.
    validate_stored_from_db: []const u8,
    /// Decode an entry inside a worker registration snapshot (no per-entry byte cap, no emission).
    decode_snapshot_entry,

    fn maxBytes(self: StreamMode) ?usize {
        return switch (self) {
            .decode_snapshot_entry => null,
            else => max_registration_bytes,
        };
    }

    fn storedBrowser(self: StreamMode) ?[]const u8 {
        return switch (self) {
            .hydrate_from_db, .validate_stored_from_db => |b| b,
            else => null,
        };
    }

    fn stripsBrowser(self: StreamMode) bool {
        return self == .strip_browser_for_db;
    }

    fn emitsBuffer(self: StreamMode) bool {
        return switch (self) {
            .strip_browser_for_db, .hydrate_from_db => true,
            else => false,
        };
    }

    fn countsCanonicalBytes(self: StreamMode) bool {
        return self == .validate_stored_from_db;
    }
};

pub const StreamOptions = struct {
    base_depth: usize = 0,
    mode: StreamMode = .strip_browser_for_db,
};

pub const StreamedRegistration = struct {
    browser: []const u8,
    tokens: [token_count]Token,
    canonical_json: []const u8 = "",
    canonical_hydrated_len: usize = 0,
};

pub const SliceSource = struct {
    scanner: *std.json.Scanner,

    /// SliceSource borrows unescaped tokens directly from the complete input buffer.
    pub const borrows_input = true;

    pub fn nextToken(self: *SliceSource, alloc: std.mem.Allocator, max_len: usize, length_err: anyerror) !std.json.Token {
        const tok = self.scanner.nextAllocMax(alloc, .alloc_if_needed, max_len) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ValueTooLong => return length_err,
            else => return error.InvalidJson,
        };
        // Zig's `.alloc_if_needed` returns borrowed unescaped slices without enforcing `max_len`.
        switch (tok) {
            .string, .allocated_string, .number, .allocated_number => |s| {
                if (s.len > max_len) return length_err;
            },
            else => {},
        }
        return tok;
    }
};

const RegFrame = union(enum) {
    array,
    object: *json_check.KeyTracker,
};

fn newObjectFrame(temp: std.mem.Allocator) !RegFrame {
    const tracker = try temp.create(json_check.KeyTracker);
    tracker.* = .{};
    return .{ .object = tracker };
}

const EmitterSink = union(enum) {
    allocating: *std.Io.Writer.Allocating,
    counting: *std.Io.Writer.Discarding,

    fn writer(self: EmitterSink) *std.Io.Writer {
        return switch (self) {
            .allocating => |a| &a.writer,
            .counting => |c| &c.writer,
        };
    }

    fn writtenLen(self: EmitterSink) usize {
        return switch (self) {
            .allocating => |a| a.written().len,
            .counting => |c| @intCast(c.count + c.writer.end),
        };
    }

    fn writtenSlice(self: EmitterSink) []const u8 {
        return switch (self) {
            .allocating => |a| a.written(),
            .counting => "",
        };
    }
};

/// Non-self-referential canonical JSON writer/counter borrowing an externally owned sink.
const CanonicalEmitter = struct {
    sink: EmitterSink,
    stringify: std.json.Stringify,
    max_bytes: ?usize,

    fn init(sink: EmitterSink, max_bytes: ?usize) !CanonicalEmitter {
        var emitter: CanonicalEmitter = .{
            .sink = sink,
            .stringify = .{ .writer = sink.writer() },
            .max_bytes = max_bytes,
        };
        try emitter.stringify.beginObject();
        return emitter;
    }

    fn checkLimit(self: *const CanonicalEmitter) !void {
        if (self.max_bytes) |limit| {
            if (self.sink.writtenLen() >= limit) return error.RegistrationTooLarge;
        }
    }

    fn writeField(self: *CanonicalEmitter, key: []const u8) !void {
        try self.stringify.objectField(key);
        try self.checkLimit();
    }

    fn writeRawNumber(self: *CanonicalEmitter, raw_num: []const u8) !void {
        try self.stringify.beginWriteRaw();
        try self.stringify.writer.writeAll(raw_num);
        self.stringify.endWriteRaw();
    }

    const FinishResult = struct {
        payload: []const u8,
        hydrated_len: usize,
    };

    fn finish(self: *const CanonicalEmitter, strip_browser: bool, browser_len: usize) !FinishResult {
        const raw_len = self.sink.writtenLen();
        const hydrated_len = if (strip_browser) canonicalHydratedLen(raw_len, browser_len) else raw_len;
        if (self.max_bytes) |limit| {
            if (hydrated_len >= limit) return error.RegistrationTooLarge;
        }
        return .{ .payload = self.sink.writtenSlice(), .hydrated_len = hydrated_len };
    }
};

const ExtractedString = struct {
    bytes: []const u8,
    allocated: bool,
};

fn extractStringNoNul(tok: std.json.Token, wrong_type_err: anyerror) !ExtractedString {
    const out: ExtractedString = switch (tok) {
        .string => |s| .{ .bytes = s, .allocated = false },
        .allocated_string => |s| .{ .bytes = s, .allocated = true },
        else => return wrong_type_err,
    };
    if (std.mem.indexOfScalar(u8, out.bytes, 0) != null) return error.InvalidJson;
    return out;
}

fn extractRawNumber(tok: std.json.Token, wrong_type_err: anyerror) ![]const u8 {
    return switch (tok) {
        .number => |s| s,
        .allocated_number => |s| s,
        else => wrong_type_err,
    };
}

fn borrowOrDupe(comptime borrows_input: bool, temp: std.mem.Allocator, bytes: []const u8, allocated: bool) ![]const u8 {
    if (allocated or borrows_input) return bytes;
    return temp.dupe(u8, bytes);
}

fn ensureFrameCapacity(temp: std.mem.Allocator, frames: *[]RegFrame, depth: usize, max_local_depth: usize) !void {
    if (depth >= max_local_depth) return error.InvalidJson;
    if (depth == frames.*.len) {
        const grown = try temp.alloc(RegFrame, max_local_depth);
        @memcpy(grown[0..depth], frames.*[0..depth]);
        frames.* = grown;
    }
}

/// Streams a single registration JSON object (already past `.object_begin`) without building a
/// `std.json.Value` DOM: enforces nesting depth <= 64, NUL rejection, case-insensitive duplicate
/// key rejection at all nested levels, `browser`, and 5 unique `tokens`.
pub fn streamRegistrationObject(temp: std.mem.Allocator, source: anytype, options: StreamOptions) !StreamedRegistration {
    const SourceType = @typeInfo(@TypeOf(source)).pointer.child;
    const borrows_input = @hasDecl(SourceType, "borrows_input") and SourceType.borrows_input;
    const mode = options.mode;
    const max_bytes = mode.maxBytes();
    const stored_browser = mode.storedBrowser();
    const strip_browser = mode.stripsBrowser();

    var canonical_out = std.Io.Writer.Allocating.init(temp);
    var discard_buf: [64]u8 = undefined;
    var canonical_count = std.Io.Writer.Discarding.init(&discard_buf);
    var emitter: ?CanonicalEmitter = if (mode.emitsBuffer())
        try CanonicalEmitter.init(.{ .allocating = &canonical_out }, max_bytes)
    else if (mode.countsCanonicalBytes())
        try CanonicalEmitter.init(.{ .counting = &canonical_count }, max_bytes)
    else
        null;

    if (options.base_depth >= json_check.max_nesting_depth) return error.InvalidJson;
    const max_local_depth = json_check.max_nesting_depth - options.base_depth;
    var inline_frames: [8]RegFrame = undefined;
    var frames: []RegFrame = inline_frames[0..@min(inline_frames.len, max_local_depth)];
    var root_keys: json_check.KeyTracker = .{};
    frames[0] = .{ .object = &root_keys };
    var depth: usize = 1;

    const token_max_len: usize = max_bytes orelse max_registration_bytes;
    const len_err = if (max_bytes != null) error.RegistrationTooLarge else error.InvalidRegistration;

    if (stored_browser) |stored| {
        if (!validateBrowserName(stored)) return error.InvalidRegistration;
    }

    var saw_browser = stored_browser != null;
    var browser_slice: []const u8 = stored_browser orelse "";
    var saw_tokens = false;
    var in_tokens_array = false;
    var seen_token_count: usize = 0;
    var token_field_mask: u4 = 0;
    var tokens: [token_count]Token = undefined;

    const TopKey = enum { other, browser, tokens };
    const TokKey = enum { other, name, id, class, type };
    var top_key: TopKey = .other;
    var tok_key: TokKey = .other;

    while (depth > 0) {
        if (emitter) |*em| try em.checkLimit();
        const current = frames[depth - 1];

        if (current == .object) {
            const key_tok = try source.nextToken(temp, token_max_len, len_err);
            if (key_tok == .object_end) {
                if (emitter) |*em| {
                    if (depth == 1) {
                        if (stored_browser) |stored| {
                            try em.writeField("browser");
                            try em.stringify.write(stored);
                        }
                    }
                    try em.stringify.endObject();
                }
                if (in_tokens_array and depth == 3) {
                    if (token_field_mask != 0b1111) return error.InvalidRegistration;
                    seen_token_count += 1;
                }
                depth -= 1;
                continue;
            }
            const raw_key = try extractStringNoNul(key_tok, error.InvalidJson);
            const owned_key = try borrowOrDupe(borrows_input, temp, raw_key.bytes, raw_key.allocated);
            try current.object.insert(temp, owned_key);

            if (depth == 1) {
                if (stored_browser != null and std.ascii.eqlIgnoreCase(owned_key, "browser"))
                    return error.InvalidRegistration;
                top_key = if (std.mem.eql(u8, owned_key, "browser"))
                    .browser
                else if (std.mem.eql(u8, owned_key, "tokens"))
                    .tokens
                else
                    .other;
            } else if (in_tokens_array and depth == 3) {
                tok_key = if (std.mem.eql(u8, owned_key, "name"))
                    .name
                else if (std.mem.eql(u8, owned_key, "id"))
                    .id
                else if (std.mem.eql(u8, owned_key, "class"))
                    .class
                else if (std.mem.eql(u8, owned_key, "type"))
                    .type
                else
                    .other;
            }

            if (emitter) |*em| {
                if (!(depth == 1 and strip_browser and top_key == .browser)) {
                    try em.writeField(owned_key);
                }
            }
        }

        const tok = try source.nextToken(temp, token_max_len, len_err);
        if (current == .array and tok == .array_end) {
            if (emitter) |*em| try em.stringify.endArray();
            if (in_tokens_array and depth == 2) {
                if (seen_token_count != token_count) return error.InvalidRegistration;
                in_tokens_array = false;
            }
            depth -= 1;
            continue;
        }

        if (depth == 1) {
            switch (top_key) {
                .browser => {
                    const str = try extractStringNoNul(tok, error.InvalidRegistration);
                    if (!validateBrowserName(str.bytes)) return error.InvalidRegistration;
                    browser_slice = try borrowOrDupe(borrows_input, temp, str.bytes, str.allocated);
                    saw_browser = true;
                    if (emitter) |*em| {
                        if (!strip_browser) try em.stringify.write(str.bytes);
                    }
                    continue;
                },
                .tokens => {
                    if (tok != .array_begin) return error.InvalidRegistration;
                    saw_tokens = true;
                    in_tokens_array = true;
                },
                .other => {},
            }
        } else if (in_tokens_array and depth == 2) {
            if (tok != .object_begin or seen_token_count >= token_count) return error.InvalidRegistration;
            token_field_mask = 0;
            tokens[seen_token_count] = .{ .name = "", .id = "", .class = "", .type = 0 };
        } else if (in_tokens_array and depth == 3 and tok_key != .other) {
            switch (tok_key) {
                .name, .id, .class => {
                    const str = try extractStringNoNul(tok, error.InvalidRegistration);
                    const copied = try borrowOrDupe(borrows_input, temp, str.bytes, str.allocated);
                    switch (tok_key) {
                        .name => {
                            tokens[seen_token_count].name = copied;
                            token_field_mask |= 1;
                        },
                        .id => {
                            tokens[seen_token_count].id = copied;
                            token_field_mask |= 2;
                        },
                        .class => {
                            tokens[seen_token_count].class = copied;
                            token_field_mask |= 4;
                        },
                        else => unreachable,
                    }
                    if (emitter) |*em| try em.stringify.write(str.bytes);
                    continue;
                },
                .type => {
                    const raw_num = try extractRawNumber(tok, error.InvalidRegistration);
                    const parsed = parseStrictInt(raw_num) orelse return error.InvalidRegistration;
                    if (!validControlType(parsed)) return error.InvalidRegistration;
                    tokens[seen_token_count].type = @intCast(parsed);
                    token_field_mask |= 8;
                    if (emitter) |*em| try em.writeRawNumber(raw_num);
                    continue;
                },
                .other => unreachable,
            }
        }

        switch (tok) {
            .object_begin => {
                try ensureFrameCapacity(temp, &frames, depth, max_local_depth);
                if (emitter) |*em| try em.stringify.beginObject();
                frames[depth] = try newObjectFrame(temp);
                depth += 1;
            },
            .array_begin => {
                try ensureFrameCapacity(temp, &frames, depth, max_local_depth);
                if (emitter) |*em| try em.stringify.beginArray();
                frames[depth] = .array;
                depth += 1;
            },
            .string, .allocated_string => {
                const s = if (tok == .string) tok.string else tok.allocated_string;
                if (std.mem.indexOfScalar(u8, s, 0) != null) return error.InvalidJson;
                if (emitter) |*em| try em.stringify.write(s);
            },
            .number, .allocated_number => {
                const raw_num = if (tok == .number) tok.number else tok.allocated_number;
                if (emitter) |*em| try em.writeRawNumber(raw_num);
            },
            .true => if (emitter) |*em| try em.stringify.write(true),
            .false => if (emitter) |*em| try em.stringify.write(false),
            .null => if (emitter) |*em| try em.stringify.write(null),
            else => return error.InvalidJson,
        }
    }

    if (!saw_browser or !saw_tokens or seen_token_count != token_count) return error.InvalidRegistration;
    if (!validTokens(tokens)) return error.DuplicateReactionToken;
    const finalized: CanonicalEmitter.FinishResult = if (emitter) |*em|
        try em.finish(strip_browser, browser_slice.len)
    else
        .{ .payload = "", .hydrated_len = 0 };

    return .{
        .browser = browser_slice,
        .tokens = tokens,
        .canonical_json = finalized.payload,
        .canonical_hydrated_len = finalized.hydrated_len,
    };
}

fn streamRegistrationSlice(temp: std.mem.Allocator, payload_json: []const u8, options: StreamOptions) !StreamedRegistration {
    if (!std.unicode.utf8ValidateSlice(payload_json)) return error.InvalidEncoding;
    var scanner = std.json.Scanner.initCompleteInput(temp, payload_json);
    defer scanner.deinit();
    var source: SliceSource = .{ .scanner = &scanner };
    if (try source.nextToken(temp, max_registration_bytes, error.RegistrationTooLarge) != .object_begin)
        return error.InvalidRegistration;
    const streamed = try streamRegistrationObject(temp, &source, options);
    if (try source.nextToken(temp, max_registration_bytes, error.RegistrationTooLarge) != .end_of_document)
        return error.InvalidJson;
    return streamed;
}

/// Validates a DB5-stored registration payload using exact canonical hydrated byte length
/// (consistent to the single byte with `hydrateStoredRegistration`, even when DB JSON contains whitespace)
/// and returns the canonical hydrated byte length.
pub fn validateStoredRegistrationLen(allocator: std.mem.Allocator, stored_payload_json: []const u8, browser: []const u8) !usize {
    if (!validateBrowserName(browser)) return error.InvalidRegistration;
    var stack = std.heap.stackFallback(4096, allocator);
    var arena = std.heap.ArenaAllocator.init(stack.get());
    defer arena.deinit();
    const streamed = try streamRegistrationSlice(arena.allocator(), stored_payload_json, .{
        .base_depth = 0,
        .mode = .{ .validate_stored_from_db = browser },
    });
    return streamed.canonical_hydrated_len;
}

/// Validates a DB5-stored registration payload using exact canonical hydrated byte length.
pub fn validateStoredRegistrationSlice(allocator: std.mem.Allocator, stored_payload_json: []const u8, browser: []const u8) !void {
    _ = try validateStoredRegistrationLen(allocator, stored_payload_json, browser);
}

/// Single-pass validation and hydration of a DB-stored registration JSON into `temp`,
/// returning a `temp`-owned slice with `"browser"` included (caller may stream directly to a writer
/// or dupe into a longer-lived allocator).
pub fn streamHydrateStored(
    temp: std.mem.Allocator,
    stored_payload_json: []const u8,
    browser: []const u8,
) ![]const u8 {
    if (!validateBrowserName(browser)) return error.InvalidRegistration;
    const streamed = try streamRegistrationSlice(temp, stored_payload_json, .{
        .base_depth = 0,
        .mode = .{ .hydrate_from_db = browser },
    });
    return streamed.canonical_json;
}

pub const CanonicalStoredRegistration = struct {
    browser: []u8,
    stored_payload_json: []u8,
    hydrated_len: usize,
};

pub fn canonicalizeRegistrationWithoutBrowser(allocator: std.mem.Allocator, payload_json: []const u8) !CanonicalStoredRegistration {
    if (payload_json.len >= max_registration_bytes) return error.RegistrationTooLarge;
    var stack = std.heap.stackFallback(4096, allocator);
    var arena = std.heap.ArenaAllocator.init(stack.get());
    defer arena.deinit();
    const streamed = try streamRegistrationSlice(arena.allocator(), payload_json, .{
        .base_depth = 0,
        .mode = .strip_browser_for_db,
    });
    const browser = try allocator.dupe(u8, streamed.browser);
    errdefer allocator.free(browser);
    const stored_payload_json = try allocator.dupe(u8, streamed.canonical_json);
    return .{
        .browser = browser,
        .stored_payload_json = stored_payload_json,
        .hydrated_len = streamed.canonical_hydrated_len,
    };
}

/// DOM-free semantic JSON comparison obeying `json_check.max_nesting_depth = 64`,
/// case-insensitive duplicate key rejection, NUL rejection, exact numeric lexeme preservation,
/// and object key-order independence. Uses two shared scratch buffers (O(N) memory, independent of depth)
/// and a zero-output validation fast path when inputs are byte-identical.
pub fn canonicalJsonEql(allocator: std.mem.Allocator, left_json: []const u8, right_json: []const u8) !bool {
    var stack = std.heap.stackFallback(8192, allocator);
    var arena = std.heap.ArenaAllocator.init(stack.get());
    defer arena.deinit();
    const temp = arena.allocator();
    if (std.mem.eql(u8, left_json, right_json)) {
        processJsonForComparison(false, temp, left_json, undefined, undefined) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else false;
        return true;
    }
    var scratch = std.Io.Writer.Allocating.init(temp);
    var left_out = std.Io.Writer.Allocating.init(temp);
    processJsonForComparison(true, temp, left_json, &left_out, &scratch) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else false;
    scratch.clearRetainingCapacity();
    var right_out = std.Io.Writer.Allocating.init(temp);
    processJsonForComparison(true, temp, right_json, &right_out, &scratch) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else false;
    return std.mem.eql(u8, left_out.written(), right_out.written());
}

fn processJsonForComparison(
    comptime emit: bool,
    temp: std.mem.Allocator,
    input: []const u8,
    out: if (emit) *std.Io.Writer.Allocating else void,
    scratch: if (emit) *std.Io.Writer.Allocating else void,
) !void {
    if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidEncoding;
    var scanner = std.json.Scanner.initCompleteInput(temp, input);
    defer scanner.deinit();
    var source: SliceSource = .{ .scanner = &scanner };
    const first = try source.nextToken(temp, max_registration_bytes, error.RegistrationTooLarge);
    try writeNormalizedToken(emit, temp, &source, first, 0, out, scratch);
    if (try source.nextToken(temp, max_registration_bytes, error.RegistrationTooLarge) != .end_of_document)
        return error.InvalidJson;
}

const SortedField = struct {
    key: []const u8,
    start: usize,
    end: usize,
};

fn writeNormalizedToken(
    comptime emit: bool,
    temp: std.mem.Allocator,
    source: *SliceSource,
    tok: std.json.Token,
    depth: usize,
    out: if (emit) *std.Io.Writer.Allocating else void,
    scratch: if (emit) *std.Io.Writer.Allocating else void,
) anyerror!void {
    switch (tok) {
        .object_begin => {
            if (depth >= json_check.max_nesting_depth) return error.InvalidJson;
            var keys: json_check.KeyTracker = .{};
            var fields: if (emit) std.ArrayList(SortedField) else void = if (emit) .empty else {};
            const saved_scratch = if (emit) scratch.written().len else {};
            defer if (emit) scratch.shrinkRetainingCapacity(saved_scratch);
            while (true) {
                const key_tok = try source.nextToken(temp, max_registration_bytes, error.RegistrationTooLarge);
                const key_bytes = switch (key_tok) {
                    .object_end => break,
                    .string => |v| v,
                    .allocated_string => |v| v,
                    else => return error.InvalidJson,
                };
                if (std.mem.indexOfScalar(u8, key_bytes, 0) != null) return error.InvalidJson;
                try keys.insert(temp, key_bytes);
                const val_tok = try source.nextToken(temp, max_registration_bytes, error.RegistrationTooLarge);
                if (emit) {
                    const val_start = scratch.written().len;
                    // Swap (out, scratch) so child values stream into `scratch` while nested objects use `out`'s tail as scratch.
                    try writeNormalizedToken(true, temp, source, val_tok, depth + 1, scratch, out);
                    const val_end = scratch.written().len;
                    try fields.append(temp, .{ .key = key_bytes, .start = val_start, .end = val_end });
                } else {
                    try writeNormalizedToken(false, temp, source, val_tok, depth + 1, {}, {});
                }
            }
            if (emit) {
                std.mem.sort(SortedField, fields.items, {}, struct {
                    fn less(_: void, a: SortedField, b: SortedField) bool {
                        return std.mem.lessThan(u8, a.key, b.key);
                    }
                }.less);
                var s: std.json.Stringify = .{ .writer = &out.writer };
                try s.beginObject();
                const scratch_bytes = scratch.written();
                for (fields.items) |field| {
                    try s.objectField(field.key);
                    try s.beginWriteRaw();
                    try s.writer.writeAll(scratch_bytes[field.start..field.end]);
                    s.endWriteRaw();
                }
                try s.endObject();
            }
        },
        .array_begin => {
            if (depth >= json_check.max_nesting_depth) return error.InvalidJson;
            if (emit) try out.writer.writeByte('[');
            var first_elem = true;
            while (true) {
                const elem = try source.nextToken(temp, max_registration_bytes, error.RegistrationTooLarge);
                if (elem == .array_end) break;
                if (emit) {
                    if (!first_elem) try out.writer.writeByte(',');
                    first_elem = false;
                }
                try writeNormalizedToken(emit, temp, source, elem, depth + 1, out, scratch);
            }
            if (emit) try out.writer.writeByte(']');
        },
        .string, .allocated_string => {
            const v = if (tok == .string) tok.string else tok.allocated_string;
            if (std.mem.indexOfScalar(u8, v, 0) != null) return error.InvalidJson;
            if (emit) {
                var s: std.json.Stringify = .{ .writer = &out.writer };
                try s.write(v);
            }
        },
        .number, .allocated_number => {
            if (emit) {
                const raw = if (tok == .number) tok.number else tok.allocated_number;
                try out.writer.writeAll(raw);
            }
        },
        .true => if (emit) try out.writer.writeAll("true"),
        .false => if (emit) try out.writer.writeAll("false"),
        .null => if (emit) try out.writer.writeAll("null"),
        else => return error.InvalidJson,
    }
}

/// Parses a worker registration snapshot JSON (`{"version":1,"profiles":[...]}`) into
/// `out_allocator`-owned `DecodedRegistration` entries, using `temp` for scratch allocations.
pub fn parseRegistrationSnapshot(
    out_allocator: std.mem.Allocator,
    temp: std.mem.Allocator,
    json: []const u8,
) ![]DecodedRegistration {
    if (!std.unicode.utf8ValidateSlice(json)) return error.InvalidRegistrationSnapshot;
    var scanner = std.json.Scanner.initCompleteInput(temp, json);
    defer scanner.deinit();
    var source: SliceSource = .{ .scanner = &scanner };

    const first = source.nextToken(temp, max_registration_bytes, error.InvalidRegistrationSnapshot) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidRegistrationSnapshot;
    if (first != .object_begin) return error.InvalidRegistrationSnapshot;

    var profiles_list: std.ArrayList(DecodedRegistration) = .empty;
    errdefer {
        for (profiles_list.items) |entry| {
            out_allocator.free(entry.browser);
            for (entry.tokens) |tok| {
                out_allocator.free(tok.name);
                out_allocator.free(tok.id);
                out_allocator.free(tok.class);
            }
        }
        profiles_list.deinit(out_allocator);
    }
    var root_keys: json_check.KeyTracker = .{};
    var saw_version = false;
    var saw_profiles = false;

    while (true) {
        const key_tok = source.nextToken(temp, max_registration_bytes, error.InvalidRegistrationSnapshot) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidRegistrationSnapshot;
        const raw_key = switch (key_tok) {
            .object_end => break,
            .string => |s| s,
            .allocated_string => |s| s,
            else => return error.InvalidRegistrationSnapshot,
        };
        if (std.mem.indexOfScalar(u8, raw_key, 0) != null) return error.InvalidRegistrationSnapshot;
        root_keys.insert(temp, raw_key) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidRegistrationSnapshot;

        if (std.mem.eql(u8, raw_key, "version")) {
            const ver_tok = source.nextToken(temp, 64, error.InvalidRegistrationSnapshot) catch |err|
                return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidRegistrationSnapshot;
            const raw_num = switch (ver_tok) {
                .number => |s| s,
                .allocated_number => |s| s,
                else => return error.InvalidRegistrationSnapshot,
            };
            if ((parseStrictInt(raw_num) orelse return error.InvalidRegistrationSnapshot) != 1)
                return error.InvalidRegistrationSnapshot;
            saw_version = true;
        } else if (std.mem.eql(u8, raw_key, "profiles")) {
            const arr_tok = source.nextToken(temp, 64, error.InvalidRegistrationSnapshot) catch |err|
                return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidRegistrationSnapshot;
            if (arr_tok != .array_begin) return error.InvalidRegistrationSnapshot;
            saw_profiles = true;
            while (true) {
                const elem_tok = source.nextToken(temp, max_registration_bytes, error.InvalidRegistrationEntry) catch |err|
                    return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidRegistrationEntry;
                switch (elem_tok) {
                    .array_end => break,
                    .object_begin => {},
                    else => return error.InvalidRegistrationEntry,
                }
                const decoded = streamRegistrationObject(temp, &source, .{
                    .base_depth = 2,
                    .mode = .decode_snapshot_entry,
                }) catch |err|
                    return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidRegistrationEntry;
                for (profiles_list.items) |p| {
                    if (std.mem.eql(u8, p.browser, decoded.browser)) return error.DuplicateBrowser;
                }
                var tokens: [token_count]Token = undefined;
                var filled: usize = 0;
                errdefer for (tokens[0..filled]) |tok| {
                    out_allocator.free(tok.name);
                    out_allocator.free(tok.id);
                    out_allocator.free(tok.class);
                };
                for (decoded.tokens, &tokens) |tok, *token| {
                    const owned_name = try out_allocator.dupe(u8, tok.name);
                    errdefer out_allocator.free(owned_name);
                    const owned_id = try out_allocator.dupe(u8, tok.id);
                    errdefer out_allocator.free(owned_id);
                    const owned_class = try out_allocator.dupe(u8, tok.class);
                    token.* = .{
                        .name = owned_name,
                        .id = owned_id,
                        .class = owned_class,
                        .type = tok.type,
                    };
                    filled += 1;
                }
                const owned_browser = try out_allocator.dupe(u8, decoded.browser);
                errdefer out_allocator.free(owned_browser);
                try profiles_list.append(out_allocator, .{
                    .browser = owned_browser,
                    .tokens = tokens,
                });
            }
        } else {
            return error.InvalidRegistrationSnapshot;
        }
    }
    if (!saw_version or !saw_profiles) return error.InvalidRegistrationSnapshot;
    const eof = source.nextToken(temp, 64, error.InvalidRegistrationSnapshot) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidRegistrationSnapshot;
    if (eof != .end_of_document) return error.InvalidRegistrationSnapshot;
    return profiles_list.toOwnedSlice(out_allocator);
}

test "reaction domain validates control types, unique tokens, and aliases" {
    const t = std.testing;
    try t.expect(validControlType(50000));
    try t.expect(validControlType(50040));
    try t.expect(!validControlType(49999));
    try t.expect(!validControlType(50041));
    try t.expect(validKind(1) and validKind(kind_count) and !validKind(0) and !validKind(kind_count + 1));
    try t.expect(validSlot(0) and validSlot(spec_constants.max_shortcut_slot) and !validSlot(spec_constants.max_shortcut_slot + 1));

    var tokens = [_]Token{
        .{ .name = "ハート", .id = "", .class = "", .type = 50000 },
        .{ .name = "😀", .id = "", .class = "", .type = 50000 },
        .{ .name = "お祝い", .id = "", .class = "", .type = 50000 },
        .{ .name = "wow!", .id = "", .class = "", .type = 50000 },
        .{ .name = "100 points", .id = "", .class = "", .type = 50000 },
    };
    try t.expect(validTokens(tokens));
    for (tokens, 0..) |token, kind| try t.expect(aliasMatches(token, kind));
    tokens[4].name = "ハート";
    try t.expect(!validTokens(tokens));
}

test "streaming registration validator enforces schema, duplicates, nesting, NULs, and consistent canonical byte limits" {
    const t = std.testing;
    const valid_json =
        \\{"browser":"brave","extra":1.2500,"tokens":[
        \\{"name":"A\/B","id":"","class":"","type":50000},
        \\{"name":"2","id":"","class":"","type":50000},
        \\{"name":"3","id":"","class":"","type":50000},
        \\{"name":"4","id":"","class":"","type":50000},
        \\{"name":"5","id":"","class":"","type":50000}]}
    ;
    const canonical = try canonicalizeRegistrationWithoutBrowser(t.allocator, valid_json);
    defer {
        t.allocator.free(canonical.browser);
        t.allocator.free(canonical.stored_payload_json);
    }
    try t.expectEqualStrings("brave", canonical.browser);
    try t.expect(std.mem.indexOf(u8, canonical.stored_payload_json, "\"browser\"") == null);
    try t.expect(std.mem.indexOf(u8, canonical.stored_payload_json, "\"extra\":1.2500") != null);
    try t.expect(std.mem.indexOf(u8, canonical.stored_payload_json, "\"A/B\"") != null);

    // Hydrated length must match hydrateCanonicalStoredPayload and streamHydrateStored identically.
    const fast_hydrated = try hydrateCanonicalStoredPayload(t.allocator, canonical.stored_payload_json, canonical.browser);
    defer t.allocator.free(fast_hydrated);
    var stream_arena = std.heap.ArenaAllocator.init(t.allocator);
    defer stream_arena.deinit();
    const stream_hydrated = try streamHydrateStored(stream_arena.allocator(), canonical.stored_payload_json, canonical.browser);
    try t.expectEqualStrings(stream_hydrated, fast_hydrated);
    try t.expectEqual(canonical.hydrated_len, fast_hydrated.len);

    // Pretty-printed DB5 stored JSON exceeding raw 8192 bytes due to whitespace must agree between validateStoredRegistrationSlice and streamHydrateStored.
    var padded = std.Io.Writer.Allocating.init(t.allocator);
    defer padded.deinit();
    try padded.writer.writeAll(canonical.stored_payload_json[0 .. canonical.stored_payload_json.len - 1]);
    try padded.writer.splatByteAll(' ', max_registration_bytes);
    try padded.writer.writeByte('}');
    try validateStoredRegistrationSlice(t.allocator, padded.written(), "brave");
    const padded_hydrated = try streamHydrateStored(stream_arena.allocator(), padded.written(), "brave");
    try t.expectEqualStrings(stream_hydrated, padded_hydrated);

    // DOM-free canonicalJsonEql enforces nesting depth <= 64 and case-insensitive duplicate key rejection.
    try t.expect(try canonicalJsonEql(t.allocator, "{\"b\":1.2500,\"a\":1}", "{\"a\":1,\"b\":1.2500}"));
    try t.expect(!try canonicalJsonEql(t.allocator, "{\"b\":1.2500,\"a\":1}", "{\"a\":1,\"b\":1.25}"));
    try t.expect(!try canonicalJsonEql(t.allocator, "{\"a\":1,\"A\":2}", "{\"a\":1,\"A\":2}"));
    var deep: [140]u8 = undefined;
    @memset(deep[0..70], '[');
    @memset(deep[70..140], ']');
    try t.expect(!try canonicalJsonEql(t.allocator, &deep, &deep));

    // SliceSource.nextToken enforces max_len even on unescaped borrowed slices.
    {
        var sc = std.json.Scanner.initCompleteInput(t.allocator, "\"abcdefgh\"");
        defer sc.deinit();
        var src: SliceSource = .{ .scanner = &sc };
        try t.expectError(error.RegistrationTooLarge, src.nextToken(t.allocator, 4, error.RegistrationTooLarge));
    }

    const dup_json =
        \\{"browser":"brave","tokens":[
        \\{"name":"1","id":"","class":"","type":50000},
        \\{"name":"1","id":"","class":"","type":50000},
        \\{"name":"3","id":"","class":"","type":50000},
        \\{"name":"4","id":"","class":"","type":50000},
        \\{"name":"5","id":"","class":"","type":50000}]}
    ;
    try t.expectError(error.DuplicateReactionToken, canonicalizeRegistrationWithoutBrowser(t.allocator, dup_json));

    const float_type_json =
        \\{"browser":"brave","tokens":[
        \\{"name":"1","id":"","class":"","type":50000.0},
        \\{"name":"2","id":"","class":"","type":50000},
        \\{"name":"3","id":"","class":"","type":50000},
        \\{"name":"4","id":"","class":"","type":50000},
        \\{"name":"5","id":"","class":"","type":50000}]}
    ;
    try t.expectError(error.InvalidRegistration, canonicalizeRegistrationWithoutBrowser(t.allocator, float_type_json));

    const dup_key_json =
        \\{"browser":"brave","Browser":"edge","tokens":[
        \\{"name":"1","id":"","class":"","type":50000},
        \\{"name":"2","id":"","class":"","type":50000},
        \\{"name":"3","id":"","class":"","type":50000},
        \\{"name":"4","id":"","class":"","type":50000},
        \\{"name":"5","id":"","class":"","type":50000}]}
    ;
    try t.expectError(error.DuplicateJsonField, canonicalizeRegistrationWithoutBrowser(t.allocator, dup_key_json));

    const nul_json =
        \\{"browser":"brave","bad":"a\u0000b","tokens":[
        \\{"name":"1","id":"","class":"","type":50000},
        \\{"name":"2","id":"","class":"","type":50000},
        \\{"name":"3","id":"","class":"","type":50000},
        \\{"name":"4","id":"","class":"","type":50000},
        \\{"name":"5","id":"","class":"","type":50000}]}
    ;
    try t.expectError(error.InvalidJson, canonicalizeRegistrationWithoutBrowser(t.allocator, nul_json));
}
