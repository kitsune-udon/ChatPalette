//! Desktop UI architecture rules, modal API confinement, `@field` guard, desktop test guard, and forbidden runtime symbols (v12).
const std = @import("std");
const common = @import("common.zig");
const ast_analysis = @import("ast_analysis.zig");
const Ast = common.Ast;
const Diag = common.Diag;
const TokenSpan = common.TokenSpan;

pub const UiScreenFlags = struct {
    registers_window_class: bool = false,
    creates_window: bool = false,
    has_top_level_style: bool = false,
    has_layout_import: bool = false,
    has_window_shell_import: bool = false,
    has_layout_primitive: bool = false,
    has_clip_children: bool = false,
    has_window_shell: bool = false,
    has_handle_common_call: bool = false,

    pub fn recordField(self: *UiScreenFlags, raw_name: []const u8, check_ui_screen: bool) void {
        if (!check_ui_screen) return;
        var buf: [256]u8 = undefined;
        const name = common.decodeIdentBuf(&buf, raw_name);
        if (std.mem.eql(u8, name, "RegisterClassW") or std.mem.eql(u8, name, "RegisterClassExW") or
            std.mem.eql(u8, name, "RegisterClassA") or std.mem.eql(u8, name, "RegisterClassExA") or
            std.mem.eql(u8, name, "registerClass"))
            self.registers_window_class = true;
        if (std.mem.eql(u8, name, "CreateWindowExW") or std.mem.eql(u8, name, "CreateWindowW") or
            std.mem.eql(u8, name, "CreateWindowExA") or std.mem.eql(u8, name, "CreateWindowA") or
            std.mem.eql(u8, name, "CreateDialogParamW") or std.mem.eql(u8, name, "CreateDialogIndirectParamW") or
            std.mem.eql(u8, name, "CreateDialogParamA") or std.mem.eql(u8, name, "CreateDialogIndirectParamA") or
            std.mem.eql(u8, name, "createTopLevel") or std.mem.eql(u8, name, "createOwnedDialog"))
            self.creates_window = true;
        if (std.mem.eql(u8, name, "WS_OVERLAPPED") or std.mem.eql(u8, name, "WS_OVERLAPPEDWINDOW") or
            std.mem.eql(u8, name, "WS_POPUP") or std.mem.eql(u8, name, "ws_popup") or
            std.mem.eql(u8, name, "WS_CAPTION") or std.mem.eql(u8, name, "WS_DLGFRAME") or
            std.mem.eql(u8, name, "createTopLevel") or std.mem.eql(u8, name, "createOwnedDialog"))
            self.has_top_level_style = true;
        if (std.mem.eql(u8, name, "VStack") or std.mem.eql(u8, name, "HStack") or std.mem.eql(u8, name, "Metrics")) self.has_layout_primitive = true;
        if (std.mem.eql(u8, name, "WS_CLIPCHILDREN") or std.mem.eql(u8, name, "createTopLevel")) self.has_clip_children = true;
        if (std.mem.eql(u8, name, "WindowShell")) self.has_window_shell = true;
    }

    pub fn recordIdentifier(self: *UiScreenFlags, raw_name: []const u8, check_ui_screen: bool) void {
        if (!check_ui_screen) return;
        var buf: [256]u8 = undefined;
        const name = common.decodeIdentBuf(&buf, raw_name);
        if (std.mem.eql(u8, name, "WindowShell")) self.has_window_shell = true;
    }

    /// v8: Detects direct `extern "user32" fn RegisterClassW` / `CreateWindowExW` / `CreateDialogParamW` declarations.
    pub fn recordFnDecl(self: *UiScreenFlags, tree: Ast, node: Ast.Node.Index, check_ui_screen: bool) void {
        if (!check_ui_screen) return;
        const fn_tok = tree.nodeMainToken(node);
        if (fn_tok + 1 >= tree.tokens.len or tree.tokenTag(fn_tok + 1) != .identifier) return;
        self.recordField(tree.tokenSlice(fn_tok + 1), true);
    }

    pub fn recordCall(self: *UiScreenFlags, tree: Ast, node: Ast.Node.Index, check_ui_screen: bool) void {
        if (!check_ui_screen) return;
        var buf: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buf, node) orelse return;
        const fn_expr = common.unwrapGrouped(tree, call.ast.fn_expr);
        if (tree.nodeTag(fn_expr) != .field_access) return;
        const pair = tree.nodeData(fn_expr).node_and_token;
        var method_buf: [256]u8 = undefined;
        if (!std.mem.eql(u8, common.decodeIdentBuf(&method_buf, tree.tokenSlice(pair[1])), "handleCommon")) return;
        // Require calling `.handleCommon(...)` on a `shell` receiver (e.g. `self.shell.handleCommon(...)`).
        var recv_buf: [256]u8 = undefined;
        const receiver_name = common.extractReceiver(&recv_buf, tree, pair[0]);
        if (std.mem.eql(u8, receiver_name, "shell")) {
            self.has_handle_common_call = true;
        }
    }

    pub fn validate(self: UiScreenFlags, path: []const u8, check_ui_screen: bool, diag: Diag) !void {
        const is_top_level_screen = self.registers_window_class or (self.creates_window and self.has_top_level_style);
        if (check_ui_screen and is_top_level_screen and
            (!self.has_layout_import or !self.has_window_shell_import or !self.has_layout_primitive or !self.has_clip_children or !self.has_window_shell or !self.has_handle_common_call))
        {
            diag.print("{s}: UI architecture guard failed (layout={any} shell_import={any} primitive={any} clip={any} shell={any} handleCommon={any})\n", .{
                path, self.has_layout_import, self.has_window_shell_import, self.has_layout_primitive, self.has_clip_children, self.has_window_shell, self.has_handle_common_call,
            });
            return error.UiArchitectureRuleViolation;
        }
    }
};

fn unwrapStyleOperand(tree: Ast, initial: Ast.Node.Index) Ast.Node.Index {
    var cur = initial;
    while (true) {
        cur = common.unwrapGrouped(tree, cur);
        const tok = tree.nodeMainToken(cur);
        if (tree.tokenTag(tok) == .builtin and std.mem.eql(u8, tree.tokenSlice(tok), "@as")) {
            var buf: [2]Ast.Node.Index = undefined;
            if (tree.builtinCallParams(&buf, cur)) |args| {
                if (args.len == 2) {
                    cur = args[1];
                    continue;
                }
            }
        }
        return cur;
    }
}

const WsFlag = enum { child, clip };
const WsFlagMatch = struct { tok: Ast.TokenIndex, kind: WsFlag };

fn wsFlagMatch(alloc: std.mem.Allocator, tree: Ast, node: Ast.Node.Index) !?WsFlagMatch {
    var buf: [256]u8 = undefined;
    switch (tree.nodeTag(node)) {
        .field_access => {
            const tok = tree.nodeData(node).node_and_token[1];
            const name = common.decodeIdentBuf(&buf, tree.tokenSlice(tok));
            if (std.mem.eql(u8, name, "WS_CHILD")) return .{ .tok = tok, .kind = .child };
            if (std.mem.eql(u8, name, "WS_CLIPSIBLINGS")) return .{ .tok = tok, .kind = .clip };
            return null;
        },
        .identifier => {
            const tok = tree.nodeMainToken(node);
            const name = common.decodeIdentBuf(&buf, tree.tokenSlice(tok));
            if (std.mem.eql(u8, name, "WS_CHILD")) return .{ .tok = tok, .kind = .child };
            if (std.mem.eql(u8, name, "WS_CLIPSIBLINGS")) return .{ .tok = tok, .kind = .clip };
            return null;
        },
        else => {
            const tok = tree.nodeMainToken(node);
            if (tree.tokenTag(tok) != .builtin or !std.mem.eql(u8, tree.tokenSlice(tok), "@field")) return null;
            var fbuf: [2]Ast.Node.Index = undefined;
            const args = tree.builtinCallParams(&fbuf, node) orelse return null;
            if (args.len != 2) return null;
            const name = (try common.literalString(alloc, tree, args[1])) orelse return null;
            defer alloc.free(name);
            if (std.mem.eql(u8, name, "WS_CHILD")) return .{ .tok = tok, .kind = .child };
            if (std.mem.eql(u8, name, "WS_CLIPSIBLINGS")) return .{ .tok = tok, .kind = .clip };
            return null;
        },
    }
}

/// v13: O(N) AST check using `AstIndex.bit_ors` ensuring every non-test `WS_CHILD` style operand
/// (including `@field(..., "WS_CHILD")`) in `src/desktop/` is directly combined via `.bit_or` / `@as` with `WS_CLIPSIBLINGS`.
pub fn checkChildClipSiblings(
    alloc: std.mem.Allocator,
    tree: Ast,
    ast_index: *const ast_analysis.AstIndex,
    path: []const u8,
    test_spans: []const TokenSpan,
    diag: Diag,
) !void {
    const node_count = tree.nodes.len;
    if (node_count == 0) return;

    var child_of_bitor = try std.DynamicBitSetUnmanaged.initEmpty(alloc, node_count);
    defer child_of_bitor.deinit(alloc);
    for (ast_index.bit_ors) |node| {
        const pair = tree.nodeData(node).node_and_node;
        const lhs = unwrapStyleOperand(tree, pair[0]);
        const rhs = unwrapStyleOperand(tree, pair[1]);
        if (tree.nodeTag(lhs) == .bit_or) child_of_bitor.set(@intFromEnum(lhs));
        if (tree.nodeTag(rhs) == .bit_or) child_of_bitor.set(@intFromEnum(rhs));
    }

    var paired_nodes = try std.DynamicBitSetUnmanaged.initEmpty(alloc, node_count);
    defer paired_nodes.deinit(alloc);
    var stack: std.ArrayList(Ast.Node.Index) = .empty;
    defer stack.deinit(alloc);
    var ws_children: std.ArrayList(usize) = .empty;
    defer ws_children.deinit(alloc);

    for (ast_index.bit_ors) |root| {
        if (child_of_bitor.isSet(@intFromEnum(root))) continue;
        stack.clearRetainingCapacity();
        ws_children.clearRetainingCapacity();
        var has_clip = false;
        try stack.append(alloc, root);
        while (stack.pop()) |cur_raw| {
            const cur = unwrapStyleOperand(tree, cur_raw);
            if (tree.nodeTag(cur) == .bit_or) {
                const pair = tree.nodeData(cur).node_and_node;
                try stack.append(alloc, pair[0]);
                try stack.append(alloc, pair[1]);
                continue;
            }
            const flag = (try wsFlagMatch(alloc, tree, cur)) orelse continue;
            switch (flag.kind) {
                .child => try ws_children.append(alloc, @intFromEnum(cur)),
                .clip => has_clip = true,
            }
        }
        if (has_clip) {
            for (ws_children.items) |child_idx| paired_nodes.set(child_idx);
        }
    }

    for (0..node_count) |index| {
        const node: Ast.Node.Index = @enumFromInt(index);
        const flag = (try wsFlagMatch(alloc, tree, node)) orelse continue;
        if (flag.kind != .child) continue;
        if (common.inTokenSpans(test_spans, flag.tok)) continue;
        if (!paired_nodes.isSet(index)) {
            common.reportAt(diag, tree, path, flag.tok, "child control missing WS_CLIPSIBLINGS");
            return error.UiArchitectureRuleViolation;
        }
    }
}

fn isTestModeImport(alloc: std.mem.Allocator, tree: Ast, initial: Ast.Node.Index) !bool {
    const node = common.unwrapGrouped(tree, initial);
    const tok = tree.nodeMainToken(node);
    if (tree.tokenTag(tok) != .builtin or !std.mem.eql(u8, tree.tokenSlice(tok), "@import")) return false;
    var buf: [2]Ast.Node.Index = undefined;
    const args = tree.builtinCallParams(&buf, node) orelse return false;
    if (args.len != 1) return false;
    const raw = (try common.literalString(alloc, tree, args[0])) orelse return false;
    defer alloc.free(raw);
    std.mem.replaceScalar(u8, raw, '\\', '/');
    return std.mem.eql(u8, raw, "test_mode.zig") or std.mem.endsWith(u8, raw, "/test_mode.zig");
}

fn isTestModeExpr(
    alloc: std.mem.Allocator,
    tree: Ast,
    initial: Ast.Node.Index,
    file_tm: *const std.StringHashMapUnmanaged(void),
    local_tm: ?*const std.StringHashMapUnmanaged(void),
) !bool {
    const node = common.unwrapGrouped(tree, initial);
    if (try isTestModeImport(alloc, tree, node)) return true;
    var recv_buf: [256]u8 = undefined;
    const name = common.extractReceiver(&recv_buf, tree, node);
    if (name.len == 0) return false;
    if (local_tm) |lt| if (lt.contains(name)) return true;
    return file_tm.contains(name);
}

fn isTestModeMethodFieldBuiltin(
    alloc: std.mem.Allocator,
    tree: Ast,
    initial: Ast.Node.Index,
    file_tm: *const std.StringHashMapUnmanaged(void),
    local_tm: ?*const std.StringHashMapUnmanaged(void),
    method_name: []const u8,
    allow_dynamic_match: bool,
) !bool {
    const node = common.unwrapGrouped(tree, initial);
    const tok = tree.nodeMainToken(node);
    if (tree.tokenTag(tok) != .builtin or !std.mem.eql(u8, tree.tokenSlice(tok), "@field")) return false;
    var buf: [2]Ast.Node.Index = undefined;
    const args = tree.builtinCallParams(&buf, node) orelse return false;
    if (args.len != 2) return false;
    if (!try isTestModeExpr(alloc, tree, args[0], file_tm, local_tm)) return false;
    const field_name = (try common.literalString(alloc, tree, args[1])) orelse return allow_dynamic_match;
    defer alloc.free(field_name);
    return std.mem.eql(u8, field_name, method_name);
}

fn isTestModeMethodValueExpr(
    alloc: std.mem.Allocator,
    tree: Ast,
    initial: Ast.Node.Index,
    file_tm: *const std.StringHashMapUnmanaged(void),
    local_tm: ?*const std.StringHashMapUnmanaged(void),
    method_name: []const u8,
    allow_dynamic_field: bool,
) !bool {
    const node = common.unwrapGrouped(tree, initial);
    if (try isTestModeMethodFieldBuiltin(alloc, tree, node, file_tm, local_tm, method_name, allow_dynamic_field)) return true;
    if (tree.nodeTag(node) != .field_access) return false;
    const pair = tree.nodeData(node).node_and_token;
    var field_buf: [256]u8 = undefined;
    if (!std.mem.eql(u8, common.decodeIdentBuf(&field_buf, tree.tokenSlice(pair[1])), method_name)) return false;
    return isTestModeExpr(alloc, tree, pair[0], file_tm, local_tm);
}

const IndexedNode = ast_analysis.IndexedNode;
const sliceInSpan = ast_analysis.sliceInSpan;

fn isRestrictedTestModeMember(name: []const u8) bool {
    return std.mem.eql(u8, name, "requireDesktop") or std.mem.eql(u8, name, "requireHeadless");
}

fn isSecondaryReqName(ctx: ?*const anyopaque, name: []const u8) bool {
    const map: *const std.StringHashMapUnmanaged(void) = @ptrCast(@alignCast(ctx.?));
    return map.contains(name);
}

fn matchTestModeImport(alloc: std.mem.Allocator, tree: Ast, init_node: Ast.Node.Index, _: ?*const anyopaque) anyerror!bool {
    return isTestModeImport(alloc, tree, init_node);
}

/// v13: Principle-based protection for `src/desktop/test_mode.zig` using `ast_analysis.checkModuleEscapes`.
/// Protects BOTH `requireDesktop` and `requireHeadless`, bans `test_mode` references inside nested containers
/// (closing `Fixture.setup()` bypasses), and reuses `AstIndex` + shared `collectAliasesFromVarDecls`.
pub fn checkTestModeEscapes(
    alloc: std.mem.Allocator,
    tree: Ast,
    ast_index: *const ast_analysis.AstIndex,
    path: []const u8,
    directory: []const u8,
    test_spans: []const TokenSpan,
    diag: Diag,
) !void {
    var has_import = false;
    for (ast_index.imports) |node| {
        if (try isTestModeImport(alloc, tree, node)) {
            has_import = true;
            break;
        }
    }
    if (!has_import) return;

    var links: std.ArrayList(ast_analysis.AliasLink) = .empty;
    defer ast_analysis.deinitAliasLinks(alloc, &links);
    var tm_aliases = try ast_analysis.collectAliasesFromVarDecls(alloc, tree, ast_index.var_decls, &.{}, null, null, matchTestModeImport, &links);
    defer ast_analysis.deinitOwnedSet(alloc, &tm_aliases);
    var req_aliases: std.StringHashMapUnmanaged(void) = .empty;
    defer ast_analysis.deinitOwnedSet(alloc, &req_aliases);
    var name_buf: [256]u8 = undefined;

    for (ast_index.var_decls) |entry| {
        const decl = tree.fullVarDecl(entry.node) orelse continue;
        const init_raw = decl.ast.init_node.unwrap() orelse continue;
        const name_tok = decl.ast.mut_token + 1;
        if (name_tok >= tree.tokens.len or tree.tokenTag(name_tok) != .identifier) continue;
        if (try isTestModeMethodValueExpr(alloc, tree, init_raw, &tm_aliases, null, "requireDesktop", true) or
            try isTestModeMethodValueExpr(alloc, tree, init_raw, &tm_aliases, null, "requireHeadless", true))
        {
            try ast_analysis.putOwnedSet(alloc, &req_aliases, common.decodeIdentBuf(&name_buf, tree.tokenSlice(name_tok)));
        }
    }
    try ast_analysis.propagateVoidSet(alloc, &req_aliases, links.items);

    try ast_analysis.checkModuleEscapes(alloc, tree, path, .{
        .target = "src/desktop/test_mode.zig",
        .directory = directory,
        .primary_names = &tm_aliases,
        .is_secondary_name = isSecondaryReqName,
        .secondary_ctx = &req_aliases,
        .is_restricted_member_alias = isRestrictedTestModeMember,
        .allow_restricted_direct_call = true,
        .forbid_in_container_spans = true,
        .allow_discard_in_spans = test_spans,
        .ast_index = ast_index,
        .violation_err = error.DesktopTestGuardMismatch,
    }, diag);
}

pub const DesktopGuardContext = struct {
    has_test_mode_import: bool = false,
    test_mode_aliases: std.StringHashMapUnmanaged(void) = .empty,
    req_fn_aliases: std.StringHashMapUnmanaged(void) = .empty,
    headless_fn_aliases: std.StringHashMapUnmanaged(void) = .empty,
    helper_fns: std.StringHashMapUnmanaged(void) = .empty,
    headless_helper_fns: std.StringHashMapUnmanaged(void) = .empty,
    var_decls: []const IndexedNode = &.{},
    calls: []const IndexedNode = &.{},
    any_guard_tokens: []Ast.TokenIndex = &.{},
    any_headless_tokens: []Ast.TokenIndex = &.{},

    pub fn init(alloc: std.mem.Allocator, tree: Ast, ast_index: *const ast_analysis.AstIndex) !DesktopGuardContext {
        var ctx: DesktopGuardContext = .{};
        errdefer ctx.deinit(alloc);

        // Pass 0 (v13): Fast-path skip files that never import `test_mode.zig`, using `AstIndex.imports`.
        for (ast_index.imports) |node| {
            if (try isTestModeImport(alloc, tree, node)) {
                ctx.has_test_mode_import = true;
                break;
            }
        }
        if (!ctx.has_test_mode_import) return ctx;

        ctx.var_decls = ast_index.var_decls;
        ctx.calls = ast_index.calls;

        var body_spans: std.ArrayList(TokenSpan) = .empty;
        defer body_spans.deinit(alloc);
        const FnInfo = struct { name: []u8, span: TokenSpan };
        var file_fns: std.ArrayList(FnInfo) = .empty;
        defer {
            for (file_fns.items) |f| alloc.free(f.name);
            file_fns.deinit(alloc);
        }
        for (ast_index.fn_decls) |node| {
            const pair = tree.nodeData(node).node_and_node;
            const body_span: TokenSpan = .{ .first = tree.firstToken(pair[1]), .last = tree.lastToken(pair[1]) };
            try body_spans.append(alloc, body_span);
            const fn_tok = tree.nodeMainToken(pair[0]);
            if (fn_tok + 1 < tree.tokens.len and tree.tokenTag(fn_tok + 1) == .identifier) {
                const fn_name = try common.decodeIdentAlloc(alloc, tree.tokenSlice(fn_tok + 1));
                errdefer alloc.free(fn_name);
                try file_fns.append(alloc, .{ .name = fn_name, .span = body_span });
            }
        }
        for (ast_index.test_decls) |node| {
            const body = tree.nodeData(node).opt_token_and_node[1];
            try body_spans.append(alloc, .{ .first = tree.firstToken(body), .last = tree.lastToken(body) });
        }
        common.normalizeTokenSpans(&body_spans);

        var id_links: std.ArrayList(ast_analysis.AliasLink) = .empty;
        defer ast_analysis.deinitAliasLinks(alloc, &id_links);

        // Pass 1 (v13): shared file-level `test_mode.zig` alias collection.
        ctx.test_mode_aliases = try ast_analysis.collectAliasesFromVarDecls(
            alloc,
            tree,
            ctx.var_decls,
            body_spans.items,
            null,
            null,
            matchTestModeImport,
            &id_links,
        );

        // Pass 2 (v13): scan file-level `requireDesktop` and `requireHeadless` aliases.
        for (ctx.var_decls) |entry| {
            if (common.inTokenSpans(body_spans.items, entry.tok)) continue;
            const decl = tree.fullVarDecl(entry.node) orelse continue;
            const init_raw = decl.ast.init_node.unwrap() orelse continue;
            const name_tok = decl.ast.mut_token + 1;
            if (name_tok >= tree.tokens.len or tree.tokenTag(name_tok) != .identifier) continue;
            var name_buf: [256]u8 = undefined;
            const var_name = common.decodeIdentBuf(&name_buf, tree.tokenSlice(name_tok));
            if (try isTestModeMethodValueExpr(alloc, tree, init_raw, &ctx.test_mode_aliases, null, "requireDesktop", true)) {
                try ast_analysis.putOwnedSet(alloc, &ctx.req_fn_aliases, var_name);
            }
            if (try isTestModeMethodValueExpr(alloc, tree, init_raw, &ctx.test_mode_aliases, null, "requireHeadless", true)) {
                try ast_analysis.putOwnedSet(alloc, &ctx.headless_fn_aliases, var_name);
            }
        }
        try ast_analysis.propagateVoidSet(alloc, &ctx.req_fn_aliases, id_links.items);
        try ast_analysis.propagateVoidSet(alloc, &ctx.headless_fn_aliases, id_links.items);

        // Pass 3 (v13): identify intra-file helper functions invoking `requireDesktop` or `requireHeadless`.
        for (file_fns.items) |f| {
            if (try spanCallsTestModeMethod(alloc, tree, ctx.var_decls, ctx.calls, f.span, &ctx.test_mode_aliases, &ctx.req_fn_aliases, null, "requireDesktop")) {
                try ast_analysis.putOwnedSet(alloc, &ctx.helper_fns, f.name);
            }
            if (try spanCallsTestModeMethod(alloc, tree, ctx.var_decls, ctx.calls, f.span, &ctx.test_mode_aliases, &ctx.headless_fn_aliases, null, "requireHeadless")) {
                try ast_analysis.putOwnedSet(alloc, &ctx.headless_helper_fns, f.name);
            }
        }
        var fn_changed = true;
        while (fn_changed) {
            fn_changed = false;
            for (file_fns.items) |f| {
                if (!ctx.helper_fns.contains(f.name)) {
                    if (try spanCallsTestModeMethod(alloc, tree, ctx.var_decls, ctx.calls, f.span, &ctx.test_mode_aliases, &ctx.req_fn_aliases, &ctx.helper_fns, "requireDesktop")) {
                        try ast_analysis.putOwnedSet(alloc, &ctx.helper_fns, f.name);
                        fn_changed = true;
                    }
                }
                if (!ctx.headless_helper_fns.contains(f.name)) {
                    if (try spanCallsTestModeMethod(alloc, tree, ctx.var_decls, ctx.calls, f.span, &ctx.test_mode_aliases, &ctx.headless_fn_aliases, &ctx.headless_helper_fns, "requireHeadless")) {
                        try ast_analysis.putOwnedSet(alloc, &ctx.headless_helper_fns, f.name);
                        fn_changed = true;
                    }
                }
            }
        }
        try ast_analysis.propagateVoidSet(alloc, &ctx.helper_fns, id_links.items);
        try ast_analysis.propagateVoidSet(alloc, &ctx.headless_helper_fns, id_links.items);

        // Collect verified `requireDesktop` and `requireHeadless` call tokens anywhere in the file.
        var tokens: std.ArrayList(Ast.TokenIndex) = .empty;
        errdefer tokens.deinit(alloc);
        var headless_tokens: std.ArrayList(Ast.TokenIndex) = .empty;
        errdefer headless_tokens.deinit(alloc);
        for (ctx.calls) |entry| {
            if (try isVerifiedTestModeCall(alloc, tree, entry.node, &ctx.test_mode_aliases, &ctx.req_fn_aliases, null, null, &ctx.helper_fns, "requireDesktop", true)) {
                try tokens.append(alloc, entry.tok);
            }
            if (try isVerifiedTestModeCall(alloc, tree, entry.node, &ctx.test_mode_aliases, &ctx.headless_fn_aliases, null, null, &ctx.headless_helper_fns, "requireHeadless", true)) {
                try headless_tokens.append(alloc, entry.tok);
            }
        }
        ctx.any_guard_tokens = try tokens.toOwnedSlice(alloc);
        ctx.any_headless_tokens = try headless_tokens.toOwnedSlice(alloc);
        return ctx;
    }

    pub fn deinit(self: *DesktopGuardContext, alloc: std.mem.Allocator) void {
        ast_analysis.deinitOwnedSet(alloc, &self.test_mode_aliases);
        ast_analysis.deinitOwnedSet(alloc, &self.req_fn_aliases);
        ast_analysis.deinitOwnedSet(alloc, &self.headless_fn_aliases);
        ast_analysis.deinitOwnedSet(alloc, &self.helper_fns);
        ast_analysis.deinitOwnedSet(alloc, &self.headless_helper_fns);
        alloc.free(self.any_guard_tokens);
        alloc.free(self.any_headless_tokens);
    }

    /// v13:
    /// - `"desktop: "` tests MUST execute `try <verified requireDesktop()>;` as their first non-alias statement
    ///   AND MUST NOT call `requireHeadless()` anywhere inside the test span (preventing dead tests).
    /// - Non-`"desktop: "` tests MUST NOT call `requireDesktop()` anywhere inside the test span.
    pub fn checkTestDecl(self: *const DesktopGuardContext, alloc: std.mem.Allocator, tree: Ast, test_node: Ast.Node.Index, has_prefix: bool) !bool {
        if (!self.has_test_mode_import) return !has_prefix;

        const body = tree.nodeData(test_node).opt_token_and_node[1];
        const span: TokenSpan = .{ .first = tree.firstToken(test_node), .last = tree.lastToken(test_node) };
        var stmt_buf: [2]Ast.Node.Index = undefined;
        const stmts = tree.blockStatements(&stmt_buf, body) orelse &.{};

        var local_tm: std.StringHashMapUnmanaged(void) = .empty;
        defer ast_analysis.deinitOwnedSet(alloc, &local_tm);
        var local_req: std.StringHashMapUnmanaged(void) = .empty;
        defer ast_analysis.deinitOwnedSet(alloc, &local_req);

        if (has_prefix) {
            if (hasTokenInSpan(self.any_headless_tokens, span)) return false;
            if (try spanCallsTestModeMethod(alloc, tree, self.var_decls, self.calls, span, &self.test_mode_aliases, &self.headless_fn_aliases, &self.headless_helper_fns, "requireHeadless")) {
                return false;
            }
            for (stmts) |stmt| {
                const stag = tree.nodeTag(stmt);
                if (ast_analysis.isVarDeclTag(stag)) {
                    const decl = tree.fullVarDecl(stmt) orelse return false;
                    if (tree.tokenTag(decl.ast.mut_token) != .keyword_const) return false;
                    const name_tok = decl.ast.mut_token + 1;
                    if (name_tok >= tree.tokens.len or tree.tokenTag(name_tok) != .identifier) return false;
                    var name_buf: [256]u8 = undefined;
                    const var_name = common.decodeIdentBuf(&name_buf, tree.tokenSlice(name_tok));
                    const init_raw = decl.ast.init_node.unwrap() orelse return false;
                    const init_node = common.unwrapGrouped(tree, init_raw);
                    if (try isTestModeImport(alloc, tree, init_node)) {
                        try ast_analysis.putOwnedSet(alloc, &local_tm, var_name);
                        continue;
                    }
                    if (try isTestModeMethodValueExpr(alloc, tree, init_node, &self.test_mode_aliases, &local_tm, "requireDesktop", false)) {
                        try ast_analysis.putOwnedSet(alloc, &local_req, var_name);
                        continue;
                    }
                    return false;
                }
                if (stag == .@"try") {
                    const operand = common.unwrapGrouped(tree, tree.nodeData(stmt).node);
                    if (ast_analysis.isCallTag(tree.nodeTag(operand))) {
                        return try isVerifiedTestModeCall(alloc, tree, operand, &self.test_mode_aliases, &self.req_fn_aliases, &local_tm, &local_req, null, "requireDesktop", false);
                    }
                }
                return false;
            }
            return false;
        }

        // Non-"desktop: " test: reject any direct or helper `requireDesktop` call.
        if (hasTokenInSpan(self.any_guard_tokens, span)) return false;
        return !try spanCallsTestModeMethod(alloc, tree, self.var_decls, self.calls, span, &self.test_mode_aliases, &self.req_fn_aliases, &self.helper_fns, "requireDesktop");
    }
};

fn spanCallsTestModeMethod(
    alloc: std.mem.Allocator,
    tree: Ast,
    var_decls: []const IndexedNode,
    calls: []const IndexedNode,
    span: TokenSpan,
    file_tm: *const std.StringHashMapUnmanaged(void),
    file_req: *const std.StringHashMapUnmanaged(void),
    helper_fns: ?*const std.StringHashMapUnmanaged(void),
    method_name: []const u8,
) !bool {
    const span_vars = sliceInSpan(var_decls, span);
    const span_calls = sliceInSpan(calls, span);
    if (span_calls.len == 0) return false;

    var links: std.ArrayList(ast_analysis.AliasLink) = .empty;
    defer ast_analysis.deinitAliasLinks(alloc, &links);
    var local_tm = try ast_analysis.collectAliasesFromVarDecls(alloc, tree, span_vars, &.{}, null, null, matchTestModeImport, &links);
    defer ast_analysis.deinitOwnedSet(alloc, &local_tm);
    var local_req: std.StringHashMapUnmanaged(void) = .empty;
    defer ast_analysis.deinitOwnedSet(alloc, &local_req);
    var local_helpers: std.StringHashMapUnmanaged(void) = .empty;
    defer ast_analysis.deinitOwnedSet(alloc, &local_helpers);
    if (helper_fns) |hf| {
        var it = hf.keyIterator();
        while (it.next()) |k| try ast_analysis.putOwnedSet(alloc, &local_helpers, k.*);
    }

    // Seed from file-level aliases into local_tm / local_req copies so transitive local chains resolve in one fixpoint.
    {
        var it1 = file_tm.keyIterator();
        while (it1.next()) |k| try ast_analysis.putOwnedSet(alloc, &local_tm, k.*);
        var it2 = file_req.keyIterator();
        while (it2.next()) |k| try ast_analysis.putOwnedSet(alloc, &local_req, k.*);
    }
    try ast_analysis.propagateVoidSet(alloc, &local_tm, links.items);

    for (span_vars) |entry| {
        const decl = tree.fullVarDecl(entry.node) orelse continue;
        const init_raw = decl.ast.init_node.unwrap() orelse continue;
        const name_tok = decl.ast.mut_token + 1;
        if (name_tok >= tree.tokens.len or tree.tokenTag(name_tok) != .identifier) continue;
        if (try isTestModeMethodValueExpr(alloc, tree, init_raw, file_tm, &local_tm, method_name, true)) {
            var name_buf: [256]u8 = undefined;
            try ast_analysis.putOwnedSet(alloc, &local_req, common.decodeIdentBuf(&name_buf, tree.tokenSlice(name_tok)));
        }
    }
    try ast_analysis.propagateVoidSet(alloc, &local_req, links.items);
    try ast_analysis.propagateVoidSet(alloc, &local_helpers, links.items);

    for (span_calls) |entry| {
        if (try isVerifiedTestModeCall(alloc, tree, entry.node, file_tm, file_req, &local_tm, &local_req, &local_helpers, method_name, true)) {
            return true;
        }
    }
    return false;
}

fn isVerifiedTestModeCall(
    alloc: std.mem.Allocator,
    tree: Ast,
    call_node: Ast.Node.Index,
    file_tm: *const std.StringHashMapUnmanaged(void),
    file_req: *const std.StringHashMapUnmanaged(void),
    local_tm: ?*const std.StringHashMapUnmanaged(void),
    local_req: ?*const std.StringHashMapUnmanaged(void),
    helper_fns: ?*const std.StringHashMapUnmanaged(void),
    method_name: []const u8,
    allow_dynamic_field: bool,
) !bool {
    var buf: [1]Ast.Node.Index = undefined;
    const call = tree.fullCall(&buf, call_node) orelse return false;
    const fn_expr = common.unwrapGrouped(tree, call.ast.fn_expr);
    if (try isTestModeMethodFieldBuiltin(alloc, tree, fn_expr, file_tm, local_tm, method_name, allow_dynamic_field)) return true;
    var id_buf: [256]u8 = undefined;
    return switch (tree.nodeTag(fn_expr)) {
        .identifier => blk: {
            const name = common.decodeIdentBuf(&id_buf, tree.tokenSlice(tree.nodeMainToken(fn_expr)));
            if (local_req) |lr| if (lr.contains(name)) break :blk true;
            if (helper_fns) |hf| if (hf.contains(name)) break :blk true;
            break :blk file_req.contains(name);
        },
        .field_access => blk: {
            const pair = tree.nodeData(fn_expr).node_and_token;
            const field_name = common.decodeIdentBuf(&id_buf, tree.tokenSlice(pair[1]));
            if (!std.mem.eql(u8, field_name, method_name)) break :blk false;
            break :blk try isTestModeExpr(alloc, tree, pair[0], file_tm, local_tm);
        },
        else => false,
    };
}

pub fn hasTokenInSpan(sorted_tokens: []const Ast.TokenIndex, span: TokenSpan) bool {
    var lo: usize = 0;
    var hi: usize = sorted_tokens.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const tok = sorted_tokens[mid];
        if (tok < span.first) {
            lo = mid + 1;
        } else if (tok > span.last) {
            hi = mid;
        } else {
            return true;
        }
    }
    return false;
}

/// v6: Case-insensitively bans hardcoded `"ChatPalette.<Class>"` window-class literals outside `src/desktop/ui_contract.zig` (and test blocks).
pub fn checkDesktopWindowClassLiteral(
    tree: Ast,
    path: []const u8,
    token: Ast.TokenIndex,
    value: []const u8,
    in_test: bool,
    diag: Diag,
) !void {
    if (in_test or std.mem.eql(u8, path, "src/desktop/ui_contract.zig")) return;
    if (!std.ascii.startsWithIgnoreCase(value, "ChatPalette.")) return;
    const suffix = value["ChatPalette.".len..];
    if (suffix.len == 0 or std.ascii.eqlIgnoreCase(suffix, "json") or std.ascii.eqlIgnoreCase(suffix, "exe")) return;
    common.reportAt(diag, tree, path, token, @errorName(error.HardcodedWindowClassLiteral));
    return error.HardcodedWindowClassLiteral;
}

const ForbiddenSymbol = struct {
    name: []const u8,
    allow_paths: []const []const u8 = &.{},
    allow_in_test: bool = true,
    field_access_only: bool = false,
    allow_std_http_only: bool = false,
    err: anyerror,
};

const win_only = [_][]const u8{
    "src/desktop/win.zig",
    "src/desktop/win_abi.zig",
};
const messagebox_gates = [_][]const u8{
    "src/desktop/win.zig",
    "src/desktop/app_state.zig",
    "src/desktop/app_messages.zig",
    "src/desktop/management.zig",
    "src/desktop/support.zig",
};

fn isWinOnlyPath(path: []const u8) bool {
    for (win_only) |allowed| {
        if (std.mem.eql(u8, path, allowed)) return true;
    }
    return false;
}

const desktop_forbidden_symbols = [_]ForbiddenSymbol{
    .{ .name = "MoveWindow", .allow_paths = &.{ "src/desktop/viewport.zig", "src/desktop/win_abi.zig" }, .allow_in_test = false, .err = error.DirectMoveWindowOutsideViewport },
    .{ .name = "TrackPopupMenu", .allow_paths = &win_only, .err = error.DirectModalApiOutsideWin },
    .{ .name = "TrackPopupMenuEx", .allow_paths = &win_only, .err = error.DirectModalApiOutsideWin },
    .{ .name = "MessageBoxW", .allow_paths = &win_only, .err = error.DirectModalApiOutsideWin },
    .{ .name = "MessageBoxExW", .allow_paths = &win_only, .err = error.DirectModalApiOutsideWin },
    .{ .name = "MessageBoxIndirectW", .allow_paths = &win_only, .err = error.DirectModalApiOutsideWin },
    .{ .name = "MessageBoxA", .allow_paths = &win_only, .err = error.DirectModalApiOutsideWin },
    .{ .name = "MessageBoxExA", .allow_paths = &win_only, .err = error.DirectModalApiOutsideWin },
    .{ .name = "MessageBoxIndirectA", .allow_paths = &win_only, .err = error.DirectModalApiOutsideWin },
    .{ .name = "TaskDialog", .allow_paths = &win_only, .err = error.DirectModalApiOutsideWin },
    .{ .name = "TaskDialogIndirect", .allow_paths = &win_only, .err = error.DirectModalApiOutsideWin },
    .{ .name = "GetOpenFileNameW", .allow_paths = &win_only, .err = error.DirectModalApiOutsideWin },
    .{ .name = "GetSaveFileNameW", .allow_paths = &win_only, .err = error.DirectModalApiOutsideWin },
    .{ .name = "GetOpenFileNameA", .allow_paths = &win_only, .err = error.DirectModalApiOutsideWin },
    .{ .name = "GetSaveFileNameA", .allow_paths = &win_only, .err = error.DirectModalApiOutsideWin },
    .{ .name = "DialogBoxW", .allow_paths = &win_only, .err = error.DirectModalApiOutsideWin },
    .{ .name = "DialogBoxParamW", .allow_paths = &win_only, .err = error.DirectModalApiOutsideWin },
    .{ .name = "DialogBoxIndirectW", .allow_paths = &win_only, .err = error.DirectModalApiOutsideWin },
    .{ .name = "DialogBoxIndirectParamW", .allow_paths = &win_only, .err = error.DirectModalApiOutsideWin },
    .{ .name = "DialogBoxA", .allow_paths = &win_only, .err = error.DirectModalApiOutsideWin },
    .{ .name = "DialogBoxParamA", .allow_paths = &win_only, .err = error.DirectModalApiOutsideWin },
    .{ .name = "DialogBoxIndirectA", .allow_paths = &win_only, .err = error.DirectModalApiOutsideWin },
    .{ .name = "DialogBoxIndirectParamA", .allow_paths = &win_only, .err = error.DirectModalApiOutsideWin },
    .{ .name = "IFileOpenDialog", .allow_paths = &win_only, .err = error.DirectModalApiOutsideWin },
    .{ .name = "IFileSaveDialog", .allow_paths = &win_only, .err = error.DirectModalApiOutsideWin },
    .{ .name = "CLSID_FileOpenDialog", .allow_paths = &win_only, .err = error.DirectModalApiOutsideWin },
    .{ .name = "CLSID_FileSaveDialog", .allow_paths = &win_only, .err = error.DirectModalApiOutsideWin },
    .{ .name = "messageBoxW", .allow_paths = &messagebox_gates, .err = error.UngatedMessageBoxCall },
    .{ .name = "AttachThreadInput", .err = error.AttachThreadInputForbidden },
    .{ .name = "page_allocator", .field_access_only = true, .err = error.DesktopPageAllocatorForbidden },
    .{ .name = "PIPE_NOWAIT", .allow_in_test = false, .err = error.DesktopPipeNoWaitForbidden },
    .{
        .name = "Client",
        .allow_paths = &.{ "src/desktop/worker_client.zig", "src/desktop/worker_client_test_support.zig" },
        .allow_in_test = true,
        .field_access_only = true,
        .allow_std_http_only = true,
        .err = error.DesktopSyncWorkerClientForbidden,
    },
};

fn isStdHttpExpr(tree: Ast, initial: Ast.Node.Index) bool {
    const node = common.unwrapGrouped(tree, initial);
    if (tree.nodeTag(node) != .field_access) return false;
    const pair = tree.nodeData(node).node_and_token;
    var fbuf: [256]u8 = undefined;
    if (!std.mem.eql(u8, common.decodeIdentBuf(&fbuf, tree.tokenSlice(pair[1])), "http")) return false;
    const base = common.unwrapGrouped(tree, pair[0]);
    var bbuf: [256]u8 = undefined;
    return tree.nodeTag(base) == .identifier and std.mem.eql(u8, common.decodeIdentBuf(&bbuf, tree.tokenSlice(tree.nodeMainToken(base))), "std");
}

fn checkForbiddenSymbolName(
    tree: Ast,
    path: []const u8,
    report_token: Ast.TokenIndex,
    name: []const u8,
    is_field_like: bool,
    lhs_node: ?Ast.Node.Index,
    in_test: bool,
    diag: Diag,
) !void {
    for (desktop_forbidden_symbols) |rule| {
        if (!std.mem.eql(u8, name, rule.name)) continue;
        if (rule.allow_in_test and in_test) continue;
        if (rule.field_access_only and !is_field_like) continue;
        if (rule.allow_std_http_only) {
            if (lhs_node) |lhs| {
                if (isStdHttpExpr(tree, lhs)) continue;
            }
        }
        var allowed = false;
        for (rule.allow_paths) |allowed_path| {
            if (std.mem.eql(u8, path, allowed_path)) {
                allowed = true;
                break;
            }
        }
        if (allowed) continue;
        common.reportAt(diag, tree, path, report_token, @errorName(rule.err));
        return rule.err;
    }
}

pub fn checkDesktopForbiddenApi(
    alloc: std.mem.Allocator,
    tree: Ast,
    path: []const u8,
    node: Ast.Node.Index,
    tag: Ast.Node.Tag,
    token: Ast.TokenIndex,
    in_test: bool,
    diag: Diag,
) !void {
    if (tree.tokenTag(token) == .builtin) {
        const builtin_name = tree.tokenSlice(token);
        if (std.mem.eql(u8, builtin_name, "@extern") and !in_test and !isWinOnlyPath(path)) {
            common.reportAt(diag, tree, path, token, @errorName(error.DirectModalApiOutsideWin));
            return error.DirectModalApiOutsideWin;
        }
        // v12: Inspect `@field(lhs, name)` against all desktop forbidden API rules, and fail-closed
        // on non-literal `name` across all of `src/desktop/` (including `win.zig` and `test {}`) except `win_abi.zig`.
        if (std.mem.eql(u8, builtin_name, "@field")) {
            var buf: [2]Ast.Node.Index = undefined;
            const args = tree.builtinCallParams(&buf, node) orelse return;
            if (args.len != 2) return;
            const field_name = (try common.literalString(alloc, tree, args[1])) orelse {
                if (!std.mem.eql(u8, path, "src/desktop/win_abi.zig")) {
                    common.reportAt(diag, tree, path, token, @errorName(error.DirectModalApiOutsideWin));
                    return error.DirectModalApiOutsideWin;
                }
                return;
            };
            defer alloc.free(field_name);
            try checkForbiddenSymbolName(tree, path, token, field_name, true, args[0], in_test, diag);
            return;
        }
    }
    const symbol_token: ?Ast.TokenIndex = switch (tag) {
        .field_access => tree.nodeData(node).node_and_token[1],
        .identifier => token,
        .fn_proto, .fn_proto_simple, .fn_proto_one, .fn_proto_multi => if (token + 1 < tree.tokens.len) token + 1 else null,
        else => null,
    };
    const ident_token = symbol_token orelse return;
    var name_buf: [256]u8 = undefined;
    const name = common.decodeIdentBuf(&name_buf, tree.tokenSlice(ident_token));
    const lhs_node: ?Ast.Node.Index = if (tag == .field_access) tree.nodeData(node).node_and_token[0] else null;
    try checkForbiddenSymbolName(tree, path, ident_token, name, tag == .field_access, lhs_node, in_test, diag);
}
