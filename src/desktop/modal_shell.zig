//! Parent-locked modal dialog lifecycle (`ParentLockedLifecycle`, `ModalDialogShell`, `ParentRestore`),
//! separated from top-level window skeleton mechanics in `window_shell.zig`.
const std = @import("std");
const windows = @import("desktop_win");
const host_bridge = @import("host_bridge.zig");
const window_shell = @import("window_shell.zig");
const WindowShell = window_shell.WindowShell;
const win = windows.api;

pub const ParentRestore = struct {
    parent: win.HWND,
    generation: u64,
};

/// Shared parent-locked modal dialog lifecycle (`Editor`), unifying
/// `generation`-guarded presentation, `modal_dialog_property` positive tracking,
/// `ModalOwner.lockInPlace`, nested-loop unwind, and symmetric parent restoration.
pub const ModalDialogShell = struct {
    pub const CloseOutcome = struct {
        was_foreground: bool,
        parent: win.HWND,
        had_enabled_parent: bool,
        unlocked: bool,
    };

    pub fn tryEnableParent(parent: win.HWND) bool {
        if (parent == null or win.IsWindow(parent) == 0) return true;
        if (win.IsWindowEnabled(parent) == 0) _ = win.EnableWindow(parent, 1);
        return win.IsWindowEnabled(parent) != 0;
    }

    pub fn confirmWithPort(
        host_port: ?host_bridge.HostPort,
        comptime tag: std.meta.Tag(host_bridge.HostQuery),
        parent: win.HWND,
        text: [:0]const u16,
        title: [:0]const u16,
        flags: win.UINT,
    ) bool {
        if (host_port) |port| {
            if (port.tryQuery(@unionInit(host_bridge.HostQuery, @tagName(tag), .{
                .parent = parent,
                .text = text,
                .title = title,
                .flags = flags,
            }))) |confirmed| return confirmed;
        }
        return windows.messageBoxW(parent, text, title, flags) == win.IDYES;
    }

    pub const PresentOpts = struct {
        parent: win.HWND,
        owner: *windows.ModalOwner,
        show_cmd: c_int,
        show_err: anyerror,
    };

    pub fn presentLocked(
        lifecycle: *const ParentLockedLifecycle,
        expected_generation: u64,
        opts: PresentOpts,
        ctx: anytype,
        comptime resize_fn: fn (@TypeOf(ctx)) void,
    ) !bool {
        const T = @typeInfo(@TypeOf(ctx)).pointer.child;
        return presentLockedRaw(lifecycle, expected_generation, opts, @ptrCast(ctx), window_shell.thunk0(T, resize_fn));
    }

    fn presentLockedRaw(
        lifecycle: *const ParentLockedLifecycle,
        expected_generation: u64,
        opts: PresentOpts,
        ctx: *anyopaque,
        resize_fn: *const fn (*anyopaque) void,
    ) !bool {
        const expected_hwnd = lifecycle.window orelse return false;
        if (!lifecycle.isLive(expected_hwnd, expected_generation)) return false;
        WindowShell.fitAndResizeOnce(expected_hwnd, opts.parent, ctx, resize_fn);
        if (!lifecycle.isLive(expected_hwnd, expected_generation)) return false;
        opts.owner.lockInPlace(opts.parent);
        if (!lifecycle.isLive(expected_hwnd, expected_generation)) return false;
        _ = win.ShowWindow(expected_hwnd, opts.show_cmd);
        if (!lifecycle.isLive(expected_hwnd, expected_generation)) return false;
        if (win.IsWindowVisible(expected_hwnd) == 0) return opts.show_err;
        windows.bringToForeground(expected_hwnd);
        return lifecycle.isLive(expected_hwnd, expected_generation);
    }

    pub fn closeAndRelease(
        shell: *WindowShell,
        owner: *windows.ModalOwner,
        hwnd: win.HWND,
        restore_focus: win.HWND,
    ) CloseOutcome {
        const was_foreground = win.GetForegroundWindow() == hwnd;
        const parent = owner.parent;
        const had_enabled_parent = owner.was_enabled;
        const unlocked = owner.releaseAndRestoreFocus(hwnd, restore_focus);
        var closing_hwnd: win.HWND = hwnd;
        shell.closeWindowWithProp(&closing_hwnd, windows.modal_dialog_property);
        return .{
            .was_foreground = was_foreground,
            .parent = parent,
            .had_enabled_parent = had_enabled_parent,
            .unlocked = unlocked,
        };
    }

    /// Unified `WM_NCDESTROY` cleanup for parent-locked modal dialogs (`Editor`):
    /// removes `modal_dialog_property`, releases the modal owner lock, and deinits `WindowShell`.
    pub fn finishDestroyed(
        shell: *WindowShell,
        owner: *windows.ModalOwner,
        hwnd: win.HWND,
        restore_focus: win.HWND,
    ) bool {
        _ = win.RemovePropW(hwnd, windows.modal_dialog_property);
        const unlocked = owner.releaseAndRestoreFocus(hwnd, restore_focus);
        shell.deinit();
        return unlocked;
    }
};

/// Shared pure parent-locked dialog lifecycle core (`closed` / `opening` / `open` + `generation` +
/// `busy` + `window` + `cancel_pending`) for `Editor`.
pub const ParentLockedLifecycle = struct {
    pub const Phase = enum { closed, opening, open, closing };

    phase: Phase = .closed,
    generation: u64 = 0,
    busy: bool = false,
    window: win.HWND = null,
    cancel_pending: bool = false,

    pub fn beginOpen(self: *ParentLockedLifecycle) u64 {
        self.generation +%= 1;
        self.phase = .opening;
        self.busy = false;
        self.cancel_pending = false;
        return self.generation;
    }

    pub fn markOpen(self: *ParentLockedLifecycle, expected_gen: u64) bool {
        if (self.generation != expected_gen or self.phase != .opening) return false;
        self.phase = .open;
        self.busy = false;
        return true;
    }

    pub fn beginClosing(self: *ParentLockedLifecycle) bool {
        if (self.phase != .open) return false;
        self.phase = .closing;
        return true;
    }

    pub fn cancelClosing(self: *ParentLockedLifecycle, expected_gen: u64) void {
        if (self.generation == expected_gen and self.phase == .closing) {
            self.phase = .open;
        }
    }

    pub fn markClosed(self: *ParentLockedLifecycle) void {
        self.generation +%= 1;
        self.phase = .closed;
        self.busy = false;
        self.window = null;
        self.cancel_pending = false;
    }

    pub fn requestCancelWhileOpening(self: *ParentLockedLifecycle) bool {
        if (self.phase != .opening) return false;
        self.cancel_pending = true;
        return true;
    }

    pub fn isCancelPending(self: ParentLockedLifecycle) bool {
        return self.phase == .opening and self.cancel_pending;
    }

    pub fn isLive(self: ParentLockedLifecycle, expected_hwnd: win.HWND, expected_gen: u64) bool {
        return self.generation == expected_gen and self.window == expected_hwnd and !self.cancel_pending;
    }

    pub fn beginBusy(self: *ParentLockedLifecycle) bool {
        if (self.phase != .open or self.busy) return false;
        self.busy = true;
        return true;
    }

    pub fn endBusy(self: *ParentLockedLifecycle, expected_gen: u64) bool {
        if (self.generation == expected_gen and (self.phase == .open or self.phase == .closing) and self.busy) {
            self.busy = false;
            return true;
        }
        return false;
    }

    pub fn isBusy(self: ParentLockedLifecycle) bool {
        return self.phase == .open and self.busy;
    }

    pub fn isOpening(self: ParentLockedLifecycle) bool {
        return self.phase == .opening;
    }

    pub fn isOpen(self: ParentLockedLifecycle) bool {
        return self.phase == .open;
    }

    pub fn isActive(self: ParentLockedLifecycle) bool {
        return self.phase == .opening or self.phase == .open;
    }
};
