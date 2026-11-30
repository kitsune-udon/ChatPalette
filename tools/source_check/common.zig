//! Shared AST, UTF-8, identifier decoding, path resolution, token span, and diagnostics helpers for `source_check` (v7).
const std = @import("std");

pub const Ast = std.zig.Ast;

pub const Diag = struct {
    writer: ?*std.Io.Writer = null,

    pub fn print(self: Diag, comptime fmt: []const u8, args: anytype) void {
        if (self.writer) |w| {
            w.print(fmt, args) catch {};
        } else {
            std.debug.print(fmt, args);
        }
    }
};

pub const TokenSpan = struct { first: Ast.TokenIndex, last: Ast.TokenIndex };

pub fn utf8(bytes: []const u8) !void {
    if (!std.unicode.utf8ValidateSlice(bytes) or std.mem.startsWith(u8, bytes, "\xef\xbb\xbf") or
        std.mem.indexOfScalar(u8, bytes, '\r') != null) return error.ExpectedUtf8LfWithoutBom;
}

pub fn checkUtf8(diag: Diag, path: []const u8, bytes: []const u8) !void {
    utf8(bytes) catch |err| {
        diag.print("{s}: {s}\n", .{ path, @errorName(err) });
        return err;
    };
}

pub fn reportAt(diag: Diag, tree: Ast, path: []const u8, token: Ast.TokenIndex, message: []const u8) void {
    const location = tree.tokenLocation(0, token);
    diag.print("{s}:{d}:{d} {s} {s}\n", .{ path, location.line + 1, location.column + 1, message, tree.tokenSlice(token) });
}

/// v7: Fully decodes a Zig identifier token including `@"..."` with `\x..` and `\u{..}` escape sequences
/// using `std.zig.string_literal.parseWrite` into a caller-provided stack buffer (zero heap alloc).
pub fn decodeIdentBuf(buf: []u8, raw: []const u8) []const u8 {
    if (raw.len < 3 or !std.mem.startsWith(u8, raw, "@\"") or raw[raw.len - 1] != '"') return raw;
    const inner = raw[2 .. raw.len - 1];
    if (std.mem.indexOfScalar(u8, inner, '\\') == null) return inner;
    var w = std.Io.Writer.fixed(buf);
    const res = std.zig.string_literal.parseWrite(&w, raw[1..]) catch return inner;
    return switch (res) {
        .success => w.buffered(),
        .failure => inner,
    };
}

/// v7: Allocates a decoded Zig identifier string (handling `@"..."` escapes) for hash map keys.
pub fn decodeIdentAlloc(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    if (raw.len < 3 or !std.mem.startsWith(u8, raw, "@\"") or raw[raw.len - 1] != '"') {
        return alloc.dupe(u8, raw);
    }
    const inner = raw[2 .. raw.len - 1];
    if (std.mem.indexOfScalar(u8, inner, '\\') == null) {
        return alloc.dupe(u8, inner);
    }
    return std.zig.string_literal.parseAlloc(alloc, raw[1..]) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return alloc.dupe(u8, inner),
    };
}

/// Strips arbitrary layers of parenthesized `.grouped_expression` wrappers.
pub fn unwrapGrouped(tree: Ast, initial: Ast.Node.Index) Ast.Node.Index {
    var cur = initial;
    while (tree.nodeTag(cur) == .grouped_expression) {
        cur = tree.nodeData(cur).node_and_token[0];
    }
    return cur;
}

/// Extracts the decoded receiver name of an identifier or field-access expression after unwrapping parentheses.
pub fn extractReceiver(buf: []u8, tree: Ast, initial: Ast.Node.Index) []const u8 {
    const node = unwrapGrouped(tree, initial);
    return switch (tree.nodeTag(node)) {
        .identifier => decodeIdentBuf(buf, tree.tokenSlice(tree.nodeMainToken(node))),
        .field_access => decodeIdentBuf(buf, tree.tokenSlice(tree.nodeData(node).node_and_token[1])),
        else => "",
    };
}

/// Normalizes backslashes to `/` and resolves `raw_input` relative to `directory` with forward slashes.
pub fn resolveRelativeImport(alloc: std.mem.Allocator, directory: []const u8, raw_input: []const u8) ![]u8 {
    const normalized = try alloc.dupe(u8, raw_input);
    defer alloc.free(normalized);
    std.mem.replaceScalar(u8, normalized, '\\', '/');
    const resolved = try std.fs.path.resolve(alloc, &.{ directory, normalized });
    std.mem.replaceScalar(u8, resolved, '\\', '/');
    return resolved;
}

pub fn isLiteralString(tree: Ast, node: Ast.Node.Index) bool {
    return switch (tree.nodeTag(node)) {
        .string_literal, .multiline_string_literal => true,
        .grouped_expression => isLiteralString(tree, tree.nodeData(node).node_and_token[0]),
        .array_cat => both: {
            const operands = tree.nodeData(node).node_and_node;
            break :both isLiteralString(tree, operands[0]) and isLiteralString(tree, operands[1]);
        },
        else => false,
    };
}

pub fn literalString(alloc: std.mem.Allocator, tree: Ast, node: Ast.Node.Index) !?[]u8 {
    return switch (tree.nodeTag(node)) {
        .string_literal => try std.zig.string_literal.parseAlloc(alloc, tree.tokenSlice(tree.nodeMainToken(node))),
        .multiline_string_literal => blk: {
            const first = tree.firstToken(node);
            const last = tree.lastToken(node);
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(alloc);
            var tok = first;
            while (tok <= last) : (tok += 1) {
                if (tree.tokenTag(tok) != .multiline_string_literal_line) continue;
                if (out.items.len != 0) try out.append(alloc, '\n');
                const slice = tree.tokenSlice(tok);
                const body = if (std.mem.startsWith(u8, slice, "\\\\")) slice[2..] else slice;
                try out.appendSlice(alloc, std.mem.trimEnd(u8, body, "\r\n"));
            }
            break :blk try out.toOwnedSlice(alloc);
        },
        .grouped_expression => literalString(alloc, tree, tree.nodeData(node).node_and_token[0]),
        .array_cat => combined: {
            const operands = tree.nodeData(node).node_and_node;
            const left = (try literalString(alloc, tree, operands[0])) orelse break :combined null;
            defer alloc.free(left);
            const right = (try literalString(alloc, tree, operands[1])) orelse break :combined null;
            defer alloc.free(right);
            break :combined try std.mem.concat(alloc, u8, &.{ left, right });
        },
        else => null,
    };
}

pub fn normalizeTokenSpans(spans: *std.ArrayList(TokenSpan)) void {
    if (spans.items.len <= 1) return;
    std.mem.sort(TokenSpan, spans.items, {}, struct {
        fn lessThan(_: void, a: TokenSpan, b: TokenSpan) bool {
            return if (a.first != b.first) a.first < b.first else a.last < b.last;
        }
    }.lessThan);
    var write: usize = 0;
    for (spans.items[1..]) |span| {
        if (span.first <= spans.items[write].last) {
            if (span.last > spans.items[write].last) spans.items[write].last = span.last;
        } else {
            write += 1;
            spans.items[write] = span;
        }
    }
    spans.items.len = write + 1;
}

pub fn inTokenSpans(spans: []const TokenSpan, token: Ast.TokenIndex) bool {
    var lo: usize = 0;
    var hi: usize = spans.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const span = spans[mid];
        if (token < span.first) {
            hi = mid;
        } else if (token > span.last) {
            lo = mid + 1;
        } else {
            return true;
        }
    }
    return false;
}
