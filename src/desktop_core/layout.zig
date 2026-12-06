const std = @import("std");

/// 4 DIP spacing grid tokens (96 DPI logical units).
pub const Space = struct {
    pub const xs: i32 = 4;
    pub const sm: i32 = 8;
    pub const md: i32 = 12;
    pub const lg: i32 = 16;
};

/// Standard control heights in 96 DPI logical units.
pub const Metrics = struct {
    pub const label: i32 = 20;
    pub const heading: i32 = 22;
    pub const input: i32 = 26;
    pub const button: i32 = 28;
    pub const combo: i32 = 26;
    pub const caption: i32 = 20;

    pub const Resolved = struct {
        label: i32 = Metrics.label,
        heading: i32 = Metrics.heading,
        input: i32 = Metrics.input,
        button: i32 = Metrics.button,
        combo: i32 = Metrics.combo,
        caption: i32 = Metrics.caption,
    };

    fn alignUp4(value: i32) i32 {
        return @divFloor(value + 3, 4) * 4;
    }

    /// Derive logical DIP control heights from measured font line height on the 4 DIP grid,
    /// preserving the 96 DPI minimum floors so standard 10pt UI density stays stable
    /// while preventing clipping when font metrics grow beyond the standard line height.
    pub fn fromFont(dpi: anytype, line_height_px: i32) Resolved {
        const line_dip = @max(1, dpi.fittingUnits(line_height_px));
        const text_dip = alignUp4(line_dip + 1);
        return .{
            .label = @max(Metrics.label, text_dip),
            .heading = @max(Metrics.heading, line_dip + Space.xs),
            .input = @max(Metrics.input, line_dip + Space.sm),
            .button = @max(Metrics.button, text_dip + Space.sm),
            .combo = @max(Metrics.combo, line_dip + Space.sm),
            .caption = @max(Metrics.caption, text_dip),
        };
    }
};

pub const Rect = struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,

    pub fn inset(self: Rect, padding: i32) Rect {
        return .{
            .x = self.x + padding,
            .y = self.y + padding,
            .width = @max(0, self.width - 2 * padding),
            .height = @max(0, self.height - 2 * padding),
        };
    }

    pub fn withHeight(self: Rect, height: i32) Rect {
        return .{ .x = self.x, .y = self.y, .width = self.width, .height = height };
    }
};

/// Returns a Win32 placement rect for a ComboBox by adding dropdown list height
/// without affecting the single-line height tracked by VStack/HStack.
pub fn comboDropdown(rect: Rect, dropdown_height: i32) Rect {
    return .{
        .x = rect.x,
        .y = rect.y,
        .width = rect.width,
        .height = rect.height + dropdown_height,
    };
}

/// Vertical stack layout builder in logical DIP units.
/// Supports top-down stacking, bottom-up anchoring, and middle flex fill
/// without manual height summation.
pub const VStack = struct {
    x: i32,
    start_y: i32,
    cursor_y: i32,
    start_bottom_y: i32,
    bottom_y: i32,
    width: i32,
    gap: i32,
    has_item: bool = false,
    has_bottom: bool = false,

    pub fn init(area: Rect, gap: i32) VStack {
        return .{
            .x = area.x,
            .start_y = area.y,
            .cursor_y = area.y,
            .start_bottom_y = area.y + area.height,
            .bottom_y = area.y + area.height,
            .width = area.width,
            .gap = gap,
        };
    }

    pub fn measure(width: i32, gap: i32) VStack {
        return init(.{ .x = 0, .y = 0, .width = width, .height = 0 }, gap);
    }

    pub fn requiredHeight(self: VStack, vertical_padding: i32) i32 {
        const top_span = self.cursor_y - self.start_y;
        const bottom_span = self.start_bottom_y - self.bottom_y;
        const middle_gap: i32 = if (self.has_item and self.has_bottom) self.gap else 0;
        return 2 * vertical_padding + top_span + middle_gap + bottom_span;
    }

    pub fn row(self: *VStack, height: i32) Rect {
        if (self.has_item) self.cursor_y += self.gap;
        const rect: Rect = .{
            .x = self.x,
            .y = self.cursor_y,
            .width = self.width,
            .height = height,
        };
        self.cursor_y += height;
        self.has_item = true;
        return rect;
    }

    pub fn optionalRow(self: *VStack, visible: bool, height: i32) ?Rect {
        if (!visible) return null;
        return self.row(height);
    }

    pub fn spacer(self: *VStack, amount: i32) void {
        self.cursor_y += amount;
    }

    pub fn bottomRow(self: *VStack, height: i32) Rect {
        if (self.has_bottom) self.bottom_y -= self.gap;
        self.bottom_y -= height;
        self.has_bottom = true;
        return .{
            .x = self.x,
            .y = self.bottom_y,
            .width = self.width,
            .height = height,
        };
    }

    pub fn optionalBottomRow(self: *VStack, visible: bool, height: i32) ?Rect {
        if (!visible) return null;
        return self.bottomRow(height);
    }

    pub fn bottomSpacer(self: *VStack, amount: i32) void {
        self.bottom_y -= amount;
    }

    pub fn fill(self: *VStack, min_height: i32) Rect {
        const top_next = if (self.has_item) self.cursor_y + self.gap else self.cursor_y;
        const bottom_limit = if (self.has_bottom) self.bottom_y - self.gap else self.bottom_y;
        const height = @max(min_height, bottom_limit - top_next);
        return self.row(height);
    }
};

/// Horizontal row layout builder supporting left-fixed, right-fixed, and flex-fill slots.
pub const HStack = struct {
    left: i32,
    right: i32,
    y: i32,
    height: i32,
    gap: i32,
    has_left: bool = false,
    has_right: bool = false,

    pub fn init(area: Rect, gap: i32) HStack {
        return .{
            .left = area.x,
            .right = area.x + area.width,
            .y = area.y,
            .height = area.height,
            .gap = gap,
        };
    }

    pub fn fixed(self: *HStack, width: i32) Rect {
        if (self.has_left) self.left += self.gap;
        const right_limit = if (self.has_right) self.right - self.gap else self.right;
        const available = @max(0, right_limit - self.left);
        const clamped = @min(width, available);
        const rect: Rect = .{
            .x = self.left,
            .y = self.y,
            .width = clamped,
            .height = self.height,
        };
        self.left += clamped;
        self.has_left = true;
        return rect;
    }

    pub fn fixedRight(self: *HStack, width: i32) Rect {
        if (self.has_right) self.right -= self.gap;
        const left_limit = if (self.has_left) self.left + self.gap else self.left;
        const available = @max(0, self.right - left_limit);
        const clamped = @min(width, available);
        self.right -= clamped;
        self.has_right = true;
        return .{
            .x = self.right,
            .y = self.y,
            .width = clamped,
            .height = self.height,
        };
    }

    pub fn spacerRight(self: *HStack, amount: i32) void {
        self.right -= amount;
    }

    pub fn fill(self: *HStack) Rect {
        const start = if (self.has_left) self.left + self.gap else self.left;
        const end = if (self.has_right) self.right - self.gap else self.right;
        const width = @max(0, end - start);
        self.left = start + width;
        self.has_left = true;
        return .{
            .x = start,
            .y = self.y,
            .width = width,
            .height = self.height,
        };
    }

    pub fn remainingWidth(self: HStack) i32 {
        const start = if (self.has_left) self.left + self.gap else self.left;
        const end = if (self.has_right) self.right - self.gap else self.right;
        return @max(0, end - start);
    }

    pub fn splitEqual(self: *HStack, comptime count: usize) [count]Rect {
        comptime std.debug.assert(count > 0);
        const area = self.fill();
        const total_gap: i32 = self.gap * @as(i32, @intCast(count - 1));
        const available = @max(0, area.width - total_gap);
        const slot_width = @divTrunc(available, @as(i32, @intCast(count)));
        var rects: [count]Rect = undefined;
        for (0..count) |i| {
            const x = area.x + @as(i32, @intCast(i)) * (slot_width + self.gap);
            rects[i] = .{
                .x = x,
                .y = area.y,
                .width = slot_width,
                .height = area.height,
            };
        }
        return rects;
    }
};

/// Layout placement helper that performs Win32 placement when `shell != null` and acts as a
/// zero-cost no-op during measure-only passes (`shell == null`), eliminating scattered `if (apply)` branches.
pub fn Placer(comptime Shell: type) type {
    return struct {
        shell: ?*Shell,

        pub fn init(shell: ?*Shell) @This() {
            return .{ .shell = shell };
        }

        pub inline fn stack(self: @This(), area: Rect, gap: i32) VStack {
            return if (self.shell != null) VStack.init(area, gap) else VStack.measure(area.width, gap);
        }

        pub inline fn place(self: @This(), hwnd: anytype, rect: Rect) void {
            if (self.shell) |s| s.placeRect(hwnd, rect);
        }
    };
}

test "VStack bottom anchoring and fill eliminate manual height summation" {
    const area = (Rect{ .x = 0, .y = 0, .width = 400, .height = 300 }).inset(Space.md);
    var stack = VStack.init(area, Space.sm);
    const header = stack.row(20);
    const footer = stack.bottomRow(28);
    try std.testing.expectEqual(@as(?Rect, null), stack.optionalBottomRow(false, 40));
    const status = stack.bottomRow(20);
    const middle = stack.fill(40);
    try std.testing.expectEqual(Rect{ .x = 12, .y = 12, .width = 376, .height = 20 }, header);
    try std.testing.expectEqual(Rect{ .x = 12, .y = 260, .width = 376, .height = 28 }, footer);
    try std.testing.expectEqual(Rect{ .x = 12, .y = 232, .width = 376, .height = 20 }, status);
    // top_next = 12 + 20 + 8 = 40; bottom_limit = 232 - 8 = 224; height = 184
    try std.testing.expectEqual(Rect{ .x = 12, .y = 40, .width = 376, .height = 184 }, middle);
    try std.testing.expect(stack.cursor_y <= stack.bottom_y - stack.gap);
    _ = stack.row(10);
    try std.testing.expect(stack.cursor_y > stack.bottom_y - stack.gap);
}

test "HStack splitEqual divides available width evenly with gaps" {
    var row = HStack.init(.{ .x = 12, .y = 10, .width = 320, .height = 28 }, Space.sm);
    const halves = row.splitEqual(2);
    try std.testing.expectEqual(Rect{ .x = 12, .y = 10, .width = 156, .height = 28 }, halves[0]);
    try std.testing.expectEqual(Rect{ .x = 176, .y = 10, .width = 156, .height = 28 }, halves[1]);
}

test "Metrics.fromFont preserves floors at standard line height and expands for taller fonts" {
    const MockDpi = struct {
        scale: u32,
        pub fn fittingUnits(self: @This(), px: i32) i32 {
            return @intCast(@divFloor(@as(i64, px) * 96 + 47, self.scale));
        }
    };
    const standard = Metrics.fromFont(MockDpi{ .scale = 96 }, 18);
    try std.testing.expectEqual(Metrics.label, standard.label);
    try std.testing.expectEqual(Metrics.button, standard.button);
    const large = Metrics.fromFont(MockDpi{ .scale = 96 }, 24);
    try std.testing.expectEqual(@as(i32, 28), large.label);
    try std.testing.expectEqual(@as(i32, 36), large.button);
}

test "VStack.measure computes exact minimum required height from a single layout definition" {
    var stack = VStack.measure(360, Space.xs);
    _ = stack.row(20);
    stack.spacer(Space.xs);
    _ = stack.row(26);
    _ = stack.bottomRow(28);
    _ = stack.optionalBottomRow(true, 32);
    _ = stack.fill(56);
    // top: 20 + 4(spacer) + 4(gap) + 26 + 4(gap) + 56 = 114
    // middle gap: 4
    // bottom: 28 + 4(gap) + 32 = 64
    // padding: 2 * 12 = 24 -> total = 206
    try std.testing.expectEqual(@as(i32, 206), stack.requiredHeight(Space.md));
}

test "VStack stacks rows, skips hidden rows, and fills remaining flex height" {
    const area = (Rect{ .x = 0, .y = 0, .width = 400, .height = 300 }).inset(Space.md);
    var stack = VStack.init(area, Space.sm);
    const r1 = stack.row(20);
    try std.testing.expectEqual(Rect{ .x = 12, .y = 12, .width = 376, .height = 20 }, r1);
    try std.testing.expectEqual(@as(?Rect, null), stack.optionalRow(false, 60));
    const r2 = stack.row(26);
    try std.testing.expectEqual(Rect{ .x = 12, .y = 40, .width = 376, .height = 26 }, r2);
    _ = stack.bottomRow(32);
    const r3 = stack.fill(28);
    // next_y = 66 + 8 = 74, bottom_limit = (288 - 32) - 8 = 248 -> height = 174
    try std.testing.expectEqual(@as(i32, 74), r3.y);
    try std.testing.expectEqual(@as(i32, 174), r3.height);
}

test "HStack allocates left, right, and fill slots without overlap" {
    var row = HStack.init(.{ .x = 12, .y = 12, .width = 500, .height = 28 }, Space.sm);
    const left = row.fixed(100);
    const right = row.fixedRight(110);
    const middle = row.fill();
    try std.testing.expectEqual(Rect{ .x = 12, .y = 12, .width = 100, .height = 28 }, left);
    try std.testing.expectEqual(Rect{ .x = 402, .y = 12, .width = 110, .height = 28 }, right);
    try std.testing.expectEqual(Rect{ .x = 120, .y = 12, .width = 274, .height = 28 }, middle);
    const combo = comboDropdown(middle, 180);
    try std.testing.expectEqual(@as(i32, 208), combo.height);
}

test "HStack preserves gap between opposing fixed and fixedRight controls" {
    var row = HStack.init(.{ .x = 0, .y = 0, .width = 200, .height = 28 }, Space.sm);
    const left = row.fixed(120);
    const right = row.fixedRight(100);
    try std.testing.expectEqual(@as(i32, 120), left.width);
    try std.testing.expectEqual(@as(i32, 128), right.x);
    try std.testing.expectEqual(@as(i32, 72), right.width);
    try std.testing.expect(left.x + left.width + Space.sm <= right.x);

    var rev = HStack.init(.{ .x = 0, .y = 0, .width = 200, .height = 28 }, Space.sm);
    const r = rev.fixedRight(120);
    const l = rev.fixed(100);
    try std.testing.expectEqual(@as(i32, 80), r.x);
    try std.testing.expectEqual(@as(i32, 72), l.width);
    try std.testing.expect(l.x + l.width + Space.sm <= r.x);
}
