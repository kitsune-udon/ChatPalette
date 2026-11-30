const std = @import("std");
const spec_constants = @import("spec_constants");
const domain = @import("domain");

pub const header_bytes = @sizeOf(u32);
pub const Header = [header_bytes]u8;
pub const max_body_bytes = spec_constants.worker_frame_max_bytes;
pub const inline_payload_max_bytes = spec_constants.inline_payload_max_bytes;
pub const binary_magic: [4]u8 = .{ 'C', 'P', 'B', '1' };
pub const Buffer = [header_bytes + max_body_bytes]u8;

pub fn decodeLength(header: *const Header) ?u32 {
    const length = std.mem.readInt(u32, header, .little);
    return if (length == 0 or length > max_body_bytes) null else length;
}

pub fn encodeLength(header: *Header, length: usize) void {
    std.debug.assert(length > 0 and length <= max_body_bytes);
    std.mem.writeInt(u32, header, @intCast(length), .little);
}

pub const FieldName = struct {
    pub const seq = "Seq";
    pub const window = "Window";
    pub const mode = "Mode";
    pub const video = "Video";
    pub const focus_token = "FocusToken";
    pub const page_token = "PageToken";
    pub const cancel_token = "CancelToken";
    pub const payload_bytes = "PayloadBytes";
    pub const payload = "Payload";
    pub const reaction = "Reaction";
    pub const x = "X";
    pub const y = "Y";
    pub const deadline = "Deadline";
    pub const state = "State";
    pub const author = "Author";
    pub const channel = "Channel";
    pub const detail = "Detail";
};

pub const State = enum {
    ok,
    changed,
    wrong_input,
    wrong_window,
    unavailable,
    unknown,
    focused,
    focus_failed,
    chat_missing,
    chat_ambiguous,
    hovered,
    captured,
    ready,
    operated,
    menu_closed,
    not_registered,
    unsupported,
    cancelled,
    invalid_text,
    configured,
    enter_sent,
    cleared,
    inserted,

    pub fn name(self: State) []const u8 {
        return @tagName(self);
    }

    pub fn parse(value: []const u8) ?State {
        return std.meta.stringToEnum(State, value);
    }

    /// Single source of truth for whether a worker reply state is eligible to bind or verify a page proof.
    pub fn bindsPageProof(self: State, mode: Mode) bool {
        return switch (self) {
            .ok, .focused, .hovered, .captured, .ready, .operated => true,
            else => if (mode.inputOutcomeState()) |outcome| self == outcome else false,
        };
    }
};

pub const ResolveFailureKind = enum {
    deadline,
    network,
    metadata,
    automation,
};

pub const ResolveError = enum {
    ResolveDeadlineExceeded,
    HttpOpenFailed,
    HttpSetupFailed,
    HttpConnectionFailed,
    HttpRequestFailed,
    HttpResponseFailed,
    HttpReadFailed,
    MetadataTooLarge,
    MissingAuthor,
    InvalidChannel,
    InvalidMetadata,
    AutomationUnavailable,
    ElementNotAvailable,
    AutomationTimeout,
    AccessDenied,
    AutomationDisconnected,
    WindowUnavailable,

    pub fn category(self: ResolveError) ResolveFailureKind {
        return switch (self) {
            .ResolveDeadlineExceeded => .deadline,
            .HttpOpenFailed,
            .HttpSetupFailed,
            .HttpConnectionFailed,
            .HttpRequestFailed,
            .HttpResponseFailed,
            .HttpReadFailed,
            => .network,
            .MetadataTooLarge,
            .MissingAuthor,
            .InvalidChannel,
            .InvalidMetadata,
            => .metadata,
            .AutomationUnavailable,
            .ElementNotAvailable,
            .AutomationTimeout,
            .AccessDenied,
            .AutomationDisconnected,
            .WindowUnavailable,
            => .automation,
        };
    }
};

pub fn resolveFailureFromDetail(detail: []const u8) ?ResolveFailureKind {
    const parsed = std.meta.stringToEnum(ResolveError, detail) orelse return null;
    return parsed.category();
}

pub fn parseDecimal(comptime T: type, digits: []const u8) !T {
    if (digits.len == 0 or digits.len > 20) return error.InvalidNumber;
    for (digits) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidNumber;
    return std.fmt.parseUnsigned(T, digits, 10);
}

pub const PageToken = [32]u8;

/// Parses a strict 32-character lowercase hexadecimal page token.
pub fn pageToken(value: []const u8) ?PageToken {
    return domain.text.lowerHexToken32(value);
}

fn parseSignedDecimal(value: []const u8) !i32 {
    if (value.len == 0) return error.InvalidNumber;
    const digits = if (value[0] == '-' or value[0] == '+') value[1..] else value;
    if (digits.len == 0) return error.InvalidNumber;
    for (digits) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidNumber;
    return std.fmt.parseInt(i32, value, 10);
}

pub fn pipePath(buffer: []u8, name: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "\\\\.\\pipe\\{s}", .{name});
}

pub fn readyEventName(buffer: []u8, name: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "{s}-ready", .{name});
}

pub const BindKind = enum { none, browser_context, foreground, focused_only };
pub const VideoPolicy = enum { forbidden, optional, required };

/// Orthogonal mode policy enums eliminating impossible boolean flag combinations.
pub const ScopePolicy = enum {
    /// PageToken is disallowed (e.g. `reaction_configure`).
    forbidden,
    /// PageToken is optional.
    optional,
    /// PageToken (existing proof or `bind`) is required.
    required_scoped,
    /// PageToken + server-side `PreparedInput` are required.
    required_prepared,

    pub fn allowsPageToken(self: ScopePolicy) bool {
        return self != .forbidden;
    }

    pub fn requiresPageToken(self: ScopePolicy) bool {
        return self == .required_scoped or self == .required_prepared;
    }
};

pub const ForegroundPolicy = enum {
    /// Background window allowed.
    none,
    /// Foreground required; loss reports `.wrong_input`.
    require_wrong_input,
    /// Foreground required; loss reports `.wrong_window`.
    require_wrong_window,
    /// Foreground required and mode alters page focus/hover; loss reports `.wrong_window`.
    require_page_action_wrong_window,

    pub fn required(self: ForegroundPolicy) bool {
        return self != .none;
    }

    pub fn lossState(self: ForegroundPolicy) ?State {
        return switch (self) {
            .none => null,
            .require_wrong_input => .wrong_input,
            .require_wrong_window, .require_page_action_wrong_window => .wrong_window,
        };
    }

    pub fn changesPage(self: ForegroundPolicy) bool {
        return self == .require_page_action_wrong_window;
    }
};

pub const DocValidationPolicy = enum {
    /// `Worker.validatePageContext` checks active document and reconfirms video on bind.
    execute_immediate,
    /// `Worker.validatePageContext` checks active document; handler defers video reconfirm on bind.
    execute_deferred_reconfirm,
    /// Handler validates active document; `validatePageContext` reconfirms video on bind.
    handler_immediate,
    /// Handler validates active document and defers video reconfirm on bind.
    handler_deferred_reconfirm,

    pub fn validatesInHandler(self: DocValidationPolicy) bool {
        return self == .handler_immediate or self == .handler_deferred_reconfirm;
    }

    pub fn defersReconfirm(self: DocValidationPolicy) bool {
        return self == .execute_deferred_reconfirm or self == .handler_deferred_reconfirm;
    }
};

pub const CommitPolicy = enum {
    /// Read-only query: clear reply state on error.
    read_only,
    /// Side-effecting action without cancel permit: retain `.unknown`/outcome state on error.
    retain_outcome,
    /// Keyboard delivery requiring a live cancel permit: retain `.unknown`/outcome state on error.
    cancel_and_retain,

    pub fn requiresCancelToken(self: CommitPolicy) bool {
        return self == .cancel_and_retain;
    }

    pub fn retainsOutcome(self: CommitPolicy) bool {
        return self != .read_only;
    }
};

pub const ModeFields = packed struct(u8) {
    allow_focus_token: bool = false,
    require_focus_token: bool = false,
    allow_payload: bool = false,
    require_payload_bytes: bool = false,
    require_reaction: bool = false,
    require_coords: bool = false,
    has_resolve_deadline: bool = false,
    _reserved: u1 = 0,
};

pub const ModeSpec = struct {
    deadline_ms: u64 = spec_constants.worker_default_deadline_ms,
    input_outcome: ?State = null,
    bind_kind: BindKind = .none,
    scope: ScopePolicy = .optional,
    foreground: ForegroundPolicy = .none,
    doc_validation: DocValidationPolicy = .execute_immediate,
    commit: CommitPolicy = .read_only,
    preserves_focus_proof: bool = false,
    video_policy: VideoPolicy = .optional,
    fields: ModeFields = .{},

    pub fn requiresForeground(self: ModeSpec) bool {
        return self.foreground.required();
    }

    pub fn foregroundLossState(self: ModeSpec) ?State {
        return self.foreground.lossState();
    }

    pub fn changesPage(self: ModeSpec) bool {
        return self.foreground.changesPage();
    }

    pub fn requiresScoped(self: ModeSpec) bool {
        return self.scope == .required_scoped;
    }

    pub fn requiresPrepared(self: ModeSpec) bool {
        return self.scope == .required_prepared;
    }

    pub fn requiresCancelToken(self: ModeSpec) bool {
        return self.commit.requiresCancelToken();
    }

    pub fn retainsOutcome(self: ModeSpec) bool {
        return self.commit.retainsOutcome();
    }

    pub fn validatesDocInHandler(self: ModeSpec) bool {
        return self.doc_validation.validatesInHandler();
    }

    pub fn defersReconfirm(self: ModeSpec) bool {
        return self.doc_validation.defersReconfirm();
    }
};

pub const max_reaction_index: u8 = @intCast(spec_constants.reaction_token_count);

pub const Mode = enum {
    browser_context,
    resolve,
    verify_input,
    verify_chat,
    chat_focus,
    reactions_show,
    reaction_configure,
    reaction_capture,
    reaction_check,
    reaction_send,
    chat_enter,
    chat_clear,
    input_insert,
    verify_and_insert,
    verify_and_enter,
    chat_focus_and_clear,

    /// Single source of truth for every mode's timeout, binding, input outcome, field schema, and scope rules.
    pub fn spec(self: Mode) ModeSpec {
        const input_deadline = spec_constants.worker_input_deadline_ms;
        return switch (self) {
            .browser_context => .{
                .bind_kind = .browser_context,
                .preserves_focus_proof = true,
                .video_policy = .forbidden,
            },
            .resolve => .{
                .bind_kind = .foreground,
                .preserves_focus_proof = true,
                .fields = .{ .has_resolve_deadline = true },
            },
            .verify_input => .{
                .deadline_ms = input_deadline,
                .foreground = .require_wrong_input,
                .doc_validation = .handler_immediate,
            },
            .verify_chat => .{
                .deadline_ms = input_deadline,
                .foreground = .require_wrong_input,
                .doc_validation = .handler_immediate,
                .fields = .{ .allow_focus_token = true, .require_focus_token = true },
            },
            .chat_focus => .{
                .bind_kind = .foreground,
                .foreground = .require_page_action_wrong_window,
                .doc_validation = .execute_deferred_reconfirm,
                .commit = .retain_outcome,
            },
            .reactions_show => .{
                .bind_kind = .foreground,
                .foreground = .require_page_action_wrong_window,
                .doc_validation = .execute_deferred_reconfirm,
                .commit = .retain_outcome,
            },
            .reaction_configure => .{
                .scope = .forbidden,
                .preserves_focus_proof = true,
                .video_policy = .forbidden,
                .fields = .{ .allow_payload = true },
            },
            .reaction_capture => .{
                .scope = .required_scoped,
                .foreground = .require_wrong_window,
                .doc_validation = .handler_immediate,
                .commit = .retain_outcome,
                .video_policy = .required,
                .fields = .{ .require_coords = true },
            },
            .reaction_check => .{
                .scope = .required_scoped,
                .foreground = .require_wrong_window,
                .doc_validation = .handler_immediate,
                .commit = .retain_outcome,
                .video_policy = .required,
            },
            .reaction_send => .{
                .scope = .required_scoped,
                .foreground = .require_wrong_window,
                .doc_validation = .handler_immediate,
                .commit = .retain_outcome,
                .video_policy = .required,
                .fields = .{ .require_reaction = true },
            },
            .chat_enter => .{
                .deadline_ms = input_deadline,
                .input_outcome = .enter_sent,
                .scope = .required_prepared,
                .foreground = .require_wrong_input,
                .doc_validation = .handler_immediate,
                .commit = .cancel_and_retain,
                .video_policy = .required,
            },
            .chat_clear => .{
                .deadline_ms = input_deadline,
                .input_outcome = .cleared,
                .scope = .required_prepared,
                .foreground = .require_wrong_input,
                .doc_validation = .handler_immediate,
                .commit = .cancel_and_retain,
                .video_policy = .required,
            },
            .input_insert => .{
                .deadline_ms = input_deadline,
                .input_outcome = .inserted,
                .scope = .required_prepared,
                .foreground = .require_wrong_input,
                .doc_validation = .handler_immediate,
                .commit = .cancel_and_retain,
                .video_policy = .required,
                .fields = .{ .require_payload_bytes = true },
            },
            .verify_and_insert => .{
                .deadline_ms = input_deadline,
                .input_outcome = .inserted,
                .bind_kind = .focused_only,
                .scope = .required_scoped,
                .foreground = .require_wrong_input,
                .doc_validation = .handler_deferred_reconfirm,
                .commit = .cancel_and_retain,
                .fields = .{ .allow_focus_token = true, .require_payload_bytes = true },
            },
            .verify_and_enter => .{
                .deadline_ms = input_deadline,
                .input_outcome = .enter_sent,
                .bind_kind = .focused_only,
                .scope = .required_scoped,
                .foreground = .require_wrong_input,
                .doc_validation = .handler_deferred_reconfirm,
                .commit = .cancel_and_retain,
                .fields = .{ .allow_focus_token = true },
            },
            .chat_focus_and_clear => .{
                .deadline_ms = input_deadline,
                .input_outcome = .cleared,
                .bind_kind = .foreground,
                .scope = .required_scoped,
                .foreground = .require_page_action_wrong_window,
                .doc_validation = .execute_deferred_reconfirm,
                .commit = .cancel_and_retain,
            },
        };
    }

    pub fn deadlineMs(self: Mode) u64 {
        return self.spec().deadline_ms;
    }

    pub fn inputOutcomeState(self: Mode) ?State {
        return self.spec().input_outcome;
    }
};

pub const TypedRequest = union(Mode) {
    browser_context: struct { hwnd: usize, page: []const u8 = "" },
    resolve: struct { hwnd: usize, video: []const u8 = "", page: []const u8 = "", deadline: u64 = 0 },
    verify_input: struct { hwnd: usize, video: []const u8 = "", page: []const u8 = "" },
    verify_chat: struct { hwnd: usize, video: []const u8 = "", focus_token: []const u8, page: []const u8 = "" },
    chat_focus: struct { hwnd: usize, video: []const u8 = "", page: []const u8 = "" },
    reactions_show: struct { hwnd: usize, video: []const u8 = "", page: []const u8 = "" },
    reaction_configure: struct { hwnd: usize, payload: []const u8 },
    reaction_capture: struct { hwnd: usize, video: []const u8, page: []const u8, x: i32, y: i32 },
    reaction_check: struct { hwnd: usize, video: []const u8, page: []const u8 },
    reaction_send: struct { hwnd: usize, video: []const u8, page: []const u8, reaction: u8 },
    chat_enter: struct { hwnd: usize, video: []const u8, page: []const u8, cancel_token: []const u8 },
    chat_clear: struct { hwnd: usize, video: []const u8, page: []const u8, cancel_token: []const u8 },
    input_insert: struct { hwnd: usize, video: []const u8, page: []const u8, cancel_token: []const u8, payload_bytes: usize, inline_payload: ?[]const u8 = null },
    verify_and_insert: struct { hwnd: usize, video: []const u8 = "", page: []const u8, cancel_token: []const u8, payload_bytes: usize, inline_payload: ?[]const u8 = null, focus_token: []const u8 = "" },
    verify_and_enter: struct { hwnd: usize, video: []const u8 = "", page: []const u8, cancel_token: []const u8, focus_token: []const u8 = "" },
    chat_focus_and_clear: struct { hwnd: usize, video: []const u8 = "", page: []const u8, cancel_token: []const u8 },

    comptime {
        const hasDefault = struct {
            fn check(comptime R: type, comptime field_name: []const u8) bool {
                for (@typeInfo(R).@"struct".fields) |fld| {
                    if (std.mem.eql(u8, fld.name, field_name)) return fld.default_value_ptr != null;
                }
                return false;
            }
        }.check;
        for (@typeInfo(TypedRequest).@"union".fields, 0..) |variant, idx| {
            const m: Mode = @enumFromInt(idx);
            const s = m.spec();
            const R = variant.type;
            const has_video = @hasField(R, "video");
            switch (s.video_policy) {
                .forbidden => if (has_video) @compileError("TypedRequest." ++ variant.name ++ " must not declare video"),
                .required => {
                    if (!has_video) @compileError("TypedRequest." ++ variant.name ++ " must declare required video");
                    if (hasDefault(R, "video"))
                        @compileError("TypedRequest." ++ variant.name ++ ".video must not have a default");
                },
                .optional => {
                    if (!has_video) @compileError("TypedRequest." ++ variant.name ++ " must declare optional video");
                    if (!hasDefault(R, "video"))
                        @compileError("TypedRequest." ++ variant.name ++ ".video must default to empty");
                },
            }
            if (@hasField(R, "focus_token") != s.fields.allow_focus_token)
                @compileError("TypedRequest." ++ variant.name ++ " focus_token mismatch with ModeSpec");
            if (s.fields.allow_focus_token) {
                if (hasDefault(R, "focus_token") == s.fields.require_focus_token)
                    @compileError("TypedRequest." ++ variant.name ++ " focus_token requiredness mismatch with ModeSpec");
            }
            if (@hasField(R, "page") != s.scope.allowsPageToken())
                @compileError("TypedRequest." ++ variant.name ++ " page mismatch with ModeSpec");
            if (s.scope.allowsPageToken()) {
                const page_required = s.scope.requiresPageToken();
                if (hasDefault(R, "page") == page_required)
                    @compileError("TypedRequest." ++ variant.name ++ " page requiredness mismatch with ModeSpec");
            }
            if (@hasField(R, "cancel_token") != s.requiresCancelToken())
                @compileError("TypedRequest." ++ variant.name ++ " cancel_token mismatch with ModeSpec");
            if (@hasField(R, "payload") != s.fields.allow_payload)
                @compileError("TypedRequest." ++ variant.name ++ " payload mismatch with ModeSpec");
            if (@hasField(R, "payload_bytes") != s.fields.require_payload_bytes)
                @compileError("TypedRequest." ++ variant.name ++ " payload_bytes mismatch with ModeSpec");
            if (@hasField(R, "inline_payload") != s.fields.require_payload_bytes)
                @compileError("TypedRequest." ++ variant.name ++ " inline_payload mismatch with ModeSpec");
            if (@hasField(R, "reaction") != s.fields.require_reaction)
                @compileError("TypedRequest." ++ variant.name ++ " reaction mismatch with ModeSpec");
            if ((@hasField(R, "x") and @hasField(R, "y")) != s.fields.require_coords)
                @compileError("TypedRequest." ++ variant.name ++ " coords mismatch with ModeSpec");
            if (@hasField(R, "deadline") != s.fields.has_resolve_deadline)
                @compileError("TypedRequest." ++ variant.name ++ " deadline mismatch with ModeSpec");
        }
    }

    pub fn mode(self: TypedRequest) Mode {
        return std.meta.activeTag(self);
    }

    pub fn hwnd(self: TypedRequest) usize {
        return switch (self) {
            inline else => |r| r.hwnd,
        };
    }

    pub fn pageField(self: TypedRequest) []const u8 {
        return switch (self) {
            .reaction_configure => "",
            inline else => |r| r.page,
        };
    }

    /// Exact encoded frame size (including 4-byte length prefix) so callers can select
    /// inline vs heap send buffers up front without double formatting.
    pub fn encodedByteLen(self: TypedRequest) usize {
        return switch (self) {
            inline else => |r| blk: {
                const R = @TypeOf(r);
                const video_len: usize = if (@hasField(R, "video")) r.video.len else 0;
                const token_len: usize = if (@hasField(R, "focus_token")) r.focus_token.len else 0;
                const page_len: usize = if (@hasField(R, "page")) r.page.len else 0;
                const cancel_len: usize = if (@hasField(R, "cancel_token")) r.cancel_token.len else 0;
                const payload_len: usize = if (@hasField(R, "payload")) r.payload.len else 0;
                const inline_len: usize = if (@hasField(R, "inline_payload"))
                    if (r.inline_payload) |ib| (2 + ib.len) else 0
                else
                    0;
                break :blk header_bytes + bin_req_header_bytes + 10 + video_len + token_len + page_len + cancel_len + payload_len + inline_len;
            },
        };
    }

    pub fn format(self: TypedRequest, buffer: []u8, sequence: u64) ![]const u8 {
        return self.formatWithDeadline(buffer, sequence, null);
    }

    /// Encodes a typed worker request in the compact `"CPB1"` binary wire format,
    /// supporting <= 16 KiB inline text payloads without temporary shared memory.
    /// Field extraction is driven by comptime reflection over the active union payload,
    /// leaving `validateRequestSpec` as the single validation gate.
    pub fn formatWithDeadline(self: TypedRequest, buffer: []u8, sequence: u64, work_deadline: ?u64) ![]const u8 {
        switch (self) {
            inline else => |r| {
                const R = @TypeOf(r);
                const video: []const u8 = if (@hasField(R, "video")) r.video else "";
                const token: []const u8 = if (@hasField(R, "focus_token")) r.focus_token else "";
                const page: []const u8 = if (@hasField(R, "page")) r.page else "";
                const cancel_token: []const u8 = if (@hasField(R, "cancel_token")) r.cancel_token else "";
                const payload: []const u8 = if (@hasField(R, "payload")) r.payload else "";
                var flags: u8 = 0;
                var reaction: u8 = 0;
                var resolve_deadline: u64 = 0;
                var payload_bytes: u64 = 0;
                var inline_payload: ?[]const u8 = null;
                var x: i32 = 0;
                var y: i32 = 0;

                if (@hasField(R, "deadline")) {
                    resolve_deadline = work_deadline orelse r.deadline;
                    flags |= bin_req_has_deadline;
                }
                if (@hasField(R, "reaction")) {
                    reaction = r.reaction;
                    flags |= bin_req_has_reaction;
                }
                if (@hasField(R, "x")) {
                    x = r.x;
                    y = r.y;
                    flags |= bin_req_has_coords;
                }
                if (@hasField(R, "payload_bytes")) {
                    payload_bytes = r.payload_bytes;
                    flags |= bin_req_has_payload_bytes;
                }
                if (@hasField(R, "inline_payload")) {
                    if (r.inline_payload) |inline_bytes| {
                        if (inline_bytes.len > inline_payload_max_bytes or inline_bytes.len != r.payload_bytes)
                            return error.InvalidWorkerField;
                        flags |= bin_req_has_inline_payload;
                        inline_payload = inline_bytes;
                    }
                }

                return encodeBinaryRequest(
                    buffer,
                    sequence,
                    r.hwnd,
                    self.mode(),
                    flags,
                    reaction,
                    resolve_deadline,
                    payload_bytes,
                    x,
                    y,
                    video,
                    token,
                    page,
                    cancel_token,
                    payload,
                    inline_payload,
                );
            },
        }
    }
};

fn validateRequestSpec(
    mode: Mode,
    flags: u8,
    reaction: u8,
    video: []const u8,
    token: []const u8,
    page: []const u8,
    cancel_token: []const u8,
    payload: []const u8,
    comptime parse_mode: bool,
) !void {
    const mode_spec = mode.spec();
    const f = mode_spec.fields;
    const fail = if (parse_mode) error.InvalidWorkerFrame else error.InvalidWorkerField;

    const has_deadline = (flags & bin_req_has_deadline) != 0;
    const has_payload_bytes = (flags & bin_req_has_payload_bytes) != 0;
    const has_reaction = (flags & bin_req_has_reaction) != 0;
    const has_coords = (flags & bin_req_has_coords) != 0;
    const has_inline_payload = (flags & bin_req_has_inline_payload) != 0;

    if (has_deadline != f.has_resolve_deadline)
        return if (parse_mode) error.InvalidResolveDeadline else error.InvalidWorkerField;
    if (has_payload_bytes != f.require_payload_bytes) return fail;
    if (has_inline_payload and !f.require_payload_bytes) return fail;
    if (has_coords != f.require_coords) return fail;
    if (has_reaction != f.require_reaction) return fail;
    if (has_reaction) {
        if (reaction < 1 or reaction > max_reaction_index) return fail;
    } else if (reaction != 0) {
        return fail;
    }

    switch (mode_spec.video_policy) {
        .forbidden => if (video.len != 0) return fail,
        .required => if (video.len == 0) return fail,
        .optional => {},
    }
    if (token.len != 0 and !f.allow_focus_token) return fail;
    if (f.require_focus_token and token.len == 0) return fail;
    if (page.len != 0 and !mode_spec.scope.allowsPageToken()) return fail;
    if (mode_spec.scope.requiresPageToken() and page.len == 0) return fail;
    if (cancel_token.len != 0 and !mode_spec.requiresCancelToken()) return fail;
    if (mode_spec.requiresCancelToken() and cancel_token.len == 0) return fail;
    if (payload.len != 0 and !f.allow_payload) return fail;
}

fn encodeBinaryRequest(
    buffer: []u8,
    sequence: u64,
    hwnd: usize,
    mode: Mode,
    flags: u8,
    reaction: u8,
    resolve_deadline: u64,
    payload_bytes: u64,
    x: i32,
    y: i32,
    video: []const u8,
    token: []const u8,
    page: []const u8,
    cancel_token: []const u8,
    payload: []const u8,
    inline_payload: ?[]const u8,
) ![]const u8 {
    try validateRequestSpec(mode, flags, reaction, video, token, page, cancel_token, payload, false);
    for ([_][]const u8{ video, token, page, cancel_token, payload }) |slice| {
        if (!validFieldValue(slice)) return error.InvalidWorkerField;
        if (slice.len > std.math.maxInt(u16)) return error.InvalidWorkerRequestSize;
    }
    const total_body: usize = bin_req_header_bytes +
        (2 + video.len) + (2 + token.len) + (2 + page.len) + (2 + cancel_token.len) + (2 + payload.len) +
        if (inline_payload) |ib| (2 + ib.len) else 0;
    if (total_body > max_body_bytes or buffer.len < header_bytes + total_body)
        return error.InvalidWorkerRequestSize;

    encodeLength(buffer[0..header_bytes], total_body);
    const out = buffer[header_bytes .. header_bytes + total_body];
    @memcpy(out[0..4], &binary_magic);
    out[4] = @intFromEnum(mode);
    out[5] = flags;
    out[6] = reaction;
    out[7] = 0;
    std.mem.writeInt(u64, out[8..16], sequence, .little);
    std.mem.writeInt(u64, out[16..24], @intCast(hwnd), .little);
    std.mem.writeInt(u64, out[24..32], resolve_deadline, .little);
    std.mem.writeInt(u64, out[32..40], payload_bytes, .little);
    std.mem.writeInt(i32, out[40..44], x, .little);
    std.mem.writeInt(i32, out[44..48], y, .little);
    var pos: usize = bin_req_header_bytes;
    for ([_][]const u8{ video, token, page, cancel_token, payload }) |slice| {
        std.mem.writeInt(u16, out[pos..][0..2], @intCast(slice.len), .little);
        pos += 2;
        @memcpy(out[pos .. pos + slice.len], slice);
        pos += slice.len;
    }
    if (inline_payload) |ib| {
        std.mem.writeInt(u16, out[pos..][0..2], @intCast(ib.len), .little);
        pos += 2;
        @memcpy(out[pos .. pos + ib.len], ib);
        pos += ib.len;
    }
    std.debug.assert(pos == total_body);
    return buffer[0 .. header_bytes + total_body];
}

const bin_req_header_bytes: usize = 48;
const bin_req_has_deadline: u8 = 0x01;
const bin_req_has_inline_payload: u8 = 0x02;
const bin_req_has_payload_bytes: u8 = 0x04;
const bin_req_has_reaction: u8 = 0x08;
const bin_req_has_coords: u8 = 0x10;
const bin_req_known_flags: u8 = bin_req_has_deadline | bin_req_has_inline_payload | bin_req_has_payload_bytes | bin_req_has_reaction | bin_req_has_coords;

const bin_reply_header_bytes: usize = 24;
const bin_reply_has_page_token: u8 = 0x01;

fn writeSanitizedSlice(dest: []u8, pos: *usize, value: []const u8) !void {
    if (value.len > std.math.maxInt(u16) or pos.* + 2 + value.len > dest.len)
        return error.NoSpaceLeft;
    std.mem.writeInt(u16, dest[pos.*..][0..2], @intCast(value.len), .little);
    pos.* += 2;
    const out = dest[pos.* .. pos.* + value.len];
    var i: usize = 0;
    while (i < value.len) {
        const b = value[i];
        if (b < 0x80) {
            out[i] = if (b == '\r' or b == '\n' or b == 0) ' ' else b;
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch {
            out[i] = ' ';
            i += 1;
            continue;
        };
        if (i + seq_len <= value.len and (std.unicode.utf8Decode(value[i .. i + seq_len]) catch null) != null) {
            @memcpy(out[i .. i + seq_len], value[i .. i + seq_len]);
            i += seq_len;
        } else {
            out[i] = ' ';
            i += 1;
        }
    }
    pos.* += value.len;
}

/// Exact encoded reply frame size (including 4-byte length prefix).
pub fn binaryReplyFrameLen(
    video: []const u8,
    author: []const u8,
    channel: []const u8,
    detail: []const u8,
    page_token: ?[]const u8,
) usize {
    return header_bytes + bin_reply_header_bytes +
        (2 + video.len) + (2 + author.len) + (2 + channel.len) + (2 + detail.len) +
        if (page_token) |tok| (2 + tok.len) else 0;
}

/// Encodes a worker reply in the compact `"CPB1"` binary wire format into any caller-sized slice.
pub fn formatBinaryReplySlice(
    buffer: []u8,
    sequence: u64,
    hwnd: usize,
    state: State,
    video: []const u8,
    author: []const u8,
    channel: []const u8,
    detail: []const u8,
    page_token: ?[]const u8,
) ![]const u8 {
    if (buffer.len <= header_bytes) return error.NoSpaceLeft;
    const max_len = @min(buffer.len - header_bytes, max_body_bytes);
    const out = buffer[header_bytes .. header_bytes + max_len];
    var pos: usize = bin_reply_header_bytes;
    try writeSanitizedSlice(out, &pos, video);
    try writeSanitizedSlice(out, &pos, author);
    try writeSanitizedSlice(out, &pos, channel);
    try writeSanitizedSlice(out, &pos, detail);
    var flags: u8 = 0;
    if (page_token) |tok| {
        flags |= bin_reply_has_page_token;
        try writeSanitizedSlice(out, &pos, tok);
    }
    @memcpy(out[0..4], &binary_magic);
    out[4] = @intFromEnum(state);
    out[5] = flags;
    std.mem.writeInt(u16, out[6..8], 0, .little);
    std.mem.writeInt(u64, out[8..16], sequence, .little);
    std.mem.writeInt(u64, out[16..24], @intCast(hwnd), .little);
    encodeLength(buffer[0..header_bytes], pos);
    return buffer[0 .. header_bytes + pos];
}

/// Encodes a worker reply in the compact `"CPB1"` binary wire format, returning the
/// full length-prefixed frame slice (symmetric with `TypedRequest.formatWithDeadline`).
pub fn formatBinaryReply(
    buffer: *Buffer,
    sequence: u64,
    hwnd: usize,
    state: State,
    video: []const u8,
    author: []const u8,
    channel: []const u8,
    detail: []const u8,
    page_token: ?[]const u8,
) ![]const u8 {
    return formatBinaryReplySlice(buffer, sequence, hwnd, state, video, author, channel, detail, page_token);
}

fn readBinarySlice(frame: []const u8, pos: *usize, validate_text: bool) ![]const u8 {
    if (pos.* + 2 > frame.len) return error.InvalidWorkerFrame;
    const len = std.mem.readInt(u16, frame[pos.*..][0..2], .little);
    pos.* += 2;
    if (pos.* + len > frame.len) return error.InvalidWorkerFrame;
    const slice = frame[pos.* .. pos.* + len];
    pos.* += len;
    if (validate_text and !validFieldValue(slice)) return error.InvalidEncoding;
    return slice;
}

pub const Field = struct {
    name: []const u8,
    value: []const u8,
};

fn isReservedRequestHeader(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, FieldName.seq) or
        std.ascii.eqlIgnoreCase(name, FieldName.window) or
        std.ascii.eqlIgnoreCase(name, FieldName.mode) or
        std.ascii.eqlIgnoreCase(name, FieldName.video) or
        std.ascii.eqlIgnoreCase(name, FieldName.deadline);
}

fn validFieldValue(value: []const u8) bool {
    var pos: usize = 0;
    while (pos < value.len) {
        const b = value[pos];
        if (b < 0x80) {
            if (b == '\r' or b == '\n' or b == 0) return false;
            pos += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch return false;
        if (pos + seq_len > value.len) return false;
        _ = std.unicode.utf8Decode(value[pos .. pos + seq_len]) catch return false;
        pos += seq_len;
    }
    return true;
}

/// Compatibility encoder for `transport.Client.request` (used by clean-install and integration tests).
/// Validates field names/values fail-closed and encodes directly into `"CPB1"` binary wire format.
pub fn formatBinaryFromFields(
    buffer: []u8,
    sequence: u64,
    hwnd: usize,
    mode: Mode,
    expected: []const u8,
    fields: []const Field,
    work_deadline: ?u64,
) ![]const u8 {
    if ((mode == .resolve) != (work_deadline != null)) return error.InvalidWorkerField;
    var token: []const u8 = "";
    var page: []const u8 = "";
    var cancel_token: []const u8 = "";
    var payload: []const u8 = "";
    var flags: u8 = if (work_deadline != null) bin_req_has_deadline else 0;
    const resolve_deadline: u64 = work_deadline orelse 0;
    var payload_bytes: u64 = 0;
    var reaction: u8 = 0;
    var x: i32 = 0;
    var y: i32 = 0;
    var seen: u8 = 0;

    for (fields) |field| {
        if (field.name.len == 0 or isReservedRequestHeader(field.name) or !validFieldValue(field.name) or !validFieldValue(field.value))
            return error.InvalidWorkerField;
        if (std.mem.eql(u8, field.name, FieldName.focus_token)) {
            if ((seen & 1) != 0) return error.InvalidWorkerField;
            seen |= 1;
            token = field.value;
        } else if (std.mem.eql(u8, field.name, FieldName.page_token)) {
            if ((seen & 2) != 0) return error.InvalidWorkerField;
            seen |= 2;
            page = field.value;
        } else if (std.mem.eql(u8, field.name, FieldName.cancel_token)) {
            if ((seen & 4) != 0) return error.InvalidWorkerField;
            seen |= 4;
            cancel_token = field.value;
        } else if (std.mem.eql(u8, field.name, FieldName.payload_bytes)) {
            if ((seen & 8) != 0) return error.InvalidWorkerField;
            seen |= 8;
            payload_bytes = parseDecimal(usize, field.value) catch return error.InvalidWorkerField;
            flags |= bin_req_has_payload_bytes;
        } else if (std.mem.eql(u8, field.name, FieldName.payload)) {
            if ((seen & 16) != 0) return error.InvalidWorkerField;
            seen |= 16;
            payload = field.value;
        } else if (std.mem.eql(u8, field.name, FieldName.reaction)) {
            if ((seen & 32) != 0) return error.InvalidWorkerField;
            seen |= 32;
            const parsed = parseDecimal(u8, field.value) catch return error.InvalidWorkerField;
            if (parsed < 1 or parsed > max_reaction_index) return error.InvalidWorkerField;
            reaction = parsed;
            flags |= bin_req_has_reaction;
        } else if (std.mem.eql(u8, field.name, FieldName.x)) {
            if ((seen & 64) != 0) return error.InvalidWorkerField;
            seen |= 64;
            x = parseSignedDecimal(field.value) catch return error.InvalidWorkerField;
            flags |= bin_req_has_coords;
        } else if (std.mem.eql(u8, field.name, FieldName.y)) {
            if ((seen & 128) != 0) return error.InvalidWorkerField;
            seen |= 128;
            y = parseSignedDecimal(field.value) catch return error.InvalidWorkerField;
            flags |= bin_req_has_coords;
        } else {
            return error.InvalidWorkerField;
        }
    }
    if (((seen & 64) != 0) != ((seen & 128) != 0)) return error.InvalidWorkerField;

    return encodeBinaryRequest(
        buffer,
        sequence,
        hwnd,
        mode,
        flags,
        reaction,
        resolve_deadline,
        payload_bytes,
        x,
        y,
        expected,
        token,
        page,
        cancel_token,
        payload,
        null,
    );
}

pub const ParsedRequest = struct {
    seq_num: u64 = 0,
    hwnd: usize = 0,
    mode: Mode = .browser_context,
    video: []const u8 = "",
    token: []const u8 = "",
    page: []const u8 = "",
    cancel_token: []const u8 = "",
    payload_bytes_num: ?usize = null,
    inline_payload: ?[]const u8 = null,
    payload: []const u8 = "",
    reaction_num: ?u8 = null,
    x_num: ?i32 = null,
    y_num: ?i32 = null,
    resolve_deadline: ?u64 = null,

    pub fn payloadByteCount(self: ParsedRequest) !usize {
        return self.payload_bytes_num orelse error.InvalidNumber;
    }

    pub fn asTyped(self: ParsedRequest) !TypedRequest {
        return switch (self.mode) {
            .browser_context => .{ .browser_context = .{ .hwnd = self.hwnd, .page = self.page } },
            .resolve => .{ .resolve = .{ .hwnd = self.hwnd, .video = self.video, .page = self.page, .deadline = self.resolve_deadline orelse 0 } },
            .verify_input => .{ .verify_input = .{ .hwnd = self.hwnd, .video = self.video, .page = self.page } },
            .verify_chat => .{ .verify_chat = .{ .hwnd = self.hwnd, .video = self.video, .focus_token = self.token, .page = self.page } },
            .chat_focus => .{ .chat_focus = .{ .hwnd = self.hwnd, .video = self.video, .page = self.page } },
            .reactions_show => .{ .reactions_show = .{ .hwnd = self.hwnd, .video = self.video, .page = self.page } },
            .reaction_configure => .{ .reaction_configure = .{ .hwnd = self.hwnd, .payload = self.payload } },
            .reaction_capture => .{ .reaction_capture = .{
                .hwnd = self.hwnd,
                .video = self.video,
                .page = self.page,
                .x = self.x_num orelse return error.InvalidNumber,
                .y = self.y_num orelse return error.InvalidNumber,
            } },
            .reaction_check => .{ .reaction_check = .{ .hwnd = self.hwnd, .video = self.video, .page = self.page } },
            .reaction_send => .{ .reaction_send = .{
                .hwnd = self.hwnd,
                .video = self.video,
                .page = self.page,
                .reaction = self.reaction_num orelse return error.InvalidNumber,
            } },
            .chat_enter => .{ .chat_enter = .{ .hwnd = self.hwnd, .video = self.video, .page = self.page, .cancel_token = self.cancel_token } },
            .chat_clear => .{ .chat_clear = .{ .hwnd = self.hwnd, .video = self.video, .page = self.page, .cancel_token = self.cancel_token } },
            .input_insert => .{ .input_insert = .{
                .hwnd = self.hwnd,
                .video = self.video,
                .page = self.page,
                .cancel_token = self.cancel_token,
                .payload_bytes = try self.payloadByteCount(),
                .inline_payload = self.inline_payload,
            } },
            .verify_and_insert => .{ .verify_and_insert = .{
                .hwnd = self.hwnd,
                .video = self.video,
                .page = self.page,
                .cancel_token = self.cancel_token,
                .payload_bytes = try self.payloadByteCount(),
                .inline_payload = self.inline_payload,
                .focus_token = self.token,
            } },
            .verify_and_enter => .{ .verify_and_enter = .{
                .hwnd = self.hwnd,
                .video = self.video,
                .page = self.page,
                .cancel_token = self.cancel_token,
                .focus_token = self.token,
            } },
            .chat_focus_and_clear => .{ .chat_focus_and_clear = .{
                .hwnd = self.hwnd,
                .video = self.video,
                .page = self.page,
                .cancel_token = self.cancel_token,
            } },
        };
    }

    pub fn parse(frame: []const u8) !ParsedRequest {
        if (frame.len < bin_req_header_bytes or !std.mem.eql(u8, frame[0..4], &binary_magic))
            return error.InvalidWorkerFrame;
        const mode_raw = frame[4];
        if (mode_raw >= @typeInfo(Mode).@"enum".fields.len) return error.InvalidMode;
        const mode_val: Mode = @enumFromInt(mode_raw);
        const flags = frame[5];
        if ((flags & ~bin_req_known_flags) != 0 or frame[7] != 0) return error.InvalidWorkerFrame;
        const has_deadline = (flags & bin_req_has_deadline) != 0;
        const has_payload_bytes = (flags & bin_req_has_payload_bytes) != 0;
        const has_reaction = (flags & bin_req_has_reaction) != 0;
        const has_coords = (flags & bin_req_has_coords) != 0;
        const has_inline_payload = (flags & bin_req_has_inline_payload) != 0;

        const seq_num = std.mem.readInt(u64, frame[8..16], .little);
        const hwnd_u64 = std.mem.readInt(u64, frame[16..24], .little);
        const hwnd = std.math.cast(usize, hwnd_u64) orelse return error.InvalidNumber;
        const deadline_raw = std.mem.readInt(u64, frame[24..32], .little);
        const payload_bytes_u64 = std.mem.readInt(u64, frame[32..40], .little);
        const x_val = std.mem.readInt(i32, frame[40..44], .little);
        const y_val = std.mem.readInt(i32, frame[44..48], .little);
        if (!has_deadline and deadline_raw != 0) return error.InvalidWorkerFrame;
        if (!has_payload_bytes and payload_bytes_u64 != 0) return error.InvalidWorkerFrame;
        if (!has_coords and (x_val != 0 or y_val != 0)) return error.InvalidWorkerFrame;

        var pos: usize = bin_req_header_bytes;
        const video = try readBinarySlice(frame, &pos, true);
        const token = try readBinarySlice(frame, &pos, true);
        const page = try readBinarySlice(frame, &pos, true);
        const cancel_token = try readBinarySlice(frame, &pos, true);
        const payload = try readBinarySlice(frame, &pos, true);
        var inline_payload: ?[]const u8 = null;
        if (has_inline_payload) {
            const ib = try readBinarySlice(frame, &pos, false);
            if (ib.len > inline_payload_max_bytes or ib.len != payload_bytes_u64)
                return error.InvalidWorkerFrame;
            inline_payload = ib;
        }
        if (pos != frame.len) return error.InvalidWorkerFrame;
        try validateRequestSpec(mode_val, flags, frame[6], video, token, page, cancel_token, payload, true);

        return .{
            .seq_num = seq_num,
            .hwnd = hwnd,
            .mode = mode_val,
            .video = video,
            .token = token,
            .page = page,
            .cancel_token = cancel_token,
            .payload_bytes_num = if (has_payload_bytes)
                (std.math.cast(usize, payload_bytes_u64) orelse return error.InvalidNumber)
            else
                null,
            .inline_payload = inline_payload,
            .payload = payload,
            .reaction_num = if (has_reaction) frame[6] else null,
            .x_num = if (has_coords) x_val else null,
            .y_num = if (has_coords) y_val else null,
            .resolve_deadline = if (has_deadline) deadline_raw else null,
        };
    }
};

pub const ParsedReply = struct {
    seq_num: u64 = 0,
    window_num: usize = 0,
    state_kind: State = .unavailable,
    video: []const u8 = "",
    author: []const u8 = "",
    channel: []const u8 = "",
    detail: []const u8 = "",
    page_token: []const u8 = "",
    has_page_token: bool = false,

    pub fn parseStrict(payload: []const u8) !ParsedReply {
        if (payload.len < bin_reply_header_bytes or !std.mem.eql(u8, payload[0..4], &binary_magic))
            return error.InvalidWorkerFrame;
        const state_raw = payload[4];
        if (state_raw >= @typeInfo(State).@"enum".fields.len) return error.InvalidWorkerFrame;
        const state_enum: State = @enumFromInt(state_raw);
        const flags = payload[5];
        if ((flags & ~bin_reply_has_page_token) != 0 or payload[6] != 0 or payload[7] != 0)
            return error.InvalidWorkerFrame;
        const seq_num = std.mem.readInt(u64, payload[8..16], .little);
        const window_u64 = std.mem.readInt(u64, payload[16..24], .little);
        const window_num = std.math.cast(usize, window_u64) orelse return error.InvalidWorkerFrame;

        var pos: usize = bin_reply_header_bytes;
        const video = readBinarySlice(payload, &pos, true) catch |err| return if (err == error.InvalidEncoding) error.InvalidWorkerEncoding else err;
        const author = readBinarySlice(payload, &pos, true) catch |err| return if (err == error.InvalidEncoding) error.InvalidWorkerEncoding else err;
        const channel = readBinarySlice(payload, &pos, true) catch |err| return if (err == error.InvalidEncoding) error.InvalidWorkerEncoding else err;
        const detail = readBinarySlice(payload, &pos, true) catch |err| return if (err == error.InvalidEncoding) error.InvalidWorkerEncoding else err;
        var page_token: []const u8 = "";
        const has_page_token = (flags & bin_reply_has_page_token) != 0;
        if (has_page_token) {
            page_token = readBinarySlice(payload, &pos, true) catch |err| return if (err == error.InvalidEncoding) error.InvalidWorkerEncoding else err;
        }
        if (pos != payload.len) return error.InvalidWorkerFrame;

        return .{
            .seq_num = seq_num,
            .window_num = window_num,
            .state_kind = state_enum,
            .video = video,
            .author = author,
            .channel = channel,
            .detail = detail,
            .page_token = page_token,
            .has_page_token = has_page_token,
        };
    }

    pub fn stateEnum(self: ParsedReply) State {
        return self.state_kind;
    }

    /// Thin compatibility lookup for external callers (`Reply.field`).
    pub fn lookup(self: ParsedReply, name: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, name, FieldName.state)) return self.state_kind.name();
        if (std.mem.eql(u8, name, FieldName.video)) return self.video;
        if (std.mem.eql(u8, name, FieldName.author)) return self.author;
        if (std.mem.eql(u8, name, FieldName.channel)) return self.channel;
        if (std.mem.eql(u8, name, FieldName.detail)) return self.detail;
        if (std.mem.eql(u8, name, FieldName.page_token)) return if (self.has_page_token) self.page_token else null;
        return null;
    }
};

test "worker frame CPB1 binary request and reply parsers enforce strict symmetric fail-closed rules" {
    const t = std.testing;
    var buf: Buffer = undefined;

    // formatBinaryFromFields enforces reserved header, duplicate, encoding, and deadline rules.
    try t.expectError(error.InvalidWorkerField, formatBinaryFromFields(&buf, 1, 2, .browser_context, "", &.{.{ .name = "Seq", .value = "9" }}, null));
    try t.expectError(error.InvalidWorkerField, formatBinaryFromFields(&buf, 1, 2, .browser_context, "a\x00b", &.{}, null));
    try t.expectError(error.InvalidWorkerField, formatBinaryFromFields(&buf, 1, 2, .browser_context, "", &.{.{ .name = "Bad\nKey", .value = "1" }}, null));
    try t.expectError(error.InvalidWorkerField, formatBinaryFromFields(&buf, 1, 2, .resolve, "", &.{}, null));
    try t.expectError(error.InvalidWorkerField, formatBinaryFromFields(&buf, 1, 2, .browser_context, "", &.{}, 999));

    const from_fields = try formatBinaryFromFields(&buf, 7, 123, .reaction_capture, "ZigTest0001", &.{
        .{ .name = FieldName.page_token, .value = "0123456789abcdef0123456789abcdef" },
        .{ .name = FieldName.x, .value = "-42" },
        .{ .name = FieldName.y, .value = "99" },
    }, null);
    const parsed_fields = try ParsedRequest.parse(from_fields[header_bytes..]);
    try t.expectEqual(@as(u64, 7), parsed_fields.seq_num);
    try t.expectEqual(@as(usize, 123), parsed_fields.hwnd);
    try t.expectEqual(Mode.reaction_capture, parsed_fields.mode);
    try t.expectEqualStrings("ZigTest0001", parsed_fields.video);
    try t.expectEqual(@as(?i32, -42), parsed_fields.x_num);
    try t.expectEqual(@as(?i32, 99), parsed_fields.y_num);

    // Non-CPB1 text frames are rejected fail-closed.
    try t.expectError(error.InvalidWorkerFrame, ParsedRequest.parse("Seq=1\nWindow=2\nMode=browser_context\n"));
    try t.expectError(error.InvalidWorkerFrame, ParsedReply.parseStrict("Seq=1\nWindow=2\nState=ok\n"));

    // ModeSpec single table invariants.
    try t.expectEqual(@as(u64, 2500), Mode.chat_focus_and_clear.deadlineMs());
    try t.expectEqual(@as(u64, 2500), Mode.verify_and_insert.deadlineMs());
    try t.expectEqual(@as(u64, 2500), Mode.verify_and_enter.deadlineMs());
    try t.expectEqual(@as(u64, 8000), Mode.chat_focus.deadlineMs());
    try t.expect(Mode.chat_focus_and_clear.spec().changesPage());
    try t.expect(Mode.chat_focus_and_clear.spec().retainsOutcome());
    try t.expect(!Mode.browser_context.spec().retainsOutcome());
    try t.expectEqual(State.cleared, Mode.chat_focus_and_clear.inputOutcomeState().?);

    // TypedRequest CPB1 binary inline payload (<= 16 KiB) skips SHM cleanly.
    const inline_text = "こんにちは🎈";
    const bin_inline = try (TypedRequest{ .verify_and_insert = .{
        .hwnd = 777,
        .video = "ZigTest0001",
        .page = "bind",
        .cancel_token = "0123456789abcdef0123456789abcdef",
        .payload_bytes = inline_text.len,
        .inline_payload = inline_text,
        .focus_token = "fedcba9876543210fedcba9876543210",
    } }).format(&buf, 42);
    const parsed_inline = try ParsedRequest.parse(bin_inline[header_bytes..]);
    try t.expectEqual(@as(u64, 42), parsed_inline.seq_num);
    try t.expectEqual(@as(usize, 777), parsed_inline.hwnd);
    try t.expectEqual(Mode.verify_and_insert, parsed_inline.mode);
    try t.expectEqualStrings(inline_text, parsed_inline.inline_payload.?);
    try t.expectEqual(inline_text.len, try parsed_inline.payloadByteCount());
    try t.expectEqualStrings("fedcba9876543210fedcba9876543210", parsed_inline.token);

    // >16 KiB text uses SHM fallback (inline_payload == null, payload_bytes carries full size).
    const bin_shm = try (TypedRequest{ .verify_and_insert = .{
        .hwnd = 778,
        .page = "bind",
        .cancel_token = "0123456789abcdef0123456789abcdef",
        .payload_bytes = inline_payload_max_bytes + 1,
        .inline_payload = null,
    } }).format(&buf, 43);
    const parsed_shm = try ParsedRequest.parse(bin_shm[header_bytes..]);
    try t.expect(parsed_shm.inline_payload == null);
    try t.expectEqual(inline_payload_max_bytes + 1, try parsed_shm.payloadByteCount());

    // Inline payload exceeding 16 KiB is rejected fail-closed.
    const oversized_inline = [_]u8{'a'} ** (inline_payload_max_bytes + 1);
    try t.expectError(error.InvalidWorkerField, (TypedRequest{ .verify_and_insert = .{
        .hwnd = 779,
        .page = "bind",
        .cancel_token = "0123456789abcdef0123456789abcdef",
        .payload_bytes = oversized_inline.len,
        .inline_payload = &oversized_inline,
    } }).format(&buf, 44));

    // Binary reply round-trip returns length-prefixed frame, sanitizes newlines/NUL, and preserves typed fields.
    var reply_buf: Buffer = undefined;
    const bin_reply_framed = try formatBinaryReply(
        &reply_buf,
        42,
        777,
        .inserted,
        "ZigTest0001",
        "配信者",
        "/@channel",
        "ok\r\nline",
        "0123456789abcdef0123456789abcdef",
    );
    try t.expectEqual(@as(?u32, @intCast(bin_reply_framed.len - header_bytes)), decodeLength(bin_reply_framed[0..header_bytes]));
    const parsed_bin_reply = try ParsedReply.parseStrict(bin_reply_framed[header_bytes..]);
    try t.expectEqual(@as(u64, 42), parsed_bin_reply.seq_num);
    try t.expectEqual(@as(usize, 777), parsed_bin_reply.window_num);
    try t.expectEqual(State.inserted, parsed_bin_reply.stateEnum());
    try t.expectEqualStrings("ZigTest0001", parsed_bin_reply.video);
    try t.expectEqualStrings("配信者", parsed_bin_reply.author);
    try t.expectEqualStrings("/@channel", parsed_bin_reply.channel);
    try t.expectEqualStrings("ok  line", parsed_bin_reply.detail);
    try t.expectEqualStrings("0123456789abcdef0123456789abcdef", parsed_bin_reply.page_token);
    try t.expect(parsed_bin_reply.lookup(FieldName.seq) == null);
    try t.expect(parsed_bin_reply.lookup(FieldName.window) == null);

    // V26-10B [B3]/[B4]: empty signed decimals, half-specified X/Y coords, forbidden video, and disallowed fields are rejected symmetrically.
    try t.expectError(error.InvalidNumber, parseSignedDecimal(""));
    try t.expectError(error.InvalidWorkerField, formatBinaryFromFields(&buf, 1, 2, .reaction_capture, "ZigTest0001", &.{
        .{ .name = FieldName.page_token, .value = "0123456789abcdef0123456789abcdef" },
        .{ .name = FieldName.x, .value = "10" },
    }, null));
    try t.expectError(error.InvalidWorkerField, formatBinaryFromFields(&buf, 1, 2, .reaction_capture, "ZigTest0001", &.{
        .{ .name = FieldName.page_token, .value = "0123456789abcdef0123456789abcdef" },
        .{ .name = FieldName.x, .value = "" },
        .{ .name = FieldName.y, .value = "10" },
    }, null));
    try t.expectError(error.InvalidWorkerField, formatBinaryFromFields(&buf, 1, 2, .browser_context, "ZigTest0001", &.{}, null));
    try t.expectError(error.InvalidWorkerField, formatBinaryFromFields(&buf, 1, 2, .reaction_send, "", &.{
        .{ .name = FieldName.page_token, .value = "0123456789abcdef0123456789abcdef" },
        .{ .name = FieldName.reaction, .value = "1" },
    }, null));
    try t.expectError(error.InvalidWorkerField, formatBinaryFromFields(&buf, 1, 2, .verify_input, "", &.{
        .{ .name = FieldName.payload, .value = "{}" },
    }, null));
    try t.expectEqual(State.wrong_window, Mode.reaction_capture.spec().foregroundLossState().?);
    try t.expectEqual(State.wrong_window, Mode.reaction_check.spec().foregroundLossState().?);
    try t.expectEqual(State.wrong_window, Mode.reaction_send.spec().foregroundLossState().?);
    try t.expect(Mode.reaction_capture.spec().requiresForeground());
    try t.expect(Mode.reaction_check.spec().requiresForeground());
    try t.expect(Mode.reaction_send.spec().requiresForeground());
    try t.expect(Mode.reactions_show.spec().defersReconfirm());
    try t.expect(Mode.reaction_configure.spec().preserves_focus_proof);
    try t.expect(pageToken("0123456789abcdef0123456789abcdef") != null);
    try t.expect(pageToken("0123456789ABCDEF0123456789abcdef") == null);

    // Binary request parser rejects inconsistent flags, non-zero reserved/unused header fields, and out-of-range reaction.
    var bad_req: [bin_req_header_bytes + 10]u8 = undefined;
    @memcpy(bad_req[0..bin_req_header_bytes], bin_shm[header_bytes .. header_bytes + bin_req_header_bytes]);
    @memset(bad_req[bin_req_header_bytes..], 0);
    bad_req[6] = 1;
    try t.expectError(error.InvalidWorkerFrame, ParsedRequest.parse(bad_req[0 .. bin_req_header_bytes + 10]));
    bad_req[5] |= bin_req_has_reaction;
    bad_req[6] = 6;
    try t.expectError(error.InvalidWorkerFrame, ParsedRequest.parse(bad_req[0 .. bin_req_header_bytes + 10]));
    var bad_inline: [bin_req_header_bytes + 12]u8 = @splat(0);
    @memcpy(bad_inline[0..4], &binary_magic);
    bad_inline[4] = @intFromEnum(Mode.browser_context);
    bad_inline[5] = bin_req_has_inline_payload;
    try t.expectError(error.InvalidWorkerFrame, ParsedRequest.parse(&bad_inline));

    // P0-4 symmetric parser checks: reaction_send requires non-empty page and has_reaction; non-reaction modes reject reaction/coords.
    var unscoped_reaction: [bin_req_header_bytes + 10]u8 = @splat(0);
    @memcpy(unscoped_reaction[0..4], &binary_magic);
    unscoped_reaction[4] = @intFromEnum(Mode.reaction_send);
    unscoped_reaction[5] = bin_req_has_reaction;
    unscoped_reaction[6] = 1;
    try t.expectError(error.InvalidWorkerFrame, ParsedRequest.parse(&unscoped_reaction));

    var wrong_mode_coords: [bin_req_header_bytes + 10]u8 = @splat(0);
    @memcpy(wrong_mode_coords[0..4], &binary_magic);
    wrong_mode_coords[4] = @intFromEnum(Mode.browser_context);
    wrong_mode_coords[5] = bin_req_has_coords;
    try t.expectError(error.InvalidWorkerFrame, ParsedRequest.parse(&wrong_mode_coords));
    try t.expectEqual(ResolveFailureKind.automation, resolveFailureFromDetail("WindowUnavailable").?);
    try t.expectEqual(BindKind.focused_only, Mode.verify_and_insert.spec().bind_kind);
    try t.expectEqual(BindKind.focused_only, Mode.verify_and_enter.spec().bind_kind);

    // V33 17A: Reply sanitizer replaces invalid UTF-8 bytes symmetrically with ParsedReply.parseStrict, and ParsedRequest.asTyped round-trips.
    const bad_utf8 = "ok\xff\xfe\r\n日本語\xc3";
    const sanitized_reply = try formatBinaryReply(&buf, 9, 42, .ok, "vid01234567", bad_utf8, "ch", "det\x80", null);
    const parsed_sanitized = try ParsedReply.parseStrict(sanitized_reply[header_bytes..]);
    try t.expectEqualStrings("ok    日本語 ", parsed_sanitized.author);
    try t.expectEqualStrings("det ", parsed_sanitized.detail);

    const typed_src: TypedRequest = .{ .reaction_capture = .{
        .hwnd = 77,
        .video = "ZigTest0001",
        .page = "0123456789abcdef0123456789abcdef",
        .x = -12,
        .y = 345,
    } };
    const encoded_typed = try typed_src.format(&buf, 55);
    const parsed_typed = try (try ParsedRequest.parse(encoded_typed[header_bytes..])).asTyped();
    try t.expectEqual(Mode.reaction_capture, parsed_typed.mode());
    try t.expectEqual(@as(i32, -12), parsed_typed.reaction_capture.x);
    try t.expectEqual(@as(i32, 345), parsed_typed.reaction_capture.y);
}
