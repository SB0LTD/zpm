//! Win32 declarations app_window.sig needs beyond win32.sig: per-monitor
//! DPI, clipboard, drag and drop, input methods, tray, COM file dialogs.

const w = @import("win32");

pub const HWND = w.HWND;
pub const HANDLE = ?*anyopaque;
pub const BOOL = w.BOOL;
pub const DWORD = w.DWORD;
pub const RECT = w.RECT;
pub const POINT = w.POINT;
pub const PCWSTR = w.LPCWSTR;
pub const HRESULT = i32;

pub const WM_CREATE = 0x0001;
pub const WM_MOVE = 0x0003;
pub const WM_ACTIVATE = 0x0006;
pub const WM_SETFOCUS = 0x0007;
pub const WM_KILLFOCUS = 0x0008;
pub const WM_ENDSESSION = 0x0016;
pub const WM_ERASEBKGND = 0x0014;
pub const WM_SETCURSOR = 0x0020;
pub const WM_NCCREATE = 0x0081;
pub const WM_NCDESTROY = 0x0082;
pub const WM_NCMOUSEMOVE = 0x00A0;
pub const WM_NCLBUTTONDOWN = 0x00A1;
pub const WM_NCLBUTTONUP = 0x00A2;
pub const WM_NCLBUTTONDBLCLK = 0x00A3;
pub const WM_NCRBUTTONUP = 0x00A5;
pub const WM_SYSKEYDOWN = 0x0104;
pub const WM_SYSKEYUP = 0x0105;
pub const WM_SYSCHAR = 0x0106;
pub const WM_IME_STARTCOMPOSITION = 0x010D;
pub const WM_IME_ENDCOMPOSITION = 0x010E;
pub const WM_IME_COMPOSITION = 0x010F;
pub const WM_SYSCOMMAND = 0x0112;
pub const WM_RBUTTONDOWN = 0x0204;
pub const WM_RBUTTONDBLCLK = 0x0206;
pub const WM_MBUTTONDOWN = 0x0207;
pub const WM_MBUTTONUP = 0x0208;
pub const WM_XBUTTONDOWN = 0x020B;
pub const WM_XBUTTONUP = 0x020C;
pub const WM_MOUSEHWHEEL = 0x020E;
pub const WM_CAPTURECHANGED = 0x0215;
pub const WM_ENTERSIZEMOVE = 0x0231;
pub const WM_EXITSIZEMOVE = 0x0232;
pub const WM_DROPFILES = 0x0233;
pub const WM_IME_SETCONTEXT = 0x0281;
pub const WM_IME_CHAR = 0x0286;
pub const WM_NCMOUSELEAVE = 0x02A2;
pub const WM_MOUSELEAVE = 0x02A3;
pub const WM_DPICHANGED = 0x02E0;

pub const SC_KEYMENU = 0xF100;
pub const SIZE_MINIMIZED = 1;
pub const SIZE_MAXIMIZED = 2;
pub const WS_CAPTION: u32 = 0x00C00000;
pub const WS_EX_NOACTIVATE: u32 = 0x08000000;
pub const WS_EX_TOPMOST: u32 = 0x00000008;
pub const SWP_NOACTIVATE: u32 = 0x0010;
pub const SWP_NOREDRAW: u32 = 0x0008;
pub const HWND_BOTTOM: usize = 1;
pub const GWLP_USERDATA: i32 = -21;

pub const CREATESTRUCTW = extern struct {
    lpCreateParams: ?*anyopaque,
    hInstance: HANDLE,
    hMenu: HANDLE,
    hwndParent: ?HWND,
    cy: i32,
    cx: i32,
    y: i32,
    x: i32,
    style: i32,
    lpszName: ?PCWSTR,
    lpszClass: ?PCWSTR,
    dwExStyle: DWORD,
};
pub const TRACKMOUSEEVENT = extern struct { cbSize: DWORD, dwFlags: DWORD, hwndTrack: ?HWND, dwHoverTime: DWORD };
pub const WINDOWPLACEMENT = extern struct {
    length: u32 = @sizeOf(WINDOWPLACEMENT),
    flags: u32 = 0,
    showCmd: u32 = 0,
    ptMinPosition: POINT = .{},
    ptMaxPosition: POINT = .{},
    rcNormalPosition: RECT = .{},
};
pub const PAINTSTRUCT = extern struct { hdc: HANDLE, fErase: BOOL, rcPaint: RECT, fRestore: BOOL, fIncUpdate: BOOL, rgbReserved: [32]u8 };

pub extern "user32" fn SetProcessDpiAwarenessContext(isize) callconv(.c) BOOL;
pub extern "user32" fn GetDpiForWindow(HWND) callconv(.c) u32;
pub extern "user32" fn SetWindowLongPtrW(HWND, i32, isize) callconv(.c) isize;
pub extern "user32" fn GetWindowLongPtrW(HWND, i32) callconv(.c) isize;
pub extern "user32" fn GetSystemMetricsForDpi(i32, u32) callconv(.c) i32;
pub extern "user32" fn GetDoubleClickTime() callconv(.c) u32;
pub extern "user32" fn GetMessageTime() callconv(.c) i32;
pub extern "user32" fn GetMessagePos() callconv(.c) u32;
pub extern "user32" fn SetCapture(HWND) callconv(.c) ?HWND;
pub extern "user32" fn GetCapture() callconv(.c) ?HWND;
pub extern "user32" fn ReleaseCapture() callconv(.c) BOOL;
pub extern "user32" fn TrackMouseEvent(*TRACKMOUSEEVENT) callconv(.c) BOOL;
pub extern "user32" fn SetCursor(HANDLE) callconv(.c) HANDLE;
pub extern "user32" fn GetWindowRect(HWND, *RECT) callconv(.c) BOOL;
pub extern "user32" fn GetWindowPlacement(HWND, *WINDOWPLACEMENT) callconv(.c) BOOL;
pub extern "user32" fn SetWindowPlacement(HWND, *const WINDOWPLACEMENT) callconv(.c) BOOL;
pub extern "user32" fn MonitorFromRect(*const RECT, DWORD) callconv(.c) ?w.HMONITOR;
pub extern "user32" fn MonitorFromPoint(POINT, DWORD) callconv(.c) ?w.HMONITOR;
pub extern "user32" fn SetTimer(HWND, usize, u32, ?*const anyopaque) callconv(.c) usize;
pub extern "user32" fn KillTimer(HWND, usize) callconv(.c) BOOL;
pub extern "user32" fn PostMessageW(?HWND, u32, usize, isize) callconv(.c) BOOL;
pub extern "user32" fn SendMessageW(HWND, u32, usize, isize) callconv(.c) isize;
pub extern "user32" fn RegisterWindowMessageW(PCWSTR) callconv(.c) u32;
pub extern "user32" fn MsgWaitForMultipleObjectsEx(DWORD, ?*const HANDLE, DWORD, DWORD, DWORD) callconv(.c) DWORD;
pub extern "user32" fn DestroyWindow(HWND) callconv(.c) BOOL;
pub extern "user32" fn IsIconic(HWND) callconv(.c) BOOL;
pub extern "user32" fn SetWindowTextW(HWND, PCWSTR) callconv(.c) BOOL;
pub extern "user32" fn BeginPaint(HWND, *PAINTSTRUCT) callconv(.c) HANDLE;
pub extern "user32" fn EndPaint(HWND, *const PAINTSTRUCT) callconv(.c) BOOL;
pub extern "user32" fn InvalidateRect(HWND, ?*const RECT, BOOL) callconv(.c) BOOL;
pub extern "user32" fn GetSystemMenu(HWND, BOOL) callconv(.c) w.HMENU;
pub extern "user32" fn ClientToScreen(HWND, *POINT) callconv(.c) BOOL;
pub extern "user32" fn FlashWindow(HWND, BOOL) callconv(.c) BOOL;

// Clipboard and global memory.
pub const CF_DIB = 8;
pub const CF_UNICODETEXT = 13;
pub const CF_HDROP = 15;
pub const CF_DIBV5 = 17;
pub extern "user32" fn OpenClipboard(?HWND) callconv(.c) BOOL;
pub extern "user32" fn CloseClipboard() callconv(.c) BOOL;
pub extern "user32" fn EmptyClipboard() callconv(.c) BOOL;
pub extern "user32" fn GetClipboardData(u32) callconv(.c) HANDLE;
pub extern "user32" fn SetClipboardData(u32, HANDLE) callconv(.c) HANDLE;
pub extern "user32" fn RegisterClipboardFormatW(PCWSTR) callconv(.c) u32;
pub extern "user32" fn IsClipboardFormatAvailable(u32) callconv(.c) BOOL;
pub extern "kernel32" fn GlobalAlloc(u32, usize) callconv(.c) HANDLE;
pub extern "kernel32" fn GlobalFree(HANDLE) callconv(.c) HANDLE;
pub extern "kernel32" fn GlobalLock(HANDLE) callconv(.c) ?*anyopaque;
pub extern "kernel32" fn GlobalUnlock(HANDLE) callconv(.c) BOOL;
pub extern "kernel32" fn GlobalSize(HANDLE) callconv(.c) usize;
pub extern "kernel32" fn GetTickCount64() callconv(.c) u64;

// Dropped files.
pub extern "shell32" fn DragAcceptFiles(HWND, BOOL) callconv(.c) void;
pub extern "shell32" fn DragQueryFileW(HANDLE, u32, ?[*]u16, u32) callconv(.c) u32;
pub extern "shell32" fn DragQueryPoint(HANDLE, *POINT) callconv(.c) BOOL;
pub extern "shell32" fn DragFinish(HANDLE) callconv(.c) void;

// Input methods.
pub const GCS_COMPSTR = 0x0008;
pub const GCS_CURSORPOS = 0x0080;
pub const GCS_RESULTSTR = 0x0800;
pub const COMPOSITIONFORM = extern struct { dwStyle: DWORD, pt: POINT, rc: RECT };
pub const CANDIDATEFORM = extern struct { dwIndex: DWORD, dwStyle: DWORD, pt: POINT, rc: RECT };
pub extern "imm32" fn ImmGetContext(HWND) callconv(.c) HANDLE;
pub extern "imm32" fn ImmReleaseContext(HWND, HANDLE) callconv(.c) BOOL;
pub extern "imm32" fn ImmGetCompositionStringW(HANDLE, DWORD, ?*anyopaque, DWORD) callconv(.c) i32;
pub extern "imm32" fn ImmSetCompositionWindow(HANDLE, *const COMPOSITIONFORM) callconv(.c) BOOL;
pub extern "imm32" fn ImmSetCandidateWindow(HANDLE, *const CANDIDATEFORM) callconv(.c) BOOL;
pub extern "imm32" fn ImmAssociateContextEx(HWND, HANDLE, DWORD) callconv(.c) BOOL;
pub extern "imm32" fn ImmNotifyIME(HANDLE, DWORD, DWORD, DWORD) callconv(.c) BOOL;

// Tray and icons.
pub const NOTIFYICONDATAW = extern struct {
    cbSize: DWORD = @sizeOf(NOTIFYICONDATAW),
    hWnd: ?HWND = null,
    uID: u32 = 0,
    uFlags: u32 = 0,
    uCallbackMessage: u32 = 0,
    hIcon: w.HICON = null,
    szTip: [128]u16 = @splat(0),
    dwState: DWORD = 0,
    dwStateMask: DWORD = 0,
    szInfo: [256]u16 = @splat(0),
    uVersion: u32 = 0,
    szInfoTitle: [64]u16 = @splat(0),
    dwInfoFlags: DWORD = 0,
    guidItem: [4]u32 = @splat(0),
    hBalloonIcon: w.HICON = null,
};
pub extern "shell32" fn Shell_NotifyIconW(DWORD, *const NOTIFYICONDATAW) callconv(.c) BOOL;
pub const ICONINFO = extern struct { fIcon: BOOL, xHotspot: DWORD, yHotspot: DWORD, hbmMask: ?w.HBITMAP, hbmColor: ?w.HBITMAP };
pub extern "user32" fn CreateIconIndirect(*const ICONINFO) callconv(.c) w.HICON;
pub extern "gdi32" fn CreateBitmap(i32, i32, u32, u32, ?*const anyopaque) callconv(.c) ?w.HBITMAP;
pub const APPBARDATA = extern struct { cbSize: DWORD, hWnd: ?HWND, uCallbackMessage: u32, uEdge: u32, rc: RECT, lParam: isize };
pub extern "shell32" fn SHAppBarMessage(DWORD, *APPBARDATA) callconv(.c) usize;
pub extern "dwmapi" fn DwmSetWindowAttribute(HWND, DWORD, *const anyopaque, DWORD) callconv(.c) HRESULT;
pub extern "opengl32" fn wglGetProcAddress([*:0]const u8) callconv(.c) ?*const anyopaque;

// COM file dialogs (IFileOpenDialog and IFileSaveDialog share their start).
pub const GUID = extern struct { a: u32, b: u16, c: u16, d: [8]u8 };
pub const CLSID_FileOpenDialog = GUID{ .a = 0xDC1C5A9C, .b = 0xE88A, .c = 0x4dde, .d = .{ 0xA5, 0xA1, 0x60, 0xF8, 0x2A, 0x20, 0xAE, 0xF7 } };
pub const CLSID_FileSaveDialog = GUID{ .a = 0xC0B4E2F3, .b = 0xBA21, .c = 0x4773, .d = .{ 0x8D, 0xBA, 0x33, 0x5E, 0xC9, 0x46, 0xEB, 0x8B } };
pub const IID_IFileOpenDialog = GUID{ .a = 0xD57C7288, .b = 0xD4AD, .c = 0x4768, .d = .{ 0xBE, 0x02, 0x9D, 0x96, 0x95, 0x32, 0xD9, 0x60 } };
pub const IID_IFileSaveDialog = GUID{ .a = 0x84BCCD23, .b = 0x5FDE, .c = 0x4CDB, .d = .{ 0xAE, 0xA4, 0xAF, 0x64, 0xB8, 0x3D, 0x78, 0xAB } };
pub const CLSID_TaskbarList = GUID{ .a = 0x56FDF344, .b = 0xFD6D, .c = 0x11D0, .d = .{ 0x95, 0x8A, 0x00, 0x60, 0x97, 0xC9, 0xA0, 0x90 } };
pub const IID_ITaskbarList3 = GUID{ .a = 0xEA1AFB91, .b = 0x9E28, .c = 0x4B86, .d = .{ 0x90, 0xE9, 0x9E, 0x9F, 0x8A, 0x5E, 0xEF, 0xAF } };
pub const TaskbarList = extern struct {
    v: *const extern struct {
        QueryInterface: Unused,
        AddRef: Unused,
        Release: *const fn (*TaskbarList) callconv(.c) u32,
        HrInit: *const fn (*TaskbarList) callconv(.c) HRESULT,
        AddTab: Unused,
        DeleteTab: Unused,
        ActivateTab: Unused,
        SetActiveAlt: Unused,
        MarkFullscreenWindow: Unused,
        SetProgressValue: *const fn (*TaskbarList, HWND, u64, u64) callconv(.c) HRESULT,
        SetProgressState: *const fn (*TaskbarList, HWND, i32) callconv(.c) HRESULT,
    },
};
pub const FILTERSPEC = extern struct { name: PCWSTR, spec: PCWSTR };
const Unused = *const anyopaque;
pub const FileDialog = extern struct {
    v: *const extern struct {
        QueryInterface: Unused,
        AddRef: Unused,
        Release: *const fn (*FileDialog) callconv(.c) u32,
        Show: *const fn (*FileDialog, ?HWND) callconv(.c) HRESULT,
        SetFileTypes: *const fn (*FileDialog, u32, [*]const FILTERSPEC) callconv(.c) HRESULT,
        SetFileTypeIndex: Unused,
        GetFileTypeIndex: Unused,
        Advise: Unused,
        Unadvise: Unused,
        SetOptions: *const fn (*FileDialog, u32) callconv(.c) HRESULT,
        GetOptions: *const fn (*FileDialog, *u32) callconv(.c) HRESULT,
        SetDefaultFolder: Unused,
        SetFolder: Unused,
        GetFolder: Unused,
        GetCurrentSelection: Unused,
        SetFileName: *const fn (*FileDialog, PCWSTR) callconv(.c) HRESULT,
        GetFileName: Unused,
        SetTitle: *const fn (*FileDialog, PCWSTR) callconv(.c) HRESULT,
        SetOkButtonLabel: Unused,
        SetFileNameLabel: Unused,
        GetResult: *const fn (*FileDialog, *?*ShellItem) callconv(.c) HRESULT,
        AddPlace: Unused,
        SetDefaultExtension: *const fn (*FileDialog, PCWSTR) callconv(.c) HRESULT,
        Close: Unused,
        SetClientGuid: Unused,
        ClearClientData: Unused,
        SetFilter: Unused,
        /// IFileOpenDialog only.
        GetResults: *const fn (*FileDialog, *?*ShellItemArray) callconv(.c) HRESULT,
    },
};
pub const ShellItem = extern struct {
    v: *const extern struct {
        QueryInterface: Unused,
        AddRef: Unused,
        Release: *const fn (*ShellItem) callconv(.c) u32,
        BindToHandler: Unused,
        GetParent: Unused,
        GetDisplayName: *const fn (*ShellItem, u32, *?[*:0]u16) callconv(.c) HRESULT,
    },
};
pub const ShellItemArray = extern struct {
    v: *const extern struct {
        QueryInterface: Unused,
        AddRef: Unused,
        Release: *const fn (*ShellItemArray) callconv(.c) u32,
        BindToHandler: Unused,
        GetPropertyStore: Unused,
        GetPropertyDescriptionList: Unused,
        GetAttributes: Unused,
        GetCount: *const fn (*ShellItemArray, *u32) callconv(.c) HRESULT,
        GetItemAt: *const fn (*ShellItemArray, u32, *?*ShellItem) callconv(.c) HRESULT,
    },
};
pub extern "ole32" fn CoInitializeEx(HANDLE, DWORD) callconv(.c) HRESULT;
pub extern "ole32" fn CoUninitialize() callconv(.c) void;
pub extern "ole32" fn CoCreateInstance(*const GUID, HANDLE, DWORD, *const GUID, *?*FileDialog) callconv(.c) HRESULT;
pub extern "ole32" fn CoTaskMemFree(HANDLE) callconv(.c) void;
