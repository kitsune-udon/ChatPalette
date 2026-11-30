//! Pure-Zig Win64 ABI declarations for the Desktop layer and integration tests (zero `@cImport`).
//! Re-exports shared OS primitives from `win_abi_core` and adds UI-only Win32/GDI declarations.
const std = @import("std");
const core = @import("win_abi_core");

// ── Re-exported core OS scalar & handle types ────────────────────────────────
pub const BOOL = core.BOOL;
pub const BYTE = core.BYTE;
pub const WORD = core.WORD;
pub const DWORD = core.DWORD;
pub const ULONG = core.ULONG;
pub const UINT = core.UINT;
pub const LONG = core.LONG;
pub const INT = core.INT;
pub const SHORT = core.SHORT;
pub const USHORT = core.USHORT;
pub const WCHAR = core.WCHAR;
pub const ATOM = core.ATOM;
pub const COLORREF = core.COLORREF;
pub const HRESULT = core.HRESULT;
pub const WPARAM = core.WPARAM;
pub const LPARAM = core.LPARAM;
pub const LRESULT = core.LRESULT;
pub const UINT_PTR = core.UINT_PTR;
pub const DWORD_PTR = core.DWORD_PTR;
pub const ULONG_PTR = core.ULONG_PTR;
pub const LONG_PTR = core.LONG_PTR;

pub const HANDLE = core.HANDLE;
pub const INVALID_HANDLE_VALUE = core.INVALID_HANDLE_VALUE;
pub const HWND = core.HWND;
pub const HDC = ?*anyopaque;
pub const HFONT = ?*anyopaque;
pub const HBRUSH = ?*anyopaque;
pub const HICON = ?*anyopaque;
pub const HCURSOR = ?*anyopaque;
pub const HINSTANCE = core.HINSTANCE;
pub const HMODULE = core.HMODULE;
pub const HMENU = ?*anyopaque;
pub const HMONITOR = ?*anyopaque;
pub const HHOOK = ?*anyopaque;
pub const HDWP = ?*anyopaque;
pub const HGDIOBJ = ?*anyopaque;
pub const HKL = ?*anyopaque;
pub const HRGN = ?*anyopaque;
pub const DPI_AWARENESS_CONTEXT = ?*anyopaque;

pub const LPCWSTR = core.LPCWSTR;
pub const LPWSTR = core.LPWSTR;
pub const LPCSTR = core.LPCSTR;
pub const LPVOID = core.LPVOID;
pub const LPCVOID = core.LPCVOID;
pub const GUID = core.GUID;

pub const WNDPROC = *const fn (HWND, UINT, WPARAM, LPARAM) callconv(.winapi) LRESULT;
pub const HOOKPROC = *const fn (c_int, WPARAM, LPARAM) callconv(.winapi) LRESULT;
pub const WNDENUMPROC = *const fn (HWND, LPARAM) callconv(.winapi) BOOL;
pub const SUBCLASSPROC = *const fn (HWND, UINT, WPARAM, LPARAM, UINT_PTR, DWORD_PTR) callconv(.winapi) LRESULT;
pub const FARPROC = *const fn () callconv(.winapi) isize;

// ── Special pseudo-handles & sentinel constants ──────────────────────────────
pub const HWND_TOP: HWND = null;
pub const HWND_TOPMOST: HWND = @ptrFromInt(std.math.maxInt(usize));
pub const CW_USEDEFAULT: c_int = @bitCast(@as(u32, 0x8000_0000));
pub const INFINITE = core.INFINITE;

pub const DPI_AWARENESS_CONTEXT_SYSTEM_AWARE: DPI_AWARENESS_CONTEXT = @ptrFromInt(@as(usize, @bitCast(@as(isize, -2))));
pub const DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2: DPI_AWARENESS_CONTEXT = @ptrFromInt(@as(usize, @bitCast(@as(isize, -4))));
pub const DPI_AWARENESS_UNAWARE: c_int = 0;
pub const DPI_AWARENESS_SYSTEM_AWARE: c_int = 1;
pub const DPI_AWARENESS_PER_MONITOR_AWARE: c_int = 2;

// ── Error, wait, file, pipe, process, and job constants (from win_abi_core) ──
pub const WAIT_OBJECT_0 = core.WAIT_OBJECT_0;
pub const WAIT_ABANDONED = core.WAIT_ABANDONED;
pub const WAIT_TIMEOUT = core.WAIT_TIMEOUT;
pub const WAIT_FAILED = core.WAIT_FAILED;

pub const ERROR_FILE_NOT_FOUND = core.ERROR_FILE_NOT_FOUND;
pub const ERROR_ACCESS_DENIED = core.ERROR_ACCESS_DENIED;
pub const ERROR_INVALID_HANDLE = core.ERROR_INVALID_HANDLE;
pub const ERROR_BROKEN_PIPE = core.ERROR_BROKEN_PIPE;
pub const ERROR_SEM_TIMEOUT = core.ERROR_SEM_TIMEOUT;
pub const ERROR_INSUFFICIENT_BUFFER = core.ERROR_INSUFFICIENT_BUFFER;
pub const ERROR_ALREADY_EXISTS = core.ERROR_ALREADY_EXISTS;
pub const ERROR_NO_DATA = core.ERROR_NO_DATA;
pub const ERROR_PIPE_CONNECTED = core.ERROR_PIPE_CONNECTED;
pub const ERROR_IO_PENDING = core.ERROR_IO_PENDING;
pub const ERROR_CLASS_ALREADY_EXISTS: DWORD = 1410;

pub const GENERIC_READ = core.GENERIC_READ;
pub const GENERIC_WRITE = core.GENERIC_WRITE;
pub const FILE_SHARE_READ = core.FILE_SHARE_READ;
pub const FILE_SHARE_WRITE = core.FILE_SHARE_WRITE;
pub const FILE_SHARE_DELETE = core.FILE_SHARE_DELETE;
pub const OPEN_EXISTING = core.OPEN_EXISTING;
pub const FILE_ATTRIBUTE_NORMAL = core.FILE_ATTRIBUTE_NORMAL;
pub const FILE_FLAG_FIRST_PIPE_INSTANCE = core.FILE_FLAG_FIRST_PIPE_INSTANCE;
pub const FILE_FLAG_OVERLAPPED = core.FILE_FLAG_OVERLAPPED;
pub const PIPE_ACCESS_DUPLEX = core.PIPE_ACCESS_DUPLEX;
pub const PIPE_TYPE_BYTE = core.PIPE_TYPE_BYTE;
pub const PIPE_READMODE_BYTE = core.PIPE_READMODE_BYTE;
pub const PIPE_WAIT = core.PIPE_WAIT;
pub const PIPE_REJECT_REMOTE_CLIENTS = core.PIPE_REJECT_REMOTE_CLIENTS;

pub const EVENT_MODIFY_STATE = core.EVENT_MODIFY_STATE;
pub const SYNCHRONIZE = core.SYNCHRONIZE;
pub const PROCESS_TERMINATE = core.PROCESS_TERMINATE;
pub const PROCESS_QUERY_LIMITED_INFORMATION = core.PROCESS_QUERY_LIMITED_INFORMATION;
pub const CREATE_SUSPENDED = core.CREATE_SUSPENDED;
pub const CREATE_NO_WINDOW = core.CREATE_NO_WINDOW;
pub const DEBUG_PROCESS = core.DEBUG_PROCESS;
pub const STARTF_USESTDHANDLES = core.STARTF_USESTDHANDLES;
pub const LOAD_LIBRARY_SEARCH_SYSTEM32 = core.LOAD_LIBRARY_SEARCH_SYSTEM32;

pub const STD_INPUT_HANDLE = core.STD_INPUT_HANDLE;
pub const STD_OUTPUT_HANDLE = core.STD_OUTPUT_HANDLE;
pub const STD_ERROR_HANDLE = core.STD_ERROR_HANDLE;

pub const FIND_FROMSTART: DWORD = 0x0040_0000;

pub const JobObjectBasicAccountingInformation = core.JobObjectBasicAccountingInformation;
pub const JobObjectBasicProcessIdList = core.JobObjectBasicProcessIdList;

pub const EXCEPTION_DEBUG_EVENT: DWORD = 1;
pub const CREATE_PROCESS_DEBUG_EVENT: DWORD = 3;
pub const LOAD_DLL_DEBUG_EVENT: DWORD = 6;
pub const EXCEPTION_BREAKPOINT: DWORD = 0x8000_0003;
pub const EXCEPTION_SINGLE_STEP: DWORD = 0x8000_0004;
pub const DBG_CONTINUE: DWORD = 0x0001_0002;
pub const DBG_EXCEPTION_NOT_HANDLED: DWORD = 0x8001_0001;

// ── Window styles, messages, controls, and notifications ─────────────────────
pub const WS_OVERLAPPED: DWORD = 0x0000_0000;
pub const WS_POPUP: DWORD = 0x8000_0000;
pub const WS_CHILD: DWORD = 0x4000_0000;
pub const WS_VISIBLE: DWORD = 0x1000_0000;
pub const WS_DISABLED: DWORD = 0x0800_0000;
pub const WS_CLIPSIBLINGS: DWORD = 0x0400_0000;
pub const WS_CLIPCHILDREN: DWORD = 0x0200_0000;
pub const WS_CAPTION: DWORD = 0x00C0_0000;
pub const WS_BORDER: DWORD = 0x0080_0000;
pub const WS_VSCROLL: DWORD = 0x0020_0000;
pub const WS_HSCROLL: DWORD = 0x0010_0000;
pub const WS_SYSMENU: DWORD = 0x0008_0000;
pub const WS_THICKFRAME: DWORD = 0x0004_0000;
pub const WS_MINIMIZEBOX: DWORD = 0x0002_0000;
pub const WS_MAXIMIZEBOX: DWORD = 0x0001_0000;
pub const WS_TABSTOP: DWORD = 0x0001_0000;
pub const WS_OVERLAPPEDWINDOW: DWORD = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_THICKFRAME | WS_MINIMIZEBOX | WS_MAXIMIZEBOX;

pub const WS_EX_DLGMODALFRAME: DWORD = 0x0000_0001;
pub const WS_EX_TOPMOST: DWORD = 0x0000_0008;
pub const WS_EX_TRANSPARENT: DWORD = 0x0000_0020;
pub const WS_EX_TOOLWINDOW: DWORD = 0x0000_0080;
pub const WS_EX_CLIENTEDGE: DWORD = 0x0000_0200;
pub const WS_EX_CONTROLPARENT: DWORD = 0x0001_0000;
pub const WS_EX_LAYERED: DWORD = 0x0008_0000;
pub const WS_EX_NOACTIVATE: DWORD = 0x0800_0000;

pub const BS_DEFPUSHBUTTON: DWORD = 0x0000_0001;
pub const CBS_DROPDOWNLIST: DWORD = 0x0000_0003;
pub const ES_MULTILINE: DWORD = 0x0000_0004;
pub const ES_AUTOVSCROLL: DWORD = 0x0000_0040;
pub const ES_AUTOHSCROLL: DWORD = 0x0000_0080;
pub const ES_READONLY: DWORD = 0x0000_0800;
pub const SS_NOPREFIX: DWORD = 0x0000_0080;

pub const GWL_STYLE: c_int = -16;
pub const GWL_EXSTYLE: c_int = -20;
pub const GWLP_USERDATA: c_int = -21;
pub const GW_OWNER: UINT = 4;
pub const GW_ENABLEDPOPUP: UINT = 6;
pub const GA_ROOT: UINT = 2;

pub const SW_HIDE: c_int = 0;
pub const SW_SHOWNORMAL: c_int = 1;
pub const SW_SHOWNOACTIVATE: c_int = 4;
pub const SW_SHOW: c_int = 5;
pub const SW_SHOWMINNOACTIVE: c_int = 7;
pub const SW_SHOWNA: c_int = 8;
pub const SW_RESTORE: c_int = 9;

pub const SWP_NOSIZE: UINT = 0x0001;
pub const SWP_NOMOVE: UINT = 0x0002;
pub const SWP_NOZORDER: UINT = 0x0004;
pub const SWP_NOACTIVATE: UINT = 0x0010;
pub const SWP_SHOWWINDOW: UINT = 0x0040;
pub const SWP_NOSENDCHANGING: UINT = 0x0400;

pub const RDW_INVALIDATE: UINT = 0x0001;
pub const RDW_ERASE: UINT = 0x0004;
pub const RDW_ALLCHILDREN: UINT = 0x0080;
pub const RDW_UPDATENOW: UINT = 0x0100;

pub const LWA_ALPHA: DWORD = 0x0000_0002;
pub const MA_NOACTIVATE: LRESULT = 3;
pub const WA_INACTIVE: u16 = 0;
pub const SIZE_MINIMIZED: WPARAM = 1;

pub const PM_NOREMOVE: UINT = 0x0000;
pub const PM_REMOVE: UINT = 0x0001;
pub const QS_ALLINPUT: DWORD = 0x04FF;
pub const MWMO_INPUTAVAILABLE: DWORD = 0x0004;
pub const SMTO_BLOCK: UINT = 0x0001;
pub const SMTO_ABORTIFHUNG: UINT = 0x0002;

pub const WM_NULL: UINT = 0x0000;
pub const WM_SIZE: UINT = 0x0005;
pub const WM_ACTIVATE: UINT = 0x0006;
pub const WM_SETFOCUS: UINT = 0x0007;
pub const WM_ENABLE: UINT = 0x000A;
pub const WM_SETREDRAW: UINT = 0x000B;
pub const WM_SETTEXT: UINT = 0x000C;
pub const WM_GETTEXT: UINT = 0x000D;
pub const WM_GETTEXTLENGTH: UINT = 0x000E;
pub const WM_PAINT: UINT = 0x000F;
pub const WM_CLOSE: UINT = 0x0010;
pub const WM_QUERYENDSESSION: UINT = 0x0011;
pub const WM_QUIT: UINT = 0x0012;
pub const WM_ERASEBKGND: UINT = 0x0014;
pub const WM_SYSCOLORCHANGE: UINT = 0x0015;
pub const WM_ENDSESSION: UINT = 0x0016;
pub const WM_SHOWWINDOW: UINT = 0x0018;
pub const WM_SETTINGCHANGE: UINT = 0x001A;
pub const WM_CANCELMODE: UINT = 0x001F;
pub const WM_SETCURSOR: UINT = 0x0020;
pub const WM_MOUSEACTIVATE: UINT = 0x0021;
pub const WM_GETMINMAXINFO: UINT = 0x0024;
pub const WM_SETFONT: UINT = 0x0030;
pub const WM_NOTIFY: UINT = 0x004E;
pub const WM_NCCREATE: UINT = 0x0081;
pub const WM_NCDESTROY: UINT = 0x0082;
pub const WM_NCHITTEST: UINT = 0x0084;
pub const WM_GETDLGCODE: UINT = 0x0087;
pub const WM_KEYDOWN: UINT = 0x0100;
pub const WM_KEYUP: UINT = 0x0101;
pub const WM_CHAR: UINT = 0x0102;
pub const WM_SYSKEYDOWN: UINT = 0x0104;
pub const WM_SYSKEYUP: UINT = 0x0105;
pub const WM_COMMAND: UINT = 0x0111;
pub const WM_TIMER: UINT = 0x0113;
pub const WM_HSCROLL: UINT = 0x0114;
pub const WM_VSCROLL: UINT = 0x0115;
pub const WM_CTLCOLORBTN: UINT = 0x0135;
pub const WM_CTLCOLORSTATIC: UINT = 0x0138;
pub const WM_MOUSEMOVE: UINT = 0x0200;
pub const WM_LBUTTONDOWN: UINT = 0x0201;
pub const WM_LBUTTONUP: UINT = 0x0202;
pub const WM_LBUTTONDBLCLK: UINT = 0x0203;
pub const WM_RBUTTONUP: UINT = 0x0205;
pub const WM_MOUSEWHEEL: UINT = 0x020A;
pub const WM_ENTERMENULOOP: UINT = 0x0211;
pub const WM_EXITMENULOOP: UINT = 0x0212;
pub const WM_ENTERSIZEMOVE: UINT = 0x0231;
pub const WM_EXITSIZEMOVE: UINT = 0x0232;
pub const WM_IME_NOTIFY: UINT = 0x0282;
pub const WM_IME_CHAR: UINT = 0x0286;
pub const WM_DPICHANGED: UINT = 0x02E0;
pub const WM_COPY: UINT = 0x0301;
pub const WM_THEMECHANGED: UINT = 0x031A;
pub const WM_APP: UINT = 0x8000;

pub const DM_GETDEFID: UINT = 0x0400;
pub const DC_HASDEFID: u16 = 0x534B;
pub const DLGC_WANTTAB: LRESULT = 0x0002;
pub const DLGC_WANTALLKEYS: LRESULT = 0x0004;

pub const BM_CLICK: UINT = 0x00F5;
pub const BN_CLICKED: u16 = 0;
pub const EN_CHANGE: u16 = 0x0300;
pub const CBN_SELCHANGE: u16 = 1;

pub const EM_GETSEL: UINT = 0x00B0;
pub const EM_SETSEL: UINT = 0x00B1;
pub const EM_GETLINECOUNT: UINT = 0x00BA;
pub const EM_LIMITTEXT: UINT = 0x00C5;
pub const EM_GETFIRSTVISIBLELINE: UINT = 0x00CE;

pub const CB_ADDSTRING: UINT = 0x0143;
pub const CB_GETCOUNT: UINT = 0x0146;
pub const CB_GETCURSEL: UINT = 0x0147;
pub const CB_RESETCONTENT: UINT = 0x014B;
pub const CB_SETCURSEL: UINT = 0x014E;
pub const CB_SHOWDROPDOWN: UINT = 0x014F;
pub const CB_GETDROPPEDSTATE: UINT = 0x0157;
pub const CB_ERR: LRESULT = -1;
pub const CB_ERRSPACE: LRESULT = -2;
pub const LB_ADDSTRING: UINT = 0x0180;
pub const LB_ERRSPACE: LRESULT = -2;

// ── Scrollbar, menu, message box, hook, input, and virtual keys ──────────────
pub const SB_HORZ: c_int = 0;
pub const SB_VERT: c_int = 1;
pub const SB_LINEUP: u16 = 0;
pub const SB_LINEDOWN: u16 = 1;
pub const SB_PAGEUP: u16 = 2;
pub const SB_PAGEDOWN: u16 = 3;
pub const SB_THUMBPOSITION: u16 = 4;
pub const SB_THUMBTRACK: u16 = 5;
pub const SB_TOP: u16 = 6;
pub const SB_BOTTOM: u16 = 7;
pub const SB_RIGHT: u16 = 7;
pub const SIF_RANGE: UINT = 0x0001;
pub const SIF_PAGE: UINT = 0x0002;
pub const SIF_POS: UINT = 0x0004;
pub const SIF_TRACKPOS: UINT = 0x0010;
pub const SIF_ALL: UINT = SIF_RANGE | SIF_PAGE | SIF_POS | SIF_TRACKPOS;
pub const WHEEL_DELTA: i16 = 120;

pub const MF_STRING: UINT = 0x0000_0000;
pub const MF_GRAYED: UINT = 0x0000_0001;
pub const MF_SEPARATOR: UINT = 0x0000_0800;
pub const TPM_RIGHTBUTTON: UINT = 0x0002;
pub const TPM_NONOTIFY: UINT = 0x0080;
pub const TPM_RETURNCMD: UINT = 0x0100;

pub const MB_ABORTRETRYIGNORE: UINT = 0x0000_0002;
pub const MB_YESNO: UINT = 0x0000_0004;
pub const MB_ICONERROR: UINT = 0x0000_0010;
pub const MB_ICONQUESTION: UINT = 0x0000_0020;
pub const MB_ICONWARNING: UINT = 0x0000_0030;
pub const MB_ICONINFORMATION: UINT = 0x0000_0040;
pub const MB_DEFBUTTON1: UINT = 0x0000_0000;
pub const MB_DEFBUTTON2: UINT = 0x0000_0100;
pub const IDOK: c_int = 1;
pub const IDCANCEL: c_int = 2;
pub const IDRETRY: c_int = 4;
pub const IDIGNORE: c_int = 5;
pub const IDYES: c_int = 6;
pub const IDNO: c_int = 7;

pub const WH_CALLWNDPROC: c_int = 4;
pub const WH_CBT: c_int = 5;
pub const WH_KEYBOARD_LL: c_int = 13;
pub const HC_ACTION: c_int = 0;
pub const HCBT_CREATEWND: c_int = 3;
pub const HCBT_DESTROYWND: c_int = 4;
pub const HCBT_ACTIVATE: c_int = 5;

pub const INPUT_MOUSE: DWORD = 0;
pub const INPUT_KEYBOARD = core.INPUT_KEYBOARD;
pub const KEYEVENTF_KEYUP = core.KEYEVENTF_KEYUP;
pub const KEYEVENTF_UNICODE = core.KEYEVENTF_UNICODE;
pub const MOUSEEVENTF_LEFTDOWN: DWORD = 0x0002;
pub const MOUSEEVENTF_LEFTUP: DWORD = 0x0004;
pub const MK_LBUTTON: WPARAM = 0x0001;

pub const VK_LBUTTON = 0x01;
pub const VK_TAB = 0x09;
pub const VK_RETURN: comptime_int = core.VK_RETURN;
pub const VK_SHIFT = 0x10;
pub const VK_CONTROL = 0x11;
pub const VK_MENU = 0x12;
pub const VK_ESCAPE = 0x1B;
pub const VK_END = 0x23;
pub const VK_HOME = 0x24;
pub const VK_LWIN = 0x5B;
pub const VK_RWIN = 0x5C;
pub const VK_F1 = 0x70;
pub const VK_F11 = 0x7A;
pub const VK_F12 = 0x7B;
pub const VK_LSHIFT: comptime_int = core.VK_LSHIFT;
pub const VK_LCONTROL: comptime_int = core.VK_LCONTROL;
pub const VK_LMENU: comptime_int = core.VK_LMENU;
pub const VK_IME_OFF: comptime_int = core.VK_IME_OFF;

// ── GDI, SystemMetrics, Monitor, Theme, and Common Controls constants ────────
pub const COLOR_WINDOW: c_int = 5;
pub const COLOR_WINDOWTEXT: c_int = 8;
pub const COLOR_3DFACE: c_int = 15;
pub const COLOR_GRAYTEXT: c_int = 17;
pub const TRANSPARENT: c_int = 1;

pub const FW_NORMAL: c_int = 400;
pub const FW_SEMIBOLD: c_int = 600;
pub const DEFAULT_CHARSET: DWORD = 1;
pub const OUT_DEFAULT_PRECIS: DWORD = 0;
pub const CLIP_DEFAULT_PRECIS: DWORD = 0;
pub const CLEARTYPE_QUALITY: DWORD = 5;
pub const DEFAULT_PITCH: DWORD = 0;

pub const DT_LEFT: UINT = 0x0000_0000;
pub const DT_WORDBREAK: UINT = 0x0000_0010;
pub const DT_CALCRECT: UINT = 0x0000_0400;
pub const DT_NOPREFIX: UINT = 0x0000_0800;

pub const SM_CXVSCROLL: c_int = 2;
pub const SM_CYHSCROLL: c_int = 3;
pub const SM_CXBORDER: c_int = 5;
pub const SM_CYBORDER: c_int = 6;
pub const SM_CXMINTRACK: c_int = 34;
pub const SM_CYMINTRACK: c_int = 35;
pub const SM_CXMAXTRACK: c_int = 59;
pub const SM_CYMAXTRACK: c_int = 60;

pub const MONITOR_DEFAULTTONEAREST: DWORD = 2;
pub const SPI_GETHIGHCONTRAST: UINT = 0x0042;
pub const HCF_HIGHCONTRASTON: DWORD = 0x0000_0001;

// Preserved ABI compatibility for clean_install_scenario.zig (`win.LVM_GETITEMCOUNT`).
pub const LVM_GETITEMCOUNT: UINT = 0x1004;

// ── Win64 ABI Structs & Unions ───────────────────────────────────────────────
pub const POINT = core.POINT;
pub const RECT = core.RECT;

pub const MSG = extern struct {
    hwnd: HWND = null,
    message: UINT = 0,
    wParam: WPARAM = 0,
    lParam: LPARAM = 0,
    time: DWORD = 0,
    pt: POINT = .{},
};

pub const NMHDR = extern struct {
    hwndFrom: HWND = null,
    idFrom: UINT_PTR = 0,
    code: UINT = 0,
};

pub const WNDCLASSW = extern struct {
    style: UINT = 0,
    lpfnWndProc: ?WNDPROC = null,
    cbClsExtra: c_int = 0,
    cbWndExtra: c_int = 0,
    hInstance: HINSTANCE = null,
    hIcon: HICON = null,
    hCursor: HCURSOR = null,
    hbrBackground: HBRUSH = null,
    lpszMenuName: LPCWSTR = null,
    lpszClassName: LPCWSTR = null,
};

pub const CREATESTRUCTW = extern struct {
    lpCreateParams: LPVOID = null,
    hInstance: HINSTANCE = null,
    hMenu: HMENU = null,
    hwndParent: HWND = null,
    cy: c_int = 0,
    cx: c_int = 0,
    y: c_int = 0,
    x: c_int = 0,
    style: LONG = 0,
    lpszName: LPCWSTR = null,
    lpszClass: LPCWSTR = null,
    dwExStyle: DWORD = 0,
};

pub const MINMAXINFO = extern struct {
    ptReserved: POINT = .{},
    ptMaxSize: POINT = .{},
    ptMaxPosition: POINT = .{},
    ptMinTrackSize: POINT = .{},
    ptMaxTrackSize: POINT = .{},
};

pub const PAINTSTRUCT = extern struct {
    hdc: HDC = null,
    fErase: BOOL = 0,
    rcPaint: RECT = .{},
    fRestore: BOOL = 0,
    fIncUpdate: BOOL = 0,
    rgbReserved: [32]BYTE = @splat(0),
};

pub const SCROLLINFO = extern struct {
    cbSize: UINT = 0,
    fMask: UINT = 0,
    nMin: c_int = 0,
    nMax: c_int = 0,
    nPage: UINT = 0,
    nPos: c_int = 0,
    nTrackPos: c_int = 0,
};

pub const MONITORINFO = extern struct {
    cbSize: DWORD = 0,
    rcMonitor: RECT = .{},
    rcWork: RECT = .{},
    dwFlags: DWORD = 0,
};

pub const TEXTMETRICW = extern struct {
    tmHeight: LONG = 0,
    tmAscent: LONG = 0,
    tmDescent: LONG = 0,
    tmInternalLeading: LONG = 0,
    tmExternalLeading: LONG = 0,
    tmAveCharWidth: LONG = 0,
    tmMaxCharWidth: LONG = 0,
    tmWeight: LONG = 0,
    tmOverhang: LONG = 0,
    tmDigitizedAspectX: LONG = 0,
    tmDigitizedAspectY: LONG = 0,
    tmFirstChar: WCHAR = 0,
    tmLastChar: WCHAR = 0,
    tmDefaultChar: WCHAR = 0,
    tmBreakChar: WCHAR = 0,
    tmItalic: BYTE = 0,
    tmUnderlined: BYTE = 0,
    tmStruckOut: BYTE = 0,
    tmPitchAndFamily: BYTE = 0,
    tmCharSet: BYTE = 0,
};

pub const HIGHCONTRASTW = extern struct {
    cbSize: UINT = 0,
    dwFlags: DWORD = 0,
    lpszDefaultScheme: LPWSTR = null,
};

pub const KBDLLHOOKSTRUCT = extern struct {
    vkCode: DWORD = 0,
    scanCode: DWORD = 0,
    flags: DWORD = 0,
    time: DWORD = 0,
    dwExtraInfo: ULONG_PTR = 0,
};

pub const GUITHREADINFO = extern struct {
    cbSize: DWORD = 0,
    flags: DWORD = 0,
    hwndActive: HWND = null,
    hwndFocus: HWND = null,
    hwndCapture: HWND = null,
    hwndMenuOwner: HWND = null,
    hwndMoveSize: HWND = null,
    hwndCaret: HWND = null,
    rcCaret: RECT = .{},
};

pub const CWPSTRUCT = extern struct {
    lParam: LPARAM = 0,
    wParam: WPARAM = 0,
    message: UINT = 0,
    hwnd: HWND = null,
};

pub const CBT_CREATEWNDW = extern struct {
    lpcs: [*c]CREATESTRUCTW = null,
    hwndInsertAfter: HWND = null,
};

pub const OVERLAPPED = core.OVERLAPPED;
pub const STARTUPINFOW = core.STARTUPINFOW;
pub const PROCESS_INFORMATION = core.PROCESS_INFORMATION;
pub const LARGE_INTEGER = core.LARGE_INTEGER;
pub const MOUSEINPUT = core.MOUSEINPUT;
pub const KEYBDINPUT = core.KEYBDINPUT;
pub const HARDWAREINPUT = core.HARDWAREINPUT;
pub const INPUT = core.INPUT;

pub const EXCEPTION_RECORD = extern struct {
    ExceptionCode: DWORD = 0,
    ExceptionFlags: DWORD = 0,
    ExceptionRecord: ?*EXCEPTION_RECORD = null,
    ExceptionAddress: LPVOID = null,
    NumberParameters: DWORD = 0,
    ExceptionInformation: [15]ULONG_PTR = @splat(0),
};

pub const EXCEPTION_DEBUG_INFO = extern struct {
    ExceptionRecord: EXCEPTION_RECORD = .{},
    dwFirstChance: DWORD = 0,
};

pub const CREATE_PROCESS_DEBUG_INFO = extern struct {
    hFile: HANDLE = null,
    hProcess: HANDLE = null,
    hThread: HANDLE = null,
    lpBaseOfImage: LPVOID = null,
    dwDebugInfoFileOffset: DWORD = 0,
    nDebugInfoSize: DWORD = 0,
    lpThreadLocalBase: LPVOID = null,
    lpStartAddress: ?*const anyopaque = null,
    lpImageName: LPVOID = null,
    fUnicode: WORD = 0,
};

pub const LOAD_DLL_DEBUG_INFO = extern struct {
    hFile: HANDLE = null,
    lpBaseOfDll: LPVOID = null,
    dwDebugInfoFileOffset: DWORD = 0,
    nDebugInfoSize: DWORD = 0,
    lpImageName: LPVOID = null,
    fUnicode: WORD = 0,
};

pub const DEBUG_EVENT = extern struct {
    dwDebugEventCode: DWORD = 0,
    dwProcessId: DWORD = 0,
    dwThreadId: DWORD = 0,
    u: extern union {
        Exception: EXCEPTION_DEBUG_INFO,
        CreateProcessInfo: CREATE_PROCESS_DEBUG_INFO,
        LoadDll: LOAD_DLL_DEBUG_INFO,
    } = .{ .Exception = .{} },
};

pub const JOBOBJECT_BASIC_ACCOUNTING_INFORMATION = core.JOBOBJECT_BASIC_ACCOUNTING_INFORMATION;

// ── Win64 ABI Layout Assertions ──────────────────────────────────────────────
comptime {
    if (@sizeOf(MSG) != 48 or @offsetOf(MSG, "wParam") != 16 or @offsetOf(MSG, "pt") != 36)
        @compileError("MSG ABI mismatch");
    if (@sizeOf(NMHDR) != 24 or @offsetOf(NMHDR, "idFrom") != 8 or @offsetOf(NMHDR, "code") != 16)
        @compileError("NMHDR ABI mismatch");
    if (@sizeOf(WNDCLASSW) != 72 or @offsetOf(WNDCLASSW, "lpfnWndProc") != 8 or @offsetOf(WNDCLASSW, "hInstance") != 24 or @offsetOf(WNDCLASSW, "lpszClassName") != 64)
        @compileError("WNDCLASSW ABI mismatch");
    if (@sizeOf(CREATESTRUCTW) != 80 or @offsetOf(CREATESTRUCTW, "hwndParent") != 24 or @offsetOf(CREATESTRUCTW, "lpszName") != 56 or @offsetOf(CREATESTRUCTW, "dwExStyle") != 72)
        @compileError("CREATESTRUCTW ABI mismatch");
    if (@sizeOf(MINMAXINFO) != 40) @compileError("MINMAXINFO size mismatch");
    if (@sizeOf(PAINTSTRUCT) != 72 or @offsetOf(PAINTSTRUCT, "rcPaint") != 12 or @offsetOf(PAINTSTRUCT, "rgbReserved") != 36)
        @compileError("PAINTSTRUCT ABI mismatch");
    if (@sizeOf(SCROLLINFO) != 28 or @offsetOf(SCROLLINFO, "nTrackPos") != 24)
        @compileError("SCROLLINFO ABI mismatch");
    if (@sizeOf(MONITORINFO) != 40 or @offsetOf(MONITORINFO, "rcWork") != 20 or @offsetOf(MONITORINFO, "dwFlags") != 36)
        @compileError("MONITORINFO ABI mismatch");
    if (@sizeOf(TEXTMETRICW) != 60 or @offsetOf(TEXTMETRICW, "tmExternalLeading") != 16 or @offsetOf(TEXTMETRICW, "tmFirstChar") != 44 or @offsetOf(TEXTMETRICW, "tmCharSet") != 56)
        @compileError("TEXTMETRICW ABI mismatch");
    if (@sizeOf(HIGHCONTRASTW) != 16 or @offsetOf(HIGHCONTRASTW, "lpszDefaultScheme") != 8)
        @compileError("HIGHCONTRASTW ABI mismatch");
    if (@sizeOf(KBDLLHOOKSTRUCT) != 24 or @offsetOf(KBDLLHOOKSTRUCT, "dwExtraInfo") != 16)
        @compileError("KBDLLHOOKSTRUCT ABI mismatch");
    if (@sizeOf(GUITHREADINFO) != 72 or @offsetOf(GUITHREADINFO, "hwndFocus") != 16 or @offsetOf(GUITHREADINFO, "rcCaret") != 56)
        @compileError("GUITHREADINFO ABI mismatch");
    if (@sizeOf(CWPSTRUCT) != 32 or @offsetOf(CWPSTRUCT, "message") != 16 or @offsetOf(CWPSTRUCT, "hwnd") != 24)
        @compileError("CWPSTRUCT ABI mismatch");
    if (@sizeOf(CBT_CREATEWNDW) != 16 or @offsetOf(CBT_CREATEWNDW, "hwndInsertAfter") != 8)
        @compileError("CBT_CREATEWNDW ABI mismatch");
    if (@sizeOf(DEBUG_EVENT) != 176 or @offsetOf(DEBUG_EVENT, "u") != 16)
        @compileError("DEBUG_EVENT ABI mismatch");
}

// ── kernel32 (shared externs re-exported from win_abi_core) ──────────────────
pub const AssignProcessToJobObject = core.AssignProcessToJobObject;
pub const CancelIoEx = core.CancelIoEx;
pub extern "kernel32" fn CancelWaitableTimer(HANDLE) callconv(.winapi) BOOL;
pub const CloseHandle = core.CloseHandle;
pub const ConnectNamedPipe = core.ConnectNamedPipe;
pub extern "kernel32" fn ContinueDebugEvent(DWORD, DWORD, DWORD) callconv(.winapi) BOOL;
pub const CreateEventW = core.CreateEventW;
pub const CreateFileW = core.CreateFileW;
pub const CreateJobObjectW = core.CreateJobObjectW;
pub const CreateMutexW = core.CreateMutexW;
pub const CreateNamedPipeW = core.CreateNamedPipeW;
pub const CreateProcessW = core.CreateProcessW;
pub extern "kernel32" fn CreateWaitableTimerExW(?*anyopaque, LPCWSTR, DWORD, DWORD) callconv(.winapi) HANDLE;
pub extern "kernel32" fn FindStringOrdinal(DWORD, [*]const u16, c_int, [*]const u16, c_int, BOOL) callconv(.winapi) c_int;
pub extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
pub const GetCurrentProcessId = core.GetCurrentProcessId;
pub const GetCurrentThreadId = core.GetCurrentThreadId;
pub const GetEnvironmentVariableW = core.GetEnvironmentVariableW;
pub const GetExitCodeProcess = core.GetExitCodeProcess;
pub extern "kernel32" fn GetFinalPathNameByHandleW(HANDLE, [*c]u16, DWORD, DWORD) callconv(.winapi) DWORD;
pub const GetHandleInformation = core.GetHandleInformation;
pub const GetLastError = core.GetLastError;
pub const GetModuleFileNameW = core.GetModuleFileNameW;
pub extern "kernel32" fn GetModuleHandleW(LPCWSTR) callconv(.winapi) HMODULE;
pub const GetNamedPipeClientProcessId = core.GetNamedPipeClientProcessId;
pub const GetOverlappedResult = core.GetOverlappedResult;
pub extern "kernel32" fn GetProcAddress(HMODULE, LPCSTR) callconv(.winapi) ?FARPROC;
pub const GetProcessId = core.GetProcessId;
pub extern "kernel32" fn GetStdHandle(DWORD) callconv(.winapi) HANDLE;
pub const GetTickCount64 = core.GetTickCount64;
pub extern "kernel32" fn GetWindowsDirectoryW([*c]u16, UINT) callconv(.winapi) UINT;
pub extern "kernel32" fn IsProcessInJob(HANDLE, HANDLE, *BOOL) callconv(.winapi) BOOL;
pub extern "kernel32" fn LoadLibraryExW(LPCWSTR, HANDLE, DWORD) callconv(.winapi) HMODULE;
pub extern "kernel32" fn MulDiv(c_int, c_int, c_int) callconv(.winapi) c_int;
pub const OpenEventW = core.OpenEventW;
pub const OpenProcess = core.OpenProcess;
pub const QueryFullProcessImageNameW = core.QueryFullProcessImageNameW;
pub const QueryInformationJobObject = core.QueryInformationJobObject;
pub const ReadFile = core.ReadFile;
pub extern "kernel32" fn ReleaseMutex(HANDLE) callconv(.winapi) BOOL;
pub const ResetEvent = core.ResetEvent;
pub const ResumeThread = core.ResumeThread;
pub const SetEvent = core.SetEvent;
pub const SetLastError = core.SetLastError;
pub extern "kernel32" fn SetWaitableTimer(HANDLE, *const LARGE_INTEGER, LONG, ?*const anyopaque, ?*anyopaque, BOOL) callconv(.winapi) BOOL;
pub const Sleep = core.Sleep;
pub const TerminateJobObject = core.TerminateJobObject;
pub const TerminateProcess = core.TerminateProcess;
pub extern "kernel32" fn WaitForDebugEvent(*DEBUG_EVENT, DWORD) callconv(.winapi) BOOL;
pub const WaitForMultipleObjects = core.WaitForMultipleObjects;
pub const WaitForSingleObject = core.WaitForSingleObject;
pub const WriteFile = core.WriteFile;

// ── user32 ───────────────────────────────────────────────────────────────────
pub extern "user32" fn AdjustWindowRectExForDpi(*RECT, DWORD, BOOL, DWORD, UINT) callconv(.winapi) BOOL;
pub extern "user32" fn AllowSetForegroundWindow(DWORD) callconv(.winapi) BOOL;
pub extern "user32" fn AppendMenuW(HMENU, UINT, UINT_PTR, LPCWSTR) callconv(.winapi) BOOL;
pub extern "user32" fn AreDpiAwarenessContextsEqual(DPI_AWARENESS_CONTEXT, DPI_AWARENESS_CONTEXT) callconv(.winapi) BOOL;
pub extern "user32" fn BeginDeferWindowPos(c_int) callconv(.winapi) HDWP;
pub extern "user32" fn BeginPaint(HWND, *PAINTSTRUCT) callconv(.winapi) HDC;
pub extern "user32" fn BringWindowToTop(HWND) callconv(.winapi) BOOL;
pub extern "user32" fn CallNextHookEx(HHOOK, c_int, WPARAM, LPARAM) callconv(.winapi) LRESULT;
pub extern "user32" fn CreatePopupMenu() callconv(.winapi) HMENU;
pub extern "user32" fn CreateWindowExW(DWORD, LPCWSTR, LPCWSTR, DWORD, c_int, c_int, c_int, c_int, HWND, HMENU, HINSTANCE, LPVOID) callconv(.winapi) HWND;
pub extern "user32" fn DeferWindowPos(HDWP, HWND, HWND, c_int, c_int, c_int, c_int, UINT) callconv(.winapi) HDWP;
pub extern "user32" fn DefWindowProcW(HWND, UINT, WPARAM, LPARAM) callconv(.winapi) LRESULT;
pub extern "user32" fn DestroyMenu(HMENU) callconv(.winapi) BOOL;
pub extern "user32" fn DestroyWindow(HWND) callconv(.winapi) BOOL;
pub extern "user32" fn DispatchMessageW(*const MSG) callconv(.winapi) LRESULT;
pub extern "user32" fn DrawTextW(HDC, [*c]const u16, c_int, *RECT, UINT) callconv(.winapi) c_int;
pub extern "user32" fn EnableWindow(HWND, BOOL) callconv(.winapi) BOOL;
pub extern "user32" fn EndDeferWindowPos(HDWP) callconv(.winapi) BOOL;
pub extern "user32" fn EndMenu() callconv(.winapi) BOOL;
pub extern "user32" fn EndPaint(HWND, *const PAINTSTRUCT) callconv(.winapi) BOOL;
pub extern "user32" fn EnumChildWindows(HWND, WNDENUMPROC, LPARAM) callconv(.winapi) BOOL;
pub extern "user32" fn EnumThreadWindows(DWORD, WNDENUMPROC, LPARAM) callconv(.winapi) BOOL;
pub extern "user32" fn FillRect(HDC, *const RECT, HBRUSH) callconv(.winapi) c_int;
pub extern "user32" fn FindWindowExW(HWND, HWND, LPCWSTR, LPCWSTR) callconv(.winapi) HWND;
pub extern "user32" fn FindWindowW(LPCWSTR, LPCWSTR) callconv(.winapi) HWND;
pub extern "user32" fn GetAncestor(HWND, UINT) callconv(.winapi) HWND;
pub const GetAsyncKeyState = core.GetAsyncKeyState;
pub extern "user32" fn GetAwarenessFromDpiAwarenessContext(DPI_AWARENESS_CONTEXT) callconv(.winapi) c_int;
pub extern "user32" fn GetClassNameW(HWND, [*c]u16, c_int) callconv(.winapi) c_int;
pub extern "user32" fn GetClientRect(HWND, *RECT) callconv(.winapi) BOOL;
pub extern "user32" fn GetCursorPos(*POINT) callconv(.winapi) BOOL;
pub extern "user32" fn GetDC(HWND) callconv(.winapi) HDC;
pub extern "user32" fn GetDlgCtrlID(HWND) callconv(.winapi) c_int;
pub extern "user32" fn GetDlgItem(HWND, c_int) callconv(.winapi) HWND;
pub extern "user32" fn GetDpiForSystem() callconv(.winapi) UINT;
pub extern "user32" fn GetDpiForWindow(HWND) callconv(.winapi) UINT;
pub extern "user32" fn GetFocus() callconv(.winapi) HWND;
pub const GetForegroundWindow = core.GetForegroundWindow;
pub extern "user32" fn GetGUIThreadInfo(DWORD, *GUITHREADINFO) callconv(.winapi) BOOL;
pub extern "user32" fn GetKeyboardLayout(DWORD) callconv(.winapi) HKL;
pub extern "user32" fn GetKeyState(c_int) callconv(.winapi) SHORT;
pub extern "user32" fn GetMenu(HWND) callconv(.winapi) HMENU;
pub extern "user32" fn GetMenuItemCount(HMENU) callconv(.winapi) c_int;
pub extern "user32" fn GetMenuItemID(HMENU, c_int) callconv(.winapi) UINT;
pub extern "user32" fn GetMessageW(*MSG, HWND, UINT, UINT) callconv(.winapi) BOOL;
pub extern "user32" fn GetMonitorInfoW(HMONITOR, *MONITORINFO) callconv(.winapi) BOOL;
pub extern "user32" fn GetNextDlgTabItem(HWND, HWND, BOOL) callconv(.winapi) HWND;
pub extern "user32" fn GetParent(HWND) callconv(.winapi) HWND;
pub extern "user32" fn GetPhysicalCursorPos(*POINT) callconv(.winapi) BOOL;
pub extern "user32" fn GetPropW(HWND, LPCWSTR) callconv(.winapi) HANDLE;
pub extern "user32" fn GetScrollInfo(HWND, c_int, *SCROLLINFO) callconv(.winapi) BOOL;
pub extern "user32" fn GetSysColor(c_int) callconv(.winapi) DWORD;
pub extern "user32" fn GetSysColorBrush(c_int) callconv(.winapi) HBRUSH;
pub extern "user32" fn GetSystemMetricsForDpi(c_int, UINT) callconv(.winapi) c_int;
pub extern "user32" fn GetThreadDpiAwarenessContext() callconv(.winapi) DPI_AWARENESS_CONTEXT;
pub extern "user32" fn GetWindow(HWND, UINT) callconv(.winapi) HWND;
pub extern "user32" fn GetWindowDpiAwarenessContext(HWND) callconv(.winapi) DPI_AWARENESS_CONTEXT;
pub extern "user32" fn GetWindowLongPtrW(HWND, c_int) callconv(.winapi) LONG_PTR;
pub extern "user32" fn GetWindowLongW(HWND, c_int) callconv(.winapi) LONG;
pub extern "user32" fn GetWindowRect(HWND, *RECT) callconv(.winapi) BOOL;
pub extern "user32" fn GetWindowTextLengthW(HWND) callconv(.winapi) c_int;
pub extern "user32" fn GetWindowTextW(HWND, [*c]u16, c_int) callconv(.winapi) c_int;
pub const GetWindowThreadProcessId = core.GetWindowThreadProcessId;
pub extern "user32" fn InvalidateRect(HWND, ?*const RECT, BOOL) callconv(.winapi) BOOL;
pub extern "user32" fn IsChild(HWND, HWND) callconv(.winapi) BOOL;
pub extern "user32" fn IsDialogMessageW(HWND, *MSG) callconv(.winapi) BOOL;
pub const IsIconic = core.IsIconic;
pub const IsWindow = core.IsWindow;
pub extern "user32" fn IsWindowEnabled(HWND) callconv(.winapi) BOOL;
pub const IsWindowVisible = core.IsWindowVisible;
pub extern "user32" fn IsZoomed(HWND) callconv(.winapi) BOOL;
pub extern "user32" fn KillTimer(HWND, UINT_PTR) callconv(.winapi) BOOL;
pub extern "user32" fn LoadCursorW(HINSTANCE, LPCWSTR) callconv(.winapi) HCURSOR;
pub extern "user32" fn LoadIconW(HINSTANCE, LPCWSTR) callconv(.winapi) HICON;
pub extern "user32" fn MapWindowPoints(HWND, HWND, [*c]POINT, UINT) callconv(.winapi) c_int;
pub extern "user32" fn MessageBoxW(HWND, LPCWSTR, LPCWSTR, UINT) callconv(.winapi) c_int;
pub extern "user32" fn MonitorFromRect(*const RECT, DWORD) callconv(.winapi) HMONITOR;
pub extern "user32" fn MonitorFromWindow(HWND, DWORD) callconv(.winapi) HMONITOR;
pub extern "user32" fn MoveWindow(HWND, c_int, c_int, c_int, c_int, BOOL) callconv(.winapi) BOOL;
pub extern "user32" fn MsgWaitForMultipleObjectsEx(DWORD, ?[*]const HANDLE, DWORD, DWORD, DWORD) callconv(.winapi) DWORD;
pub extern "user32" fn PeekMessageW(*MSG, HWND, UINT, UINT, UINT) callconv(.winapi) BOOL;
pub extern "user32" fn PostMessageW(HWND, UINT, WPARAM, LPARAM) callconv(.winapi) BOOL;
pub extern "user32" fn PostQuitMessage(c_int) callconv(.winapi) void;
pub extern "user32" fn RedrawWindow(HWND, ?*const RECT, HRGN, UINT) callconv(.winapi) BOOL;
pub extern "user32" fn RegisterClassW(*const WNDCLASSW) callconv(.winapi) ATOM;
pub extern "user32" fn RegisterWindowMessageW(LPCWSTR) callconv(.winapi) UINT;
pub extern "user32" fn ReleaseDC(HWND, HDC) callconv(.winapi) c_int;
pub extern "user32" fn RemovePropW(HWND, LPCWSTR) callconv(.winapi) HANDLE;
pub const SendInput = core.SendInput;
pub extern "user32" fn SendMessageTimeoutW(HWND, UINT, WPARAM, LPARAM, UINT, UINT, ?*DWORD_PTR) callconv(.winapi) LRESULT;
pub extern "user32" fn SendMessageW(HWND, UINT, WPARAM, LPARAM) callconv(.winapi) LRESULT;
pub extern "user32" fn SetFocus(HWND) callconv(.winapi) HWND;
pub extern "user32" fn SetForegroundWindow(HWND) callconv(.winapi) BOOL;
pub extern "user32" fn SetLayeredWindowAttributes(HWND, COLORREF, BYTE, DWORD) callconv(.winapi) BOOL;
pub const SetPhysicalCursorPos = core.SetPhysicalCursorPos;
pub extern "user32" fn SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT) callconv(.winapi) BOOL;
pub extern "user32" fn SetPropW(HWND, LPCWSTR, HANDLE) callconv(.winapi) BOOL;
pub extern "user32" fn SetScrollInfo(HWND, c_int, *const SCROLLINFO, BOOL) callconv(.winapi) c_int;
pub extern "user32" fn SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT) callconv(.winapi) DPI_AWARENESS_CONTEXT;
pub extern "user32" fn SetTimer(HWND, UINT_PTR, UINT, ?*const anyopaque) callconv(.winapi) UINT_PTR;
pub extern "user32" fn SetWindowLongPtrW(HWND, c_int, LONG_PTR) callconv(.winapi) LONG_PTR;
pub extern "user32" fn SetWindowLongW(HWND, c_int, LONG) callconv(.winapi) LONG;
pub extern "user32" fn SetWindowPos(HWND, HWND, c_int, c_int, c_int, c_int, UINT) callconv(.winapi) BOOL;
pub extern "user32" fn SetWindowsHookExW(c_int, HOOKPROC, HINSTANCE, DWORD) callconv(.winapi) HHOOK;
pub extern "user32" fn SetWindowTextW(HWND, LPCWSTR) callconv(.winapi) BOOL;
pub extern "user32" fn ShowWindow(HWND, c_int) callconv(.winapi) BOOL;
pub extern "user32" fn SystemParametersInfoW(UINT, UINT, LPVOID, UINT) callconv(.winapi) BOOL;
pub extern "user32" fn TrackPopupMenu(HMENU, UINT, c_int, c_int, c_int, HWND, ?*const RECT) callconv(.winapi) BOOL;
pub extern "user32" fn TranslateMessage(*const MSG) callconv(.winapi) BOOL;
pub extern "user32" fn UnhookWindowsHookEx(HHOOK) callconv(.winapi) BOOL;
pub extern "user32" fn UnregisterClassW(LPCWSTR, HINSTANCE) callconv(.winapi) BOOL;
pub extern "user32" fn WindowFromPhysicalPoint(POINT) callconv(.winapi) HWND;

// ── gdi32 ────────────────────────────────────────────────────────────────────
pub extern "gdi32" fn CreateCompatibleDC(HDC) callconv(.winapi) HDC;
pub extern "gdi32" fn CreateFontW(c_int, c_int, c_int, c_int, c_int, DWORD, DWORD, DWORD, DWORD, DWORD, DWORD, DWORD, DWORD, LPCWSTR) callconv(.winapi) HFONT;
pub extern "gdi32" fn DeleteDC(HDC) callconv(.winapi) BOOL;
pub extern "gdi32" fn DeleteObject(HGDIOBJ) callconv(.winapi) BOOL;
pub extern "gdi32" fn GetBkColor(HDC) callconv(.winapi) COLORREF;
pub extern "gdi32" fn GetTextColor(HDC) callconv(.winapi) COLORREF;
pub extern "gdi32" fn GetTextMetricsW(HDC, *TEXTMETRICW) callconv(.winapi) BOOL;
pub extern "gdi32" fn SelectObject(HDC, HGDIOBJ) callconv(.winapi) HGDIOBJ;
pub extern "gdi32" fn SetBkColor(HDC, COLORREF) callconv(.winapi) COLORREF;
pub extern "gdi32" fn SetBkMode(HDC, c_int) callconv(.winapi) c_int;
pub extern "gdi32" fn SetTextColor(HDC, COLORREF) callconv(.winapi) COLORREF;

// ── shell32, comdlg32, comctl32 ABI structs & externs ────────────────────────
pub const INITCOMMONCONTROLSEX = extern struct {
    dwSize: DWORD = 0,
    dwICC: DWORD = 0,
};

pub const LVCOLUMNW = extern struct {
    mask: UINT = 0,
    fmt: c_int = 0,
    cx: c_int = 0,
    pszText: [*c]u16 = null,
    cchTextMax: c_int = 0,
    iSubItem: c_int = 0,
    iImage: c_int = 0,
    iOrder: c_int = 0,
    cxMin: c_int = 0,
    cxDefault: c_int = 0,
    cxIdeal: c_int = 0,
};

pub const LVITEMW = extern struct {
    mask: UINT = 0,
    iItem: c_int = 0,
    iSubItem: c_int = 0,
    state: UINT = 0,
    stateMask: UINT = 0,
    pszText: [*c]u16 = null,
    cchTextMax: c_int = 0,
    iImage: c_int = 0,
    lParam: LPARAM = 0,
    iIndent: c_int = 0,
    iGroupId: c_int = 0,
    cColumns: UINT = 0,
    puColumns: ?*UINT = null,
    piColFmt: ?*c_int = null,
    iGroup: c_int = 0,
};

pub const LVFINDINFOW = extern struct {
    flags: UINT = 0,
    psz: [*c]const u16 = null,
    lParam: LPARAM = 0,
    pt: POINT = .{ .x = 0, .y = 0 },
    vkDirection: UINT = 0,
};

pub const NMLISTVIEW = extern struct {
    hdr: NMHDR = std.mem.zeroes(NMHDR),
    iItem: c_int = 0,
    iSubItem: c_int = 0,
    uNewState: UINT = 0,
    uOldState: UINT = 0,
    uChanged: UINT = 0,
    ptAction: POINT = .{ .x = 0, .y = 0 },
    lParam: LPARAM = 0,
};

pub const NMLVDISPINFOW = extern struct {
    hdr: NMHDR = std.mem.zeroes(NMHDR),
    item: LVITEMW = .{},
};

pub const NMLVFINDITEMW = extern struct {
    hdr: NMHDR = std.mem.zeroes(NMHDR),
    iStart: c_int = 0,
    lvfi: LVFINDINFOW = .{},
};

pub const NOTIFYICONDATAW = extern struct {
    cbSize: DWORD = 0,
    hWnd: HWND = null,
    uID: UINT = 0,
    uFlags: UINT = 0,
    uCallbackMessage: UINT = 0,
    hIcon: HICON = null,
    szTip: [128]u16 = @splat(0),
    dwState: DWORD = 0,
    dwStateMask: DWORD = 0,
    szInfo: [256]u16 = @splat(0),
    uTimeoutOrVersion: extern union {
        uTimeout: UINT,
        uVersion: UINT,
    } = .{ .uTimeout = 0 },
    szInfoTitle: [64]u16 = @splat(0),
    dwInfoFlags: DWORD = 0,
    guidItem: GUID = .{ .Data1 = 0, .Data2 = 0, .Data3 = 0, .Data4 = @splat(0) },
    hBalloonIcon: HICON = null,
};

pub const OPENFILENAMEW = extern struct {
    lStructSize: DWORD = 0,
    hwndOwner: HWND = null,
    hInstance: HINSTANCE = null,
    lpstrFilter: ?[*:0]const u16 = null,
    lpstrCustomFilter: ?[*:0]u16 = null,
    nMaxCustFilter: DWORD = 0,
    nFilterIndex: DWORD = 0,
    lpstrFile: ?[*:0]u16 = null,
    nMaxFile: DWORD = 0,
    lpstrFileTitle: ?[*:0]u16 = null,
    nMaxFileTitle: DWORD = 0,
    lpstrInitialDir: ?[*:0]const u16 = null,
    lpstrTitle: ?[*:0]const u16 = null,
    Flags: DWORD = 0,
    nFileOffset: u16 = 0,
    nFileExtension: u16 = 0,
    lpstrDefExt: ?[*:0]const u16 = null,
    lCustData: LPARAM = 0,
    lpfnHook: ?*const anyopaque = null,
    lpTemplateName: ?[*:0]const u16 = null,
    pvReserved: ?*anyopaque = null,
    dwReserved: DWORD = 0,
    FlagsEx: DWORD = 0,
};

comptime {
    if (@sizeOf(NOTIFYICONDATAW) != 976) @compileError("NOTIFYICONDATAW ABI size mismatch");
    if (@offsetOf(NOTIFYICONDATAW, "szTip") != 40) @compileError("NOTIFYICONDATAW.szTip offset mismatch");
    if (@offsetOf(NOTIFYICONDATAW, "szInfo") != 304) @compileError("NOTIFYICONDATAW.szInfo offset mismatch");
    if (@offsetOf(NOTIFYICONDATAW, "hBalloonIcon") != 968) @compileError("NOTIFYICONDATAW.hBalloonIcon offset mismatch");
    if (@sizeOf(OPENFILENAMEW) != 152) @compileError("OPENFILENAMEW ABI size mismatch");
    if (@offsetOf(OPENFILENAMEW, "Flags") != 96) @compileError("OPENFILENAMEW.Flags offset mismatch");
    if (@offsetOf(OPENFILENAMEW, "lpstrDefExt") != 104) @compileError("OPENFILENAMEW.lpstrDefExt offset mismatch");
    if (@offsetOf(OPENFILENAMEW, "FlagsEx") != 148) @compileError("OPENFILENAMEW.FlagsEx offset mismatch");
    if (@sizeOf(INITCOMMONCONTROLSEX) != 8 or @offsetOf(INITCOMMONCONTROLSEX, "dwICC") != 4)
        @compileError("INITCOMMONCONTROLSEX ABI mismatch");
    if (@sizeOf(LVCOLUMNW) != 56 or @offsetOf(LVCOLUMNW, "pszText") != 16 or @offsetOf(LVCOLUMNW, "iSubItem") != 28 or @offsetOf(LVCOLUMNW, "cxIdeal") != 48)
        @compileError("LVCOLUMNW ABI mismatch");
    if (@sizeOf(LVITEMW) != 88 or @offsetOf(LVITEMW, "pszText") != 24 or @offsetOf(LVITEMW, "lParam") != 40 or @offsetOf(LVITEMW, "puColumns") != 64 or @offsetOf(LVITEMW, "iGroup") != 80)
        @compileError("LVITEMW ABI mismatch");
    if (@sizeOf(LVFINDINFOW) != 40 or @offsetOf(LVFINDINFOW, "psz") != 8 or @offsetOf(LVFINDINFOW, "pt") != 24 or @offsetOf(LVFINDINFOW, "vkDirection") != 32)
        @compileError("LVFINDINFOW ABI mismatch");
    if (@sizeOf(NMLISTVIEW) != 64 or @offsetOf(NMLISTVIEW, "iItem") != 24 or @offsetOf(NMLISTVIEW, "ptAction") != 44 or @offsetOf(NMLISTVIEW, "lParam") != 56)
        @compileError("NMLISTVIEW ABI mismatch");
    if (@sizeOf(NMLVDISPINFOW) != 112 or @offsetOf(NMLVDISPINFOW, "item") != 24)
        @compileError("NMLVDISPINFOW ABI mismatch");
    if (@sizeOf(NMLVFINDITEMW) != 72 or @offsetOf(NMLVFINDITEMW, "iStart") != 24 or @offsetOf(NMLVFINDITEMW, "lvfi") != 32)
        @compileError("NMLVFINDITEMW ABI mismatch");
}

pub extern "shell32" fn Shell_NotifyIconW(dwMessage: DWORD, lpData: *NOTIFYICONDATAW) callconv(.winapi) BOOL;
pub extern "comdlg32" fn GetOpenFileNameW(*OPENFILENAMEW) callconv(.winapi) BOOL;
pub extern "comdlg32" fn GetSaveFileNameW(*OPENFILENAMEW) callconv(.winapi) BOOL;
pub extern "comdlg32" fn CommDlgExtendedError() callconv(.winapi) DWORD;
pub extern "comctl32" fn InitCommonControlsEx(*const INITCOMMONCONTROLSEX) callconv(.winapi) BOOL;
pub extern "comctl32" fn SetWindowSubclass(HWND, SUBCLASSPROC, UINT_PTR, DWORD_PTR) callconv(.winapi) BOOL;
pub extern "comctl32" fn RemoveWindowSubclass(HWND, SUBCLASSPROC, UINT_PTR) callconv(.winapi) BOOL;
pub extern "comctl32" fn DefSubclassProc(HWND, UINT, WPARAM, LPARAM) callconv(.winapi) LRESULT;

test "pure-Zig Win64 ABI structures match Windows SDK sizes and offsets" {
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(MSG));
    try std.testing.expectEqual(@as(usize, 72), @sizeOf(WNDCLASSW));
    try std.testing.expectEqual(@as(usize, 80), @sizeOf(CREATESTRUCTW));
    try std.testing.expectEqual(@as(usize, 72), @sizeOf(PAINTSTRUCT));
    try std.testing.expectEqual(@as(usize, 60), @sizeOf(TEXTMETRICW));
    try std.testing.expectEqual(@as(usize, 72), @sizeOf(GUITHREADINFO));
    try std.testing.expectEqual(@as(usize, 104), @sizeOf(STARTUPINFOW));
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(INPUT));
    try std.testing.expectEqual(@as(usize, 176), @sizeOf(DEBUG_EVENT));
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(JOBOBJECT_BASIC_ACCOUNTING_INFORMATION));
}
