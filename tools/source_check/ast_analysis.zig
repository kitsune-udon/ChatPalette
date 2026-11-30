//! Shared 1-pass `AstIndex`, fixpoint alias propagation, module-escape checking, and O(V+E) string-graph BFS reachability primitives for `source_check` (v13).
const std = @import("std");
const common = @import("common.zig");
const Ast = common.Ast;
const Diag = common.Diag;
const TokenSpan = common.TokenSpan;

pub const IndexedNode = struct {
    tok: Ast.TokenIndex,
    node: Ast.Node.Index,

    pub fn lessThan(_: void, a: IndexedNode, b: IndexedNode) bool {
        return a.tok < b.tok;
    }
};

pub fn sliceInSpan(sorted: []const IndexedNode, span: TokenSpan) []const IndexedNode {
    var lo: usize = 0;
    var hi: usize = sorted.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (sorted[mid].tok < span.first) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    const start = lo;
    hi = sorted.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (sorted[mid].tok <= span.last) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return sorted[start..lo];
}

/// v13: Single-pass per-file AST index shared across all `source_check` sub-checkers,
/// eliminating 15+ redundant full `0..tree.nodes.len` walks per checked Zig source file.
pub const AstIndex = struct {
    var_decls: []IndexedNode = &.{},
    calls: []IndexedNode = &.{},
    test_decls: []Ast.Node.Index = &.{},
    fn_decls: []Ast.Node.Index = &.{},
    imports: []Ast.Node.Index = &.{},
    bit_ors: []Ast.Node.Index = &.{},
    container_member_var_decls: std.AutoHashMapUnmanaged(Ast.Node.Index, void) = .empty,
    container_spans: []TokenSpan = &.{},

    pub fn init(alloc: std.mem.Allocator, tree: Ast) !AstIndex {
        var var_decls: std.ArrayList(IndexedNode) = .empty;
        errdefer var_decls.deinit(alloc);
        var calls: std.ArrayList(IndexedNode) = .empty;
        errdefer calls.deinit(alloc);
        var test_decls: std.ArrayList(Ast.Node.Index) = .empty;
        errdefer test_decls.deinit(alloc);
        var fn_decls: std.ArrayList(Ast.Node.Index) = .empty;
        errdefer fn_decls.deinit(alloc);
        var imports: std.ArrayList(Ast.Node.Index) = .empty;
        errdefer imports.deinit(alloc);
        var bit_ors: std.ArrayList(Ast.Node.Index) = .empty;
        errdefer bit_ors.deinit(alloc);
        var container_members: std.AutoHashMapUnmanaged(Ast.Node.Index, void) = .empty;
        errdefer container_members.deinit(alloc);
        var container_spans: std.ArrayList(TokenSpan) = .empty;
        errdefer container_spans.deinit(alloc);

        for (0..tree.nodes.len) |index| {
            const node: Ast.Node.Index = @enumFromInt(index);
            const tag = tree.nodeTag(node);
            const tok = tree.nodeMainToken(node);
            if (isVarDeclTag(tag)) {
                try var_decls.append(alloc, .{ .tok = tok, .node = node });
            } else if (isCallTag(tag)) {
                try calls.append(alloc, .{ .tok = tok, .node = node });
            } else if (isContainerDeclTag(tag)) {
                try container_spans.append(alloc, .{ .first = tree.firstToken(node), .last = tree.lastToken(node) });
                var cbuf: [2]Ast.Node.Index = undefined;
                if (tree.fullContainerDecl(&cbuf, node)) |container| {
                    for (container.ast.members) |member| {
                        if (isVarDeclTag(tree.nodeTag(member))) {
                            try container_members.put(alloc, member, {});
                        }
                    }
                }
            } else switch (tag) {
                .test_decl => try test_decls.append(alloc, node),
                .fn_decl => try fn_decls.append(alloc, node),
                .bit_or => try bit_ors.append(alloc, node),
                else => {},
            }
            if (tree.tokenTag(tok) == .builtin and std.mem.eql(u8, tree.tokenSlice(tok), "@import")) {
                try imports.append(alloc, node);
            }
        }
        std.mem.sort(IndexedNode, var_decls.items, {}, IndexedNode.lessThan);
        std.mem.sort(IndexedNode, calls.items, {}, IndexedNode.lessThan);
        common.normalizeTokenSpans(&container_spans);
        return .{
            .var_decls = try var_decls.toOwnedSlice(alloc),
            .calls = try calls.toOwnedSlice(alloc),
            .test_decls = try test_decls.toOwnedSlice(alloc),
            .fn_decls = try fn_decls.toOwnedSlice(alloc),
            .imports = try imports.toOwnedSlice(alloc),
            .bit_ors = try bit_ors.toOwnedSlice(alloc),
            .container_member_var_decls = container_members,
            .container_spans = try container_spans.toOwnedSlice(alloc),
        };
    }

    pub fn deinit(self: *AstIndex, alloc: std.mem.Allocator) void {
        alloc.free(self.var_decls);
        alloc.free(self.calls);
        alloc.free(self.test_decls);
        alloc.free(self.fn_decls);
        alloc.free(self.imports);
        alloc.free(self.bit_ors);
        self.container_member_var_decls.deinit(alloc);
        alloc.free(self.container_spans);
    }
};

/// Shared alias-collection helper over indexed `var_decls`, replacing duplicate AST alias loops.
pub fn collectAliasesFromVarDecls(
    alloc: std.mem.Allocator,
    tree: Ast,
    var_decls: []const IndexedNode,
    exclude_spans: []const TokenSpan,
    seed: ?[]const u8,
    match_ctx: ?*const anyopaque,
    match_init: *const fn (std.mem.Allocator, Ast, Ast.Node.Index, ?*const anyopaque) anyerror!bool,
    out_links: ?*std.ArrayList(AliasLink),
) !std.StringHashMapUnmanaged(void) {
    var aliases: std.StringHashMapUnmanaged(void) = .empty;
    errdefer deinitOwnedSet(alloc, &aliases);
    if (seed) |s| try putOwnedSet(alloc, &aliases, s);
    var local_links: std.ArrayList(AliasLink) = .empty;
    defer deinitAliasLinks(alloc, &local_links);
    const links_ptr = out_links orelse &local_links;
    var name_buf: [256]u8 = undefined;
    var src_buf: [256]u8 = undefined;

    for (var_decls) |entry| {
        if (exclude_spans.len != 0 and common.inTokenSpans(exclude_spans, entry.tok)) continue;
        const decl = tree.fullVarDecl(entry.node) orelse continue;
        const init_raw = decl.ast.init_node.unwrap() orelse continue;
        const name_tok = decl.ast.mut_token + 1;
        if (name_tok >= tree.tokens.len or tree.tokenTag(name_tok) != .identifier) continue;
        const var_name = common.decodeIdentBuf(&name_buf, tree.tokenSlice(name_tok));
        const init_node = common.unwrapGrouped(tree, init_raw);
        if (try match_init(alloc, tree, init_node, match_ctx)) {
            try putOwnedSet(alloc, &aliases, var_name);
        } else if (tree.nodeTag(init_node) == .identifier) {
            const src_name = common.decodeIdentBuf(&src_buf, tree.tokenSlice(tree.nodeMainToken(init_node)));
            try appendAliasLink(alloc, links_ptr, var_name, src_name);
        }
    }
    try propagateVoidSet(alloc, &aliases, links_ptr.items);
    return aliases;
}

pub const AliasLink = struct {
    dst: []u8,
    src: []u8,
};

pub fn deinitAliasLinks(alloc: std.mem.Allocator, links: *std.ArrayList(AliasLink)) void {
    for (links.items) |link| {
        alloc.free(link.dst);
        alloc.free(link.src);
    }
    links.deinit(alloc);
}

pub fn appendAliasLink(alloc: std.mem.Allocator, links: *std.ArrayList(AliasLink), dst: []const u8, src: []const u8) !void {
    const dst_copy = try alloc.dupe(u8, dst);
    errdefer alloc.free(dst_copy);
    const src_copy = try alloc.dupe(u8, src);
    errdefer alloc.free(src_copy);
    try links.append(alloc, .{ .dst = dst_copy, .src = src_copy });
}

pub fn putOwnedSet(alloc: std.mem.Allocator, set: *std.StringHashMapUnmanaged(void), name: []const u8) !void {
    if (set.contains(name)) return;
    const copy = try alloc.dupe(u8, name);
    errdefer alloc.free(copy);
    try set.put(alloc, copy, {});
}

pub fn deinitOwnedSet(alloc: std.mem.Allocator, set: *std.StringHashMapUnmanaged(void)) void {
    var it = set.keyIterator();
    while (it.next()) |k| alloc.free(k.*);
    set.deinit(alloc);
}

pub fn putOwnedValue(comptime V: type, alloc: std.mem.Allocator, map: *std.StringHashMapUnmanaged(V), name: []const u8, val: V) !void {
    if (map.contains(name)) return;
    const copy = try alloc.dupe(u8, name);
    errdefer alloc.free(copy);
    try map.put(alloc, copy, val);
}

pub fn deinitOwnedMap(comptime V: type, alloc: std.mem.Allocator, map: *std.StringHashMapUnmanaged(V)) void {
    var it = map.keyIterator();
    while (it.next()) |k| alloc.free(k.*);
    map.deinit(alloc);
}

/// Fixpoint closure over `dst = src` alias links for a set of owned identifier strings.
pub fn propagateVoidSet(alloc: std.mem.Allocator, set: *std.StringHashMapUnmanaged(void), links: []const AliasLink) !void {
    var changed = true;
    while (changed) {
        changed = false;
        for (links) |link| {
            if (set.contains(link.src) and !set.contains(link.dst)) {
                try putOwnedSet(alloc, set, link.dst);
                changed = true;
            }
        }
    }
}

/// Fixpoint closure over `dst = src` alias links for a value-typed map of owned identifier strings.
pub fn propagateValueMap(comptime V: type, alloc: std.mem.Allocator, map: *std.StringHashMapUnmanaged(V), links: []const AliasLink) !void {
    var changed = true;
    while (changed) {
        changed = false;
        for (links) |link| {
            if (map.get(link.src)) |val| {
                if (!map.contains(link.dst)) {
                    try putOwnedValue(V, alloc, map, link.dst, val);
                    changed = true;
                }
            }
        }
    }
}

pub const StringAdj = std.StringHashMapUnmanaged(std.ArrayList([]const u8));

pub fn addAdjEdge(alloc: std.mem.Allocator, adj: *StringAdj, from: []const u8, to: []const u8) !void {
    const gop = try adj.getOrPut(alloc, from);
    if (!gop.found_existing) gop.value_ptr.* = .empty;
    try gop.value_ptr.append(alloc, to);
}

pub fn deinitStringAdj(alloc: std.mem.Allocator, adj: *StringAdj) void {
    var it = adj.valueIterator();
    while (it.next()) |list| list.deinit(alloc);
    adj.deinit(alloc);
}

/// O(V+E) adjacency-list BFS returning the set of all nodes reachable from `seeds`.
pub fn bfsReachable(alloc: std.mem.Allocator, adj: *const StringAdj, seeds: []const []const u8) !std.StringHashMapUnmanaged(void) {
    var reachable = std.StringHashMapUnmanaged(void).empty;
    errdefer reachable.deinit(alloc);
    var queue: std.ArrayList([]const u8) = .empty;
    defer queue.deinit(alloc);
    for (seeds) |seed| {
        if (!reachable.contains(seed)) {
            try reachable.put(alloc, seed, {});
            try queue.append(alloc, seed);
        }
    }
    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const cur = queue.items[head];
        if (adj.get(cur)) |neighbors| {
            for (neighbors.items) |next| {
                if (!reachable.contains(next)) {
                    try reachable.put(alloc, next, {});
                    try queue.append(alloc, next);
                }
            }
        }
    }
    return reachable;
}

/// Returns true if a variable declaration node has a `pub` visibility keyword.
pub fn isPubVarDecl(tree: Ast, node: Ast.Node.Index) bool {
    const decl = tree.fullVarDecl(node) orelse return false;
    return decl.visib_token != null;
}

/// Returns true if `tag` is one of Zig AST's four variable declaration node tags.
pub fn isVarDeclTag(tag: Ast.Node.Tag) bool {
    return tag == .simple_var_decl or tag == .local_var_decl or tag == .global_var_decl or tag == .aligned_var_decl;
}

/// Returns true if `tag` is one of Zig AST's four call expression node tags.
pub fn isCallTag(tag: Ast.Node.Tag) bool {
    return tag == .call or tag == .call_one or tag == .call_comma or tag == .call_one_comma;
}

/// Returns true if `tag` is a nested container declaration (`struct` / `union` / `enum`).
pub fn isContainerDeclTag(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .container_decl,
        .container_decl_trailing,
        .container_decl_two,
        .container_decl_two_trailing,
        .container_decl_arg,
        .container_decl_arg_trailing,
        => true,
        else => false,
    };
}

/// Collects all `var_decl` nodes that are direct members of any nested `struct`/`union`/`enum` container.
pub fn collectContainerMemberVarDecls(alloc: std.mem.Allocator, tree: Ast) !std.AutoHashMapUnmanaged(Ast.Node.Index, void) {
    var members: std.AutoHashMapUnmanaged(Ast.Node.Index, void) = .empty;
    errdefer members.deinit(alloc);
    for (0..tree.nodes.len) |index| {
        const node: Ast.Node.Index = @enumFromInt(index);
        if (!isContainerDeclTag(tree.nodeTag(node))) continue;
        var buf: [2]Ast.Node.Index = undefined;
        const container = tree.fullContainerDecl(&buf, node) orelse continue;
        for (container.ast.members) |member| {
            if (isVarDeclTag(tree.nodeTag(member))) {
                try members.put(alloc, member, {});
            }
        }
    }
    return members;
}

fn isThisBuiltin(tree: Ast, initial: Ast.Node.Index) bool {
    const node = common.unwrapGrouped(tree, initial);
    const tok = tree.nodeMainToken(node);
    return tree.tokenTag(tok) == .builtin and std.mem.eql(u8, tree.tokenSlice(tok), "@This");
}

fn matchThisBuiltin(_: std.mem.Allocator, tree: Ast, init_node: Ast.Node.Index, _: ?*const anyopaque) anyerror!bool {
    return isThisBuiltin(tree, init_node);
}

fn collectThisAliases(alloc: std.mem.Allocator, tree: Ast, ast_index: *const AstIndex) !std.StringHashMapUnmanaged(void) {
    return collectAliasesFromVarDecls(alloc, tree, ast_index.var_decls, &.{}, null, null, matchThisBuiltin, null);
}

pub const ModuleEscapeConfig = struct {
    /// Target module name (when `directory == null`) or canonical resolved path (when `directory != null`).
    target: []const u8,
    directory: ?[]const u8 = null,
    primary_names: *const std.StringHashMapUnmanaged(void),
    /// Optional predicate identifying secondary (sub-namespace or function) aliases tracked alongside `primary_names`.
    is_secondary_name: ?*const fn (?*const anyopaque, []const u8) bool = null,
    /// Optional predicate identifying sub-namespace/member field names (e.g. `std.heap` or `test_mode.requireDesktop`)
    /// that cannot be re-exported, stored in nested containers, or passed as values.
    is_restricted_member_alias: ?*const fn ([]const u8) bool = null,
    /// When true, allows restricted member accesses (`tm.requireDesktop()`) and secondary aliases (`req()`)
    /// as direct call callees (`.call*`), while still blocking `@call`, tuples, returns, and `if` escapes.
    allow_restricted_direct_call: bool = false,
    /// v13: When true, bans referencing tracked modules/aliases/restricted members anywhere inside
    /// nested container declarations (`struct`/`union`/`enum`, closing `Fixture.setup()` bypasses).
    forbid_in_container_spans: bool = false,
    /// Optional token spans (e.g. `test {}` blocks) where `_ = @import(<target>);` discard statements are permitted.
    allow_discard_in_spans: []const TokenSpan = &.{},
    /// Optional strict single-member whitelist on primary module field accesses (e.g. `"GetTickCount64"`).
    only_allowed_member: ?[]const u8 = null,
    /// Optional preserved root-level `pub const <name> = ...` exemption (e.g. `win_api` in `src/worker/main.zig`).
    allow_root_pub_decl: ?[]const u8 = null,
    secondary_ctx: ?*const anyopaque = null,
    ignore_spans: []const TokenSpan = &.{},
    ast_index: ?*const AstIndex = null,
    violation_err: anyerror,
};

fn isTargetImport(alloc: std.mem.Allocator, tree: Ast, initial: Ast.Node.Index, target: []const u8, directory: ?[]const u8) !bool {
    const node = common.unwrapGrouped(tree, initial);
    const tok = tree.nodeMainToken(node);
    if (tree.tokenTag(tok) != .builtin or !std.mem.eql(u8, tree.tokenSlice(tok), "@import")) return false;
    var buf: [2]Ast.Node.Index = undefined;
    const args = tree.builtinCallParams(&buf, node) orelse return false;
    if (args.len != 1) return false;
    const raw = (try common.literalString(alloc, tree, args[0])) orelse return false;
    defer alloc.free(raw);
    if (directory) |dir| {
        const resolved = try common.resolveRelativeImport(alloc, dir, raw);
        defer alloc.free(resolved);
        return std.mem.eql(u8, resolved, target);
    }
    return std.mem.eql(u8, raw, target);
}

fn isTrackedName(cfg: ModuleEscapeConfig, name: []const u8) bool {
    if (cfg.primary_names.contains(name)) return true;
    if (cfg.is_secondary_name) |pred| return pred(cfg.secondary_ctx, name);
    return false;
}

/// v12 unified principle-based module/alias escape guard shared by `checkPureStdEscapes`,
/// `checkResolveDeadlineWinAbiCore`, `checkWorkerWinEscapes`, and `checkTestModeEscapes`:
/// - Bans `@This()` anywhere outside nested container declarations (blocks both `@This().<alias>` and
///   indirect `fn f() type { return @This(); } f().<alias>`).
/// - Bans `assign_destructure` (outside `ignore_spans`).
/// - Bans binding tracked modules/aliases/restricted members as `pub` (except `allow_root_pub_decl`
///   strictly at file root, never inside nested containers) or as direct members of any nested container.
/// - Requires every other reference to a tracked module, alias, or restricted `<primary>.<member>`
///   `.field_access` expression to appear strictly as direct LHS of `.field_access`, direct RHS of a
///   private non-container `var_decl`, direct callee of `.call*` (when `allow_restricted_direct_call`),
///   or `_ = @import(<target>)` inside `allow_discard_in_spans`.
pub fn checkModuleEscapes(
    alloc: std.mem.Allocator,
    tree: Ast,
    path: []const u8,
    cfg: ModuleEscapeConfig,
    diag: Diag,
) !void {
    var owned_index: ?AstIndex = if (cfg.ast_index == null) try AstIndex.init(alloc, tree) else null;
    defer if (owned_index) |*idx| idx.deinit(alloc);
    const idx: *const AstIndex = cfg.ast_index orelse &owned_index.?;
    const container_members = &idx.container_member_var_decls;
    const container_spans = idx.container_spans;
    var this_aliases = try collectThisAliases(alloc, tree, idx);
    defer deinitOwnedSet(alloc, &this_aliases);
    var allowed_tokens: std.AutoHashMapUnmanaged(Ast.TokenIndex, void) = .empty;
    defer allowed_tokens.deinit(alloc);
    var restricted_field_nodes: std.AutoHashMapUnmanaged(Ast.Node.Index, void) = .empty;
    defer restricted_field_nodes.deinit(alloc);
    var allowed_restricted_nodes: std.AutoHashMapUnmanaged(Ast.Node.Index, void) = .empty;
    defer allowed_restricted_nodes.deinit(alloc);

    var id_buf: [256]u8 = undefined;
    var field_buf: [256]u8 = undefined;
    var decl_name_buf: [256]u8 = undefined;
    var has_root_tracked_binding = false;
    for (tree.rootDecls()) |root_decl| {
        if (!isVarDeclTag(tree.nodeTag(root_decl))) continue;
        const decl = tree.fullVarDecl(root_decl) orelse continue;
        const name_tok = decl.ast.mut_token + 1;
        if (name_tok >= tree.tokens.len or tree.tokenTag(name_tok) != .identifier) continue;
        if (isTrackedName(cfg, common.decodeIdentBuf(&decl_name_buf, tree.tokenSlice(name_tok)))) {
            has_root_tracked_binding = true;
            break;
        }
    }

    for (0..tree.nodes.len) |index| {
        const node: Ast.Node.Index = @enumFromInt(index);
        const tag = tree.nodeTag(node);
        const node_tok = tree.nodeMainToken(node);
        const ignored = cfg.ignore_spans.len != 0 and common.inTokenSpans(cfg.ignore_spans, node_tok);
        // v12: Ban file-root `@This()` (outside nested container declarations) whenever the file binds
        // a tracked module/alias at file root, closing indirect `fn f() type { return @This(); }` escapes
        // while allowing file-as-struct modules that only reference the target inside `test {}` blocks.
        if (!ignored and has_root_tracked_binding and isThisBuiltin(tree, node) and !common.inTokenSpans(container_spans, node_tok)) {
            common.reportAt(diag, tree, path, node_tok, @errorName(cfg.violation_err));
            return cfg.violation_err;
        }
        if (tag == .assign and cfg.allow_discard_in_spans.len != 0 and common.inTokenSpans(cfg.allow_discard_in_spans, node_tok)) {
            const pair = tree.nodeData(node).node_and_node;
            const lhs = common.unwrapGrouped(tree, pair[0]);
            const rhs = common.unwrapGrouped(tree, pair[1]);
            if (tree.nodeTag(lhs) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(lhs)), "_") and
                try isTargetImport(alloc, tree, rhs, cfg.target, cfg.directory))
            {
                try allowed_tokens.put(alloc, tree.nodeMainToken(rhs), {});
            }
        }
        if (cfg.allow_restricted_direct_call and isCallTag(tag)) {
            var call_buf: [1]Ast.Node.Index = undefined;
            if (tree.fullCall(&call_buf, node)) |call| {
                const fn_expr = common.unwrapGrouped(tree, call.ast.fn_expr);
                if (tree.nodeTag(fn_expr) == .field_access) {
                    try allowed_restricted_nodes.put(alloc, fn_expr, {});
                } else if (tree.nodeTag(fn_expr) == .identifier) {
                    const name = common.decodeIdentBuf(&id_buf, tree.tokenSlice(tree.nodeMainToken(fn_expr)));
                    if (cfg.is_secondary_name) |pred| {
                        if (pred(cfg.secondary_ctx, name)) {
                            try allowed_tokens.put(alloc, tree.nodeMainToken(fn_expr), {});
                        }
                    }
                }
            }
        }
        if (tag == .assign_destructure and !ignored) {
            const ad = tree.assignDestructure(node);
            const rhs_first = tree.firstToken(ad.ast.value_expr);
            const rhs_last = tree.lastToken(ad.ast.value_expr);
            var rhs_tok = rhs_first;
            while (rhs_tok <= rhs_last and rhs_tok < tree.tokens.len) : (rhs_tok += 1) {
                const ttag = tree.tokenTag(rhs_tok);
                if (ttag == .identifier and isTrackedName(cfg, common.decodeIdentBuf(&id_buf, tree.tokenSlice(rhs_tok)))) {
                    common.reportAt(diag, tree, path, node_tok, @errorName(cfg.violation_err));
                    return cfg.violation_err;
                }
                if (ttag == .builtin and std.mem.eql(u8, tree.tokenSlice(rhs_tok), "@import")) {
                    common.reportAt(diag, tree, path, node_tok, @errorName(cfg.violation_err));
                    return cfg.violation_err;
                }
            }
        }
        if (tag == .field_access) {
            const pair = tree.nodeData(node).node_and_token;
            const lhs = common.unwrapGrouped(tree, pair[0]);
            const member = common.decodeIdentBuf(&field_buf, tree.tokenSlice(pair[1]));
            // Block `@This().<tracked>` or `ThisAlias.<tracked>` escaping module aliases through field access.
            if (!ignored and isTrackedName(cfg, member)) {
                const lhs_is_this = isThisBuiltin(tree, lhs) or
                    (tree.nodeTag(lhs) == .identifier and this_aliases.contains(common.decodeIdentBuf(&id_buf, tree.tokenSlice(tree.nodeMainToken(lhs)))));
                if (lhs_is_this) {
                    common.reportAt(diag, tree, path, pair[1], @errorName(cfg.violation_err));
                    return cfg.violation_err;
                }
            }
            const lhs_is_primary = (try isTargetImport(alloc, tree, lhs, cfg.target, cfg.directory)) or
                (tree.nodeTag(lhs) == .identifier and cfg.primary_names.contains(common.decodeIdentBuf(&id_buf, tree.tokenSlice(tree.nodeMainToken(lhs)))));
            const lhs_is_secondary = !lhs_is_primary and tree.nodeTag(lhs) == .identifier and
                isTrackedName(cfg, common.decodeIdentBuf(&id_buf, tree.tokenSlice(tree.nodeMainToken(lhs))));
            if (lhs_is_primary) {
                if (cfg.only_allowed_member) |only| {
                    if (!ignored and !std.mem.eql(u8, member, only)) {
                        common.reportAt(diag, tree, path, pair[1], @errorName(cfg.violation_err));
                        return cfg.violation_err;
                    }
                }
                try allowed_tokens.put(alloc, tree.nodeMainToken(lhs), {});
                if (cfg.is_restricted_member_alias) |is_restricted| {
                    if (is_restricted(member)) {
                        try restricted_field_nodes.put(alloc, node, {});
                    }
                }
            } else if (lhs_is_secondary) {
                try allowed_tokens.put(alloc, tree.nodeMainToken(lhs), {});
            } else if (cfg.is_restricted_member_alias != null and tree.nodeTag(lhs) == .field_access) {
                // `lhs` is directly consumed as the base of an outer `.field_access` (e.g. `std.heap.ArenaAllocator`).
                try allowed_restricted_nodes.put(alloc, lhs, {});
            }
        } else if (isVarDeclTag(tag)) {
            const decl = tree.fullVarDecl(node) orelse continue;
            const init_raw = decl.ast.init_node.unwrap() orelse continue;
            const init_node = common.unwrapGrouped(tree, init_raw);
            const is_pub = isPubVarDecl(tree, node);
            const is_container_member = container_members.contains(node);
            const name_tok = decl.ast.mut_token + 1;
            const decl_name = if (name_tok < tree.tokens.len and tree.tokenTag(name_tok) == .identifier)
                common.decodeIdentBuf(&decl_name_buf, tree.tokenSlice(name_tok))
            else
                "";
            const is_allowed_pub = !is_container_member and cfg.allow_root_pub_decl != null and
                std.mem.eql(u8, decl_name, cfg.allow_root_pub_decl.?);
            const forbid_binding = !ignored and !is_allowed_pub and (is_container_member or is_pub);

            const rhs_is_tracked = (try isTargetImport(alloc, tree, init_node, cfg.target, cfg.directory)) or
                (tree.nodeTag(init_node) == .identifier and isTrackedName(cfg, common.decodeIdentBuf(&id_buf, tree.tokenSlice(tree.nodeMainToken(init_node)))));
            if (rhs_is_tracked) {
                if (forbid_binding) {
                    common.reportAt(diag, tree, path, tree.nodeMainToken(init_node), @errorName(cfg.violation_err));
                    return cfg.violation_err;
                }
                try allowed_tokens.put(alloc, tree.nodeMainToken(init_node), {});
            } else if (cfg.is_restricted_member_alias != null and tree.nodeTag(init_node) == .field_access) {
                const pair = tree.nodeData(init_node).node_and_token;
                const field = common.decodeIdentBuf(&field_buf, tree.tokenSlice(pair[1]));
                const base = common.unwrapGrouped(tree, pair[0]);
                const base_is_primary = (try isTargetImport(alloc, tree, base, cfg.target, cfg.directory)) or
                    (tree.nodeTag(base) == .identifier and cfg.primary_names.contains(common.decodeIdentBuf(&id_buf, tree.tokenSlice(tree.nodeMainToken(base)))));
                if (base_is_primary and cfg.is_restricted_member_alias.?(field)) {
                    if (forbid_binding) {
                        common.reportAt(diag, tree, path, pair[1], @errorName(cfg.violation_err));
                        return cfg.violation_err;
                    }
                    try allowed_restricted_nodes.put(alloc, init_node, {});
                }
            }
        }
    }

    for (0..tree.nodes.len) |index| {
        const node: Ast.Node.Index = @enumFromInt(index);
        const tok = tree.nodeMainToken(node);
        if (cfg.ignore_spans.len != 0 and common.inTokenSpans(cfg.ignore_spans, tok)) continue;
        const is_tracked = (tree.nodeTag(node) == .identifier and isTrackedName(cfg, common.decodeIdentBuf(&id_buf, tree.tokenSlice(tok)))) or
            (tree.tokenTag(tok) == .builtin and try isTargetImport(alloc, tree, node, cfg.target, cfg.directory));
        if (cfg.forbid_in_container_spans and (is_tracked or restricted_field_nodes.contains(node)) and common.inTokenSpans(container_spans, tok)) {
            common.reportAt(diag, tree, path, tok, @errorName(cfg.violation_err));
            return cfg.violation_err;
        }
        if (is_tracked and !allowed_tokens.contains(tok)) {
            common.reportAt(diag, tree, path, tok, @errorName(cfg.violation_err));
            return cfg.violation_err;
        }
        if (restricted_field_nodes.contains(node) and !allowed_restricted_nodes.contains(node)) {
            common.reportAt(diag, tree, path, tree.nodeData(node).node_and_token[1], @errorName(cfg.violation_err));
            return cfg.violation_err;
        }
    }
}
