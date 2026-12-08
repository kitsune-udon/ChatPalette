//! Isolated Win32 subclass and pointer/IME interaction controller for the Palette Danmaku list
//! and search box (hover tracking, quick-insert button press/release, cursor feedback, IME guard,
//! and keyboard list stepping).
const windows = @import("desktop_win");
const card_renderer = @import("palette_card_renderer.zig");
const win = windows.api;

pub const Callbacks = struct {
    ctx: *anyopaque,
    is_interactive: *const fn (*anyopaque) bool,
    row_count: *const fn (*anyopaque) usize,
    dpi: *const fn (*anyopaque) windows.Dpi,
    quick_insert_enabled: *const fn (*anyopaque) bool,
    select_and_notify: *const fn (*anyopaque, usize) void,
    request_insert: *const fn (*anyopaque) void,
    step_selection: *const fn (*anyopaque, i32) void,
};

pub const ListInteraction = struct {
    const list_subclass_id: win.UINT_PTR = 2;
    const search_subclass_id: win.UINT_PTR = 3;

    callbacks: ?Callbacks = null,
    hover_index: ?usize = null,
    hover_insert: bool = false,
    pressed_insert_index: ?usize = null,
    tracking_mouse: bool = false,
    search_composing: bool = false,

    pub fn attach(self: *ListInteraction, list: win.HWND, search: win.HWND, callbacks: Callbacks) !void {
        self.callbacks = callbacks;
        if (win.SetWindowSubclass(list, listSubclassProc, list_subclass_id, @intFromPtr(self)) == 0)
            return error.CreatePaletteControl;
        if (win.SetWindowSubclass(search, searchSubclassProc, search_subclass_id, @intFromPtr(self)) == 0)
            return error.CreatePaletteControl;
    }

    pub fn clearHover(self: *ListInteraction, list: win.HWND, row_count: usize) void {
        const old_hover = self.hover_index;
        self.hover_index = null;
        self.hover_insert = false;
        self.pressed_insert_index = null;
        self.tracking_mouse = false;
        if (old_hover) |idx| {
            if (idx < row_count and list != null) windows.listRedrawItem(list, idx);
        }
    }

    pub fn resetHoverSilent(self: *ListInteraction) void {
        self.hover_index = null;
        self.hover_insert = false;
        self.pressed_insert_index = null;
    }

    fn updateHoverAt(self: *ListInteraction, list: win.HWND, x: i32, y: i32) void {
        const cb = self.callbacks orelse return;
        if (!cb.is_interactive(cb.ctx)) return;
        const count = cb.row_count(cb.ctx);
        const dpi = cb.dpi(cb.ctx);
        const quick_enabled = cb.quick_insert_enabled(cb.ctx);
        const next_idx = windows.listHitTest(list, x, y);
        var next_insert = false;
        if (next_idx) |idx| {
            if (idx < count and quick_enabled) {
                if (windows.listItemRect(list, idx)) |rc| {
                    next_insert = card_renderer.pointInRect(card_renderer.insertActionRect(dpi, rc), x, y);
                }
            }
        }
        const prev_idx = self.hover_index;
        const prev_insert = self.hover_insert;
        if (prev_idx != next_idx or prev_insert != next_insert) {
            self.hover_index = next_idx;
            self.hover_insert = next_insert;
            if (prev_idx) |old| if (old < count) windows.listRedrawItem(list, old);
            if (next_idx) |cur| if (cur < count) windows.listRedrawItem(list, cur);
        }
        if (!self.tracking_mouse and list != null) {
            var tme: win.TRACKMOUSEEVENT = .{
                .dwFlags = win.TME_LEAVE,
                .hwndTrack = list,
            };
            if (win.TrackMouseEvent(&tme) != 0) self.tracking_mouse = true;
        }
    }

    fn hitQuickInsert(self: *const ListInteraction, list: win.HWND, x: i32, y: i32) ?usize {
        const cb = self.callbacks orelse return null;
        if (!cb.is_interactive(cb.ctx) or !cb.quick_insert_enabled(cb.ctx)) return null;
        const hit = windows.listHitTest(list, x, y) orelse return null;
        if (hit >= cb.row_count(cb.ctx)) return null;
        const rc = windows.listItemRect(list, hit) orelse return null;
        if (!card_renderer.pointInRect(card_renderer.insertActionRect(cb.dpi(cb.ctx), rc), x, y)) return null;
        return hit;
    }
};

fn listSubclassProc(
    hwnd: win.HWND,
    message: win.UINT,
    wparam: win.WPARAM,
    lparam: win.LPARAM,
    id: win.UINT_PTR,
    ref: win.DWORD_PTR,
) callconv(.winapi) win.LRESULT {
    if (message == win.WM_NCDESTROY) _ = win.RemoveWindowSubclass(hwnd, listSubclassProc, id);
    const state: *ListInteraction = @ptrFromInt(ref);
    switch (message) {
        win.WM_MOUSEMOVE => {
            const x: i32 = @as(i16, @bitCast(windows.low(@bitCast(lparam))));
            const y: i32 = @as(i16, @bitCast(windows.high(@bitCast(lparam))));
            state.updateHoverAt(hwnd, x, y);
        },
        win.WM_MOUSELEAVE => {
            if (state.callbacks) |cb| state.clearHover(hwnd, cb.row_count(cb.ctx));
        },
        win.WM_SETCURSOR => {
            if (state.callbacks) |cb| {
                if (windows.low(@bitCast(lparam)) == 1 and state.hover_insert and cb.quick_insert_enabled(cb.ctx)) {
                    _ = win.SetCursor(win.LoadCursorW(null, win.IDC_HAND));
                    return 1;
                }
            }
        },
        win.WM_LBUTTONDOWN => {
            const x: i32 = @as(i16, @bitCast(windows.low(@bitCast(lparam))));
            const y: i32 = @as(i16, @bitCast(windows.high(@bitCast(lparam))));
            if (state.hitQuickInsert(hwnd, x, y)) |hit| {
                state.pressed_insert_index = hit;
                if (state.callbacks) |cb| cb.select_and_notify(cb.ctx, hit);
                return 0;
            }
            state.pressed_insert_index = null;
        },
        win.WM_LBUTTONUP => {
            if (state.pressed_insert_index) |pressed| {
                state.pressed_insert_index = null;
                const x: i32 = @as(i16, @bitCast(windows.low(@bitCast(lparam))));
                const y: i32 = @as(i16, @bitCast(windows.high(@bitCast(lparam))));
                if (state.hitQuickInsert(hwnd, x, y)) |hit| {
                    if (hit == pressed) {
                        if (state.callbacks) |cb| cb.request_insert(cb.ctx);
                    }
                }
                return 0;
            }
        },
        win.WM_CANCELMODE => {
            state.pressed_insert_index = null;
        },
        else => {},
    }
    return win.DefSubclassProc(hwnd, message, wparam, lparam);
}

fn searchSubclassProc(
    hwnd: win.HWND,
    message: win.UINT,
    wparam: win.WPARAM,
    lparam: win.LPARAM,
    id: win.UINT_PTR,
    ref: win.DWORD_PTR,
) callconv(.winapi) win.LRESULT {
    if (message == win.WM_NCDESTROY) _ = win.RemoveWindowSubclass(hwnd, searchSubclassProc, id);
    const state: *ListInteraction = @ptrFromInt(ref);
    switch (message) {
        win.WM_IME_STARTCOMPOSITION => state.search_composing = true,
        win.WM_IME_ENDCOMPOSITION => state.search_composing = false,
        win.WM_KEYDOWN => if (!state.search_composing) {
            if (state.callbacks) |cb| {
                const delta: ?i32 = switch (wparam) {
                    win.VK_DOWN => 1,
                    win.VK_UP => -1,
                    win.VK_NEXT => 5,
                    win.VK_PRIOR => -5,
                    else => null,
                };
                if (delta) |d| {
                    cb.step_selection(cb.ctx, d);
                    return 0;
                }
            }
        },
        else => {},
    }
    return win.DefSubclassProc(hwnd, message, wparam, lparam);
}
