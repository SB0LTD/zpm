//! A program's windows on Windows: borderless and translucent like zpm's
//! glass look, with everything the frame would have given (resize edges,
//! snap, maximise, per-monitor DPI), and the messages turned into
//! ui_kit.input Events. OpenGL through the window's own context.
//!
//!     var w: Window = undefined;          // stable storage, one per window
//!     try w.open(.{ .class_name = L("MyApp"), .title = "My app", .transfer = &buffer });
//!     try w.makeCurrent();
//!     while (running) {
//!         pump(16);                       // wait for messages, at most 16 ms
//!         while (w.next()) |event| ...
//!         ... draw ... w.swap();
//!     }
//!     w.close();
//!
//! Windows belong to the thread that opened them; only `wake` may be called
//! from others. Text and file names in events live in the caller's
//! `transfer` buffer or the window and hold until the next event is asked
//! for. Nothing here allocates; the clipboard's own memory is Windows'.
//!
//! On macOS the same names are app_window_mac.sig.

const std = @import("std");
const kit = @import("ui_kit");
const w32 = @import("win32");
const x = @import("app_win32.sig");
const mac = if (@import("builtin").os.tag == .macos) @import("app_window_mac.sig") else struct {};
const on_mac = @import("builtin").os.tag == .macos;

const input = kit.input;
const Event = input.Event;
const Rect = kit.canvas.Rect;

pub const Error = error{
    CreateFailed,
    /// The context could not be made or made current.
    NoOpenGl,
    /// Another program holds the clipboard.
    ClipboardBusy,
    /// The clipboard holds nothing of the kind asked for.
    ClipboardEmpty,
    /// A picture in a form this does not read.
    Unsupported,
    /// The result does not fit the caller's buffer.
    TooLarge,
    /// A title, name or filter is longer than Windows takes.
    TextTooLong,
    DialogFailed,
    TrayFailed,
    BadPicture,
};

/// What a point of the window is to the system.
pub const Area = enum {
    client,
    /// Drags the window; a double click maximises it.
    caption,
    /// The maximise button: hovering shows Windows' snap layouts. Its mouse
    /// events still arrive like any other.
    maximize,
};

pub const Cursor = enum { arrow, text, hand, resize_h, resize_v, resize_nwse, resize_nesw, move, wait, busy, cross, forbidden, none };

/// Where a window was, in the screen's pixels. Keep it as text with
/// `format` and `parse`.
pub const Placement = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    maximized: bool = false,

    /// `buf` of 64 bytes always does.
    pub fn format(p: Placement, buf: []u8) error{NoSpaceLeft}![]const u8 {
        return std.fmt.bufPrint(buf, "{d} {d} {d} {d} {s}", .{ p.x, p.y, p.w, p.h, if (p.maximized) "max" else "normal" });
    }

    pub fn parse(s: []const u8) ?Placement {
        var it = std.mem.tokenizeAny(u8, s, " \r\n");
        var v: [4]i32 = undefined;
        for (&v) |*n| n.* = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
        const state = it.next() orelse return null;
        if (it.next() != null) return null;
        if (v[2] < 50 or v[3] < 50 or v[2] > 32000 or v[3] > 32000 or v[0] < -100_000 or v[0] > 100_000 or v[1] < -100_000 or v[1] > 100_000) return null;
        const max = std.mem.eql(u8, state, "max");
        if (!max and !std.mem.eql(u8, state, "normal")) return null;
        return .{ .x = v[0], .y = v[1], .w = v[2], .h = v[3], .maximized = max };
    }
};

pub const Options = struct {
    /// Unique to the program; windows may share it.
    class_name: [*:0]const u16,
    title: []const u8,
    /// Logical pixels.
    width: f32 = 1100,
    height: f32 = 720,
    min_width: f32 = 480,
    min_height: f32 = 320,
    /// Of 255. The glass look's 236; 255 is opaque.
    opacity: u8 = kit.glass.WINDOW_OPACITY,
    /// Where it was last time; ignored when no monitor shows it any more.
    placement: ?Placement = null,
    /// Never takes the keyboard (tests, notices).
    no_activate: bool = false,
    /// Behind all other windows, and not in the taskbar (tests).
    behind: bool = false,
    visible: bool = true,
    /// Another window this one stays above.
    owner: ?*Window = null,
    vsync: bool = true,
    /// What a point is: caption, maximise button or client. Logical pixels.
    hit: ?*const fn (ctx: ?*anyopaque, px: f32, py: f32) Area = null,
    /// Called while the user holds the frame or a menu and the program's own
    /// loop stands still: draw and swap.
    frame: ?*const fn (ctx: ?*anyopaque) void = null,
    ctx: ?*anyopaque = null,
    /// Pasted text and the names of pasted and dropped files. As large as
    /// the largest paste to accept.
    transfer: []u8,
};

pub const MenuItem = struct {
    /// 0 with an empty label: a separating line.
    id: u16 = 0,
    label: []const u8 = "",
    checked: bool = false,
    disabled: bool = false,
};

pub const Filter = struct {
    /// "Pictures"
    name: []const u8,
    /// "*.png;*.jpg"
    patterns: []const u8,
};

pub const Dialog = struct {
    title: []const u8 = "",
    filters: []const Filter = &.{},
    /// Suggested file name when saving.
    name: []const u8 = "",
    /// Added when the user types none ("png").
    extension: []const u8 = "",
};

pub const Picture = struct { w: u32, h: u32, rgba: []u8 };

pub const MAX_FILES = 512;
const EVENTS = 512;
const WM_TRAY = w32.WM_APP + 1;
const WM_WAKE = w32.WM_APP + 2;
const FRAME_TIMER: usize = 0x5B00;
const TIMER_BASE: usize = 0x10000;

/// An event as it waits: what needs a buffer is fetched when asked for.
const Queued = union(enum) {
    ready: Event,
    char: u21,
    paste,
    drop: struct { handle: x.HANDLE, px: f32, py: f32 },
    preedit: struct { at: u32, len: u32, cursor: u32 },
    commit: struct { at: u32, len: u32 },
};

threadlocal var windows: ?*Window = null;
threadlocal var taskbar_created: u32 = 0;

/// What the system itself draws into the window: three buttons at its top
/// left. Empty: the program draws its own.
pub const system_buttons: Rect = if (on_mac) mac.BUTTONS else .{};

/// The user asked the system to end the program; a `close` came with it.
/// Says so once: who then stays may close a window later and mean only that.
pub fn quitAsked() bool {
    if (!on_mac) return false;
    defer mac.quit_asked = false;
    return mac.quit_asked;
}

pub const Window = if (on_mac) mac.Window else Win;

const Win = struct {
    hwnd: w32.HWND,
    dc: ?w32.HDC,
    context: ?w32.HGLRC,
    options: Options,
    /// Device pixels per logical pixel.
    scale: f32,
    /// The inside, in device pixels.
    width: u32,
    height: u32,
    maximized: bool,
    minimized: bool,
    focused: bool,
    /// Windows asked for the picture again (it may be redrawn any time).
    needs_paint: bool,
    /// Events that did not fit the queue. More than 512 between two frames:
    /// the program is not reading them.
    lost: u32,

    queue: [EVENTS]Queued,
    head: usize,
    count: usize,
    chars: [64]u8,
    files: [MAX_FILES][]const u8,
    ime: [8192]u8,
    ime_n: usize,

    buttons: input.Buttons,
    tracking: bool,
    high_surrogate: u16,
    clicks: u8,
    click_time: i32,
    click_at: w32.POINT,
    click_button: input.Button,
    cursor: Cursor,
    ime_rect: x.RECT,
    waking: std.atomic.Value(u32),
    icon: w32.HICON,
    icon_large: w32.HICON,
    tray: ?[]const MenuItem,
    tray_tip: [128]u16,
    link: ?*Window,

    // ── Life ────────────────────────────────────────────────────────────────

    pub fn open(w: *Window, options: Options) Error!void {
        // (fails when the program is already set up, by a manifest or before)
        _ = x.SetProcessDpiAwarenessContext(-4);
        if (taskbar_created == 0) taskbar_created = x.RegisterWindowMessageW(w32.L("TaskbarCreated"));
        w.* = .{
            .hwnd = undefined,
            .dc = null,
            .context = null,
            .options = options,
            .scale = 1,
            .width = 0,
            .height = 0,
            .maximized = false,
            .minimized = false,
            .focused = false,
            .needs_paint = true,
            .lost = 0,
            .queue = undefined,
            .head = 0,
            .count = 0,
            .chars = undefined,
            .files = undefined,
            .ime = undefined,
            .ime_n = 0,
            .buttons = .{},
            .tracking = false,
            .high_surrogate = 0,
            .clicks = 0,
            .click_time = 0,
            .click_at = .{},
            .click_button = .left,
            .cursor = .arrow,
            .ime_rect = .{},
            .waking = .init(0),
            .icon = null,
            .icon_large = null,
            .tray = null,
            .tray_tip = @splat(0),
            .link = null,
        };
        const instance = w32.GetModuleHandleW(null);
        const class = w32.WNDCLASSEXW{
            .style = w32.CS_OWNDC | w32.CS_HREDRAW | w32.CS_VREDRAW,
            .lpfnWndProc = procedure,
            .hInstance = instance,
            .hCursor = w32.LoadCursorW(null, w32.IDC_ARROW),
            .lpszClassName = options.class_name,
        };
        // (0 for a second window of the class: CreateWindow then finds it)
        _ = w32.RegisterClassExW(&class);
        var title: [512]u16 = undefined;
        const t = try wide(options.title, &title);
        const style = w32.WS_POPUP | x.WS_CAPTION | w32.WS_THICKFRAME | w32.WS_SYSMENU | w32.WS_MINIMIZEBOX | w32.WS_MAXIMIZEBOX;
        var ex: u32 = w32.WS_EX_LAYERED | w32.WS_EX_APPWINDOW;
        if (options.behind) ex = w32.WS_EX_LAYERED | w32.WS_EX_TOOLWINDOW;
        if (options.no_activate) ex |= x.WS_EX_NOACTIVATE;
        w.hwnd = w32.CreateWindowExW(ex, options.class_name, t, style, 0, 0, 640, 480, if (options.owner) |o| o.hwnd else null, null, instance, w) orelse return error.CreateFailed;
        errdefer w.close();
        w.link = windows;
        windows = w;
        _ = w32.SetLayeredWindowAttributes(w.hwnd, 0, options.opacity, w32.LWA_ALPHA);
        // Windows 11: round corners, a dark frame, no light border line.
        const round: u32 = 2;
        const dark: i32 = 1;
        const none: u32 = 0xFFFFFFFE;
        _ = x.DwmSetWindowAttribute(w.hwnd, 33, &round, 4);
        _ = x.DwmSetWindowAttribute(w.hwnd, 20, &dark, 4);
        _ = x.DwmSetWindowAttribute(w.hwnd, 34, &none, 4);
        x.DragAcceptFiles(w.hwnd, 1);

        w.place(options.placement);
        w.dc = w32.GetDC(w.hwnd);
        w.count = 0;
        if (options.visible) w.show();
        w.push(.{ .resize = w.sizeEvent() });
    }

    pub fn close(w: *Window) void {
        w.removeTray();
        var p = &windows;
        while (p.*) |o| {
            if (o == w) {
                p.* = w.link;
                break;
            }
            p = &o.link;
        }
        if (w.context) |c| {
            _ = w32.wglMakeCurrent(null, null);
            _ = w32.wglDeleteContext(c);
            w.context = null;
        }
        // Handles still waiting.
        while (w.count > 0) {
            const q = w.pop();
            if (q == .drop) x.DragFinish(q.drop.handle);
        }
        if (w.dc) |dc| _ = w32.ReleaseDC(w.hwnd, dc);
        w.dc = null;
        _ = x.DestroyWindow(w.hwnd);
        if (w.icon_large != null and w.icon_large != w.icon) _ = w32.DestroyIcon(w.icon_large);
        if (w.icon != null) _ = w32.DestroyIcon(w.icon);
        w.icon = null;
        w.icon_large = null;
    }

    fn place(w: *Window, saved: ?Placement) void {
        if (saved) |p| {
            const r = x.RECT{ .left = p.x, .top = p.y, .right = p.x + p.w, .bottom = p.y + p.h };
            if (visibleOnScreen(r)) {
                w.at(r);
                w.maximized = p.maximized;
                w.measure();
                return;
            }
        }
        // The middle of the monitor the pointer is on.
        var pt = w32.POINT{};
        _ = w32.GetCursorPos(&pt);
        var info = w32.MONITORINFO{};
        _ = w32.GetMonitorInfoW(x.MonitorFromPoint(pt, w32.MONITOR_DEFAULTTONEAREST), &info);
        const a = info.rcWork;
        // (first there, so that its DPI is known)
        _ = w32.SetWindowPos(w.hwnd, null, a.left + 8, a.top + 8, 0, 0, w32.SWP_NOSIZE | w32.SWP_NOZORDER | x.SWP_NOACTIVATE);
        w.scale = @as(f32, @floatFromInt(@max(48, x.GetDpiForWindow(w.hwnd)))) / 96;
        const cw = @min(px(w.options.width * w.scale), a.right - a.left);
        const ch = @min(px(w.options.height * w.scale), a.bottom - a.top);
        const left = a.left + @divFloor(a.right - a.left - cw, 2);
        const top = a.top + @divFloor(a.bottom - a.top - ch, 2);
        w.at(.{ .left = left, .top = top, .right = left + cw, .bottom = top + ch });
    }

    fn at(w: *Window, r: x.RECT) void {
        _ = w32.SetWindowPos(w.hwnd, null, r.left, r.top, r.right - r.left, r.bottom - r.top, w32.SWP_NOZORDER | x.SWP_NOACTIVATE | w32.SWP_FRAMECHANGED);
        w.measure();
    }

    fn measure(w: *Window) void {
        var r = x.RECT{};
        _ = w32.GetClientRect(w.hwnd, &r);
        w.width = @intCast(@max(0, r.right));
        w.height = @intCast(@max(0, r.bottom));
        w.scale = @as(f32, @floatFromInt(@max(48, x.GetDpiForWindow(w.hwnd)))) / 96;
    }

    fn sizeEvent(w: *const Window) input.Resize {
        return .{ .w = @as(f32, @floatFromInt(w.width)) / w.scale, .h = @as(f32, @floatFromInt(w.height)) / w.scale, .scale = w.scale };
    }

    /// Where the window is now, to give back in `Options.placement`.
    pub fn placement(w: *const Window) Placement {
        var wp = x.WINDOWPLACEMENT{};
        _ = x.GetWindowPlacement(w.hwnd, &wp);
        var r = wp.rcNormalPosition;
        if (w32.IsZoomed(w.hwnd) == 0 and x.IsIconic(w.hwnd) == 0) {
            _ = x.GetWindowRect(w.hwnd, &r);
        } else {
            // (that rectangle counts from the work area's corner)
            var info = w32.MONITORINFO{};
            if (w32.GetMonitorInfoW(x.MonitorFromRect(&r, w32.MONITOR_DEFAULTTONEAREST), &info) != 0) {
                const dx = info.rcWork.left - info.rcMonitor.left;
                const dy = info.rcWork.top - info.rcMonitor.top;
                r = .{ .left = r.left + dx, .top = r.top + dy, .right = r.right + dx, .bottom = r.bottom + dy };
            }
        }
        // Minimised from maximised comes back maximised.
        const max = w32.IsZoomed(w.hwnd) != 0 or (x.IsIconic(w.hwnd) != 0 and wp.flags & 2 != 0);
        return .{ .x = r.left, .y = r.top, .w = r.right - r.left, .h = r.bottom - r.top, .maximized = max };
    }

    pub fn show(w: *Window) void {
        if (w.options.behind) {
            _ = w32.ShowWindow(w.hwnd, 4);
            _ = w32.SetWindowPos(w.hwnd, @ptrFromInt(x.HWND_BOTTOM), 0, 0, 0, 0, w32.SWP_NOMOVE | w32.SWP_NOSIZE | x.SWP_NOACTIVATE);
            return;
        }
        const quiet = w.options.no_activate;
        // (`maximized` before the first showing: from the placement)
        _ = w32.ShowWindow(w.hwnd, if (w.maximized) w32.SW_MAXIMIZE else if (quiet) 4 else w32.SW_SHOW);
        if (!quiet) _ = w32.SetForegroundWindow(w.hwnd);
    }

    pub fn hide(w: *Window) void {
        _ = w32.ShowWindow(w.hwnd, w32.SW_HIDE);
    }
    pub fn minimize(w: *Window) void {
        _ = w32.ShowWindow(w.hwnd, w32.SW_MINIMIZE);
    }
    pub fn toggleMaximize(w: *Window) void {
        _ = w32.ShowWindow(w.hwnd, if (w32.IsZoomed(w.hwnd) != 0) w32.SW_RESTORE else w32.SW_MAXIMIZE);
    }
    /// Bring it to the front, also from the tray or minimised.
    pub fn activate(w: *Window) void {
        _ = w32.ShowWindow(w.hwnd, if (x.IsIconic(w.hwnd) != 0) w32.SW_RESTORE else w32.SW_SHOW);
        _ = w32.SetForegroundWindow(w.hwnd);
    }
    /// Blink in the taskbar.
    pub fn flash(w: *Window) void {
        _ = x.FlashWindow(w.hwnd, 1);
    }

    /// The bar on the window's button in the taskbar.
    pub const Progress = union(enum) {
        none,
        /// Work without a known end.
        busy,
        /// Of 1000.
        part: u16,
        failed,
    };
    /// False: the taskbar has none, or it is not there yet; ask again later.
    pub fn setProgress(w: *Window, p: Progress) bool {
        const S = struct {
            var bar: ?*x.TaskbarList = null;
        };
        if (S.bar == null) {
            _ = x.CoInitializeEx(null, 2);
            var made: ?*x.TaskbarList = null;
            if (x.CoCreateInstance(&x.CLSID_TaskbarList, null, 1, &x.IID_ITaskbarList3, @ptrCast(&made)) < 0) return false;
            const bar = made orelse return false;
            if (bar.v.HrInit(bar) < 0) {
                _ = bar.v.Release(bar);
                return false;
            }
            S.bar = bar;
        }
        const bar = S.bar.?;
        const kind: i32 = switch (p) {
            .none => 0,
            .busy => 1,
            .part => 2,
            .failed => 4,
        };
        if (bar.v.SetProgressState(bar, w.hwnd, kind) < 0) return false;
        return switch (p) {
            .part => |n| bar.v.SetProgressValue(bar, w.hwnd, @min(n, 1000), 1000) >= 0,
            .failed => bar.v.SetProgressValue(bar, w.hwnd, 1000, 1000) >= 0,
            else => true,
        };
    }

    /// How solid the whole window is, of 255, and whether its frame is dark.
    pub fn setLook(w: *Window, opacity: u8, dark: bool) void {
        const on: i32 = @intFromBool(dark);
        _ = w32.SetLayeredWindowAttributes(w.hwnd, 0, opacity, w32.LWA_ALPHA);
        _ = x.DwmSetWindowAttribute(w.hwnd, 20, &on, 4);
        w.options.opacity = opacity;
    }

    pub fn setTitle(w: *Window, title: []const u8) Error!void {
        var buf: [512]u16 = undefined;
        _ = x.SetWindowTextW(w.hwnd, try wide(title, &buf));
    }

    /// The inside in logical pixels.
    pub fn size(w: *const Window) kit.canvas.Vec2 {
        const s = w.sizeEvent();
        return .{ .x = s.w, .y = s.h };
    }

    // ── OpenGL ──────────────────────────────────────────────────────────────

    /// Make the window's OpenGL context current, creating it the first time.
    pub fn makeCurrent(w: *Window) Error!void {
        const dc = w.dc orelse return error.NoOpenGl;
        if (w.context == null) {
            const want = w32.PIXELFORMATDESCRIPTOR{
                .dwFlags = w32.PFD_DRAW_TO_WINDOW | w32.PFD_SUPPORT_OPENGL | w32.PFD_DOUBLEBUFFER,
                .iPixelType = w32.PFD_TYPE_RGBA,
                .cColorBits = 24,
                .cAlphaBits = 8,
                .iLayerType = w32.PFD_MAIN_PLANE,
            };
            const format = w32.ChoosePixelFormat(dc, &want);
            if (format == 0 or w32.SetPixelFormat(dc, format, &want) == 0) return error.NoOpenGl;
            w.context = w32.wglCreateContext(dc) orelse return error.NoOpenGl;
            if (w32.wglMakeCurrent(dc, w.context) == 0) return error.NoOpenGl;
            if (x.wglGetProcAddress("wglSwapIntervalEXT")) |p| {
                if (@intFromPtr(p) > 3) {
                    const interval: *const fn (i32) callconv(.c) w32.BOOL = @ptrCast(@alignCast(p));
                    _ = interval(@intFromBool(w.options.vsync));
                }
            }
            return;
        }
        if (w32.wglMakeCurrent(dc, w.context) == 0) return error.NoOpenGl;
    }

    /// Show what was drawn.
    pub fn swap(w: *Window) void {
        w.needs_paint = false;
        if (w.dc) |dc| _ = w32.SwapBuffers(dc);
    }

    // ── Events ──────────────────────────────────────────────────────────────

    /// The next event, or null when there is none. Slices in it hold until
    /// the next call.
    pub fn next(w: *Window) ?Event {
        if (w.count == 0) return null;
        switch (w.pop()) {
            .ready => |e| return e,
            .char => |first| {
                // Characters typed one after another come as one text.
                var n: usize = kit.unicode.encode(first, w.chars[0..4]);
                while (w.count > 0 and n + 4 <= w.chars.len) {
                    const q = w.queue[w.head];
                    if (q != .char) break;
                    n += kit.unicode.encode(q.char, w.chars[n..][0..4]);
                    _ = w.pop();
                }
                return .{ .text = w.chars[0..n] };
            },
            .preedit => |p| return .{ .ime_preedit = .{ .text = w.ime[p.at..][0..p.len], .cursor = p.cursor } },
            .commit => |p| return .{ .ime_commit = w.ime[p.at..][0..p.len] },
            .paste => return w.pasted(),
            .drop => |d| {
                defer x.DragFinish(d.handle);
                const files = fileNames(d.handle, w.options.transfer, &w.files) catch return .{ .transfer_failed = .too_large };
                return .{ .drop = .{ .x = d.px, .y = d.py, .files = files } };
            },
        }
    }

    fn pop(w: *Window) Queued {
        const q = w.queue[w.head];
        w.head = (w.head + 1) % EVENTS;
        w.count -= 1;
        return q;
    }

    fn put(w: *Window, q: Queued) void {
        if (w.count > 0 and q == .ready) {
            const last = &w.queue[(w.head + w.count - 1) % EVENTS];
            // Only the newest of moves, sizes and ticks in a row matters.
            if (last.* == .ready) switch (q.ready) {
                .mouse_move, .resize, .tick => if (std.meta.activeTag(last.ready) == std.meta.activeTag(q.ready)) {
                    last.* = q;
                    return;
                },
                else => {},
            };
        }
        if (w.count == EVENTS) {
            w.lost += 1;
            if (q == .drop) x.DragFinish(q.drop.handle);
            return;
        }
        w.queue[(w.head + w.count) % EVENTS] = q;
        w.count += 1;
    }

    fn push(w: *Window, e: Event) void {
        w.put(.{ .ready = e });
    }

    /// Ask for a `timer` event every `ms` milliseconds.
    pub fn setTimer(w: *Window, id: u16, ms: u32) void {
        _ = x.SetTimer(w.hwnd, TIMER_BASE + id, @max(10, ms), null);
    }
    pub fn stopTimer(w: *Window, id: u16) void {
        _ = x.KillTimer(w.hwnd, TIMER_BASE + id);
    }

    /// From any thread: end `pump`'s waiting and send a `wake` event. Many
    /// calls before the loop sees them are one event.
    pub fn wake(w: *Window) void {
        if (w.waking.swap(1, .acq_rel) != 0) return;
        if (x.PostMessageW(w.hwnd, WM_WAKE, 0, 0) == 0) w.waking.store(0, .release);
    }

    pub fn setCursor(w: *Window, c: Cursor) void {
        if (w.cursor == c) return;
        w.cursor = c;
        if (w.tracking) _ = x.SetCursor(@ptrCast(cursorHandle(c)));
    }

    /// Where the caret is (logical pixels): input methods put their window
    /// under it, and do not cover it.
    pub fn setImeRect(w: *Window, r: Rect) void {
        w.ime_rect = .{
            .left = px(r.x * w.scale),
            .top = px(r.y * w.scale),
            .right = px(r.right() * w.scale),
            .bottom = px(r.bottom() * w.scale),
        };
        w.placeIme();
    }

    /// Off where text cannot be typed: keys then are shortcuts, not letters
    /// for the input method.
    pub fn setImeEnabled(w: *Window, on: bool) void {
        _ = x.ImmAssociateContextEx(w.hwnd, null, if (on) 0x10 else 0);
    }

    fn placeIme(w: *Window) void {
        const c = x.ImmGetContext(w.hwnd) orelse return;
        defer _ = x.ImmReleaseContext(w.hwnd, c);
        const pt = w32.POINT{ .x = w.ime_rect.left, .y = w.ime_rect.top };
        _ = x.ImmSetCompositionWindow(c, &.{ .dwStyle = 0x20, .pt = pt, .rc = .{} });
        _ = x.ImmSetCandidateWindow(c, &.{ .dwIndex = 0, .dwStyle = 0x80, .pt = pt, .rc = w.ime_rect });
    }

    fn imeString(w: *Window, c: x.HANDLE, which: u32, cursor: ?*u32) ?struct { at: u32, len: u32 } {
        var units: [2048]u16 = undefined;
        const bytes = x.ImmGetCompositionStringW(c, which, &units, @sizeOf(@TypeOf(units)));
        if (bytes < 0) return null;
        const text = units[0..@intCast(@divTrunc(bytes, 2))];
        const at_ = w.ime_n;
        const s = narrow(text, w.ime[at_..]) catch {
            w.lost += 1;
            return null;
        };
        if (cursor) |out| {
            const units_before: usize = @min(text.len, out.*);
            out.* = @intCast(narrowLen(text[0..units_before]));
        }
        w.ime_n += s.len;
        return .{ .at = @intCast(at_), .len = @intCast(s.len) };
    }

    // ── Clipboard ───────────────────────────────────────────────────────────

    fn openClipboard(w: *Window) Error!void {
        // (whoever has it open is usually done within milliseconds)
        for (0..10) |_| {
            if (x.OpenClipboard(w.hwnd) != 0) return;
            w32.Sleep(5);
        }
        return error.ClipboardBusy;
    }

    /// The clipboard's text into `out`, line ends as "\n".
    pub fn clipboardText(w: *Window, out: []u8) Error![]u8 {
        try w.openClipboard();
        defer _ = x.CloseClipboard();
        const h = x.GetClipboardData(x.CF_UNICODETEXT) orelse return error.ClipboardEmpty;
        const p = x.GlobalLock(h) orelse return error.ClipboardEmpty;
        defer _ = x.GlobalUnlock(h);
        const all = @as([*]const u16, @ptrCast(@alignCast(p)))[0 .. x.GlobalSize(h) / 2];
        const len = std.mem.indexOfScalar(u16, all, 0) orelse all.len;
        return unixLines(try narrow(all[0..len], out));
    }

    /// The clipboard's formatted text as it stands there: Windows' "HTML
    /// Format", UTF-8 with a short head that says where the copied part is.
    pub fn clipboardHtml(w: *Window, out: []u8) Error![]u8 {
        const format = x.RegisterClipboardFormatW(w32.L("HTML Format"));
        if (format == 0 or x.IsClipboardFormatAvailable(format) == 0) return error.ClipboardEmpty;
        try w.openClipboard();
        defer _ = x.CloseClipboard();
        const h = x.GetClipboardData(format) orelse return error.ClipboardEmpty;
        const p = x.GlobalLock(h) orelse return error.ClipboardEmpty;
        defer _ = x.GlobalUnlock(h);
        const all = @as([*]const u8, @ptrCast(p))[0..x.GlobalSize(h)];
        const text = all[0 .. std.mem.indexOfScalar(u8, all, 0) orelse all.len];
        if (text.len > out.len) return error.TooLarge;
        @memcpy(out[0..text.len], text);
        return out[0..text.len];
    }

    /// Put text on the clipboard, for every program.
    pub fn setClipboardText(w: *Window, text: []const u8) Error!void {
        // Windows' line ends, UTF-16, in memory that becomes the clipboard's.
        var units: usize = 1;
        var i: usize = 0;
        while (i < text.len) {
            const d = kit.unicode.decode(text, i);
            units += if (d.cp > 0xFFFF) 2 else 1;
            if (d.cp == '\n' and (i == 0 or text[i - 1] != '\r')) units += 1;
            i += d.len;
        }
        const h = x.GlobalAlloc(2, units * 2) orelse return error.TooLarge;
        errdefer _ = x.GlobalFree(h);
        const out: [*]u16 = @ptrCast(@alignCast(x.GlobalLock(h) orelse return error.TooLarge));
        var n: usize = 0;
        i = 0;
        while (i < text.len) {
            const d = kit.unicode.decode(text, i);
            if (d.cp == '\n' and (i == 0 or text[i - 1] != '\r')) {
                out[n] = '\r';
                n += 1;
            }
            n += encode16(if (d.cp == 0) 0xFFFD else d.cp, out[n..][0..2]);
            i += d.len;
        }
        out[n] = 0;
        _ = x.GlobalUnlock(h);
        try w.give(x.CF_UNICODETEXT, h);
    }

    /// Hand memory to the clipboard; it is Windows' then.
    fn give(w: *Window, format: u32, h: x.HANDLE) Error!void {
        try w.openClipboard();
        defer _ = x.CloseClipboard();
        _ = x.EmptyClipboard();
        if (x.SetClipboardData(format, h) == null) return error.ClipboardBusy;
    }

    /// The clipboard's picture as straight RGBA into `out`.
    pub fn clipboardImage(w: *Window, out: []u8) Error!Picture {
        try w.openClipboard();
        defer _ = x.CloseClipboard();
        const h = x.GetClipboardData(x.CF_DIBV5) orelse x.GetClipboardData(x.CF_DIB) orelse return error.ClipboardEmpty;
        const p = x.GlobalLock(h) orelse return error.ClipboardEmpty;
        defer _ = x.GlobalUnlock(h);
        return readDib(@as([*]const u8, @ptrCast(p))[0..x.GlobalSize(h)], out);
    }

    /// Put a straight RGBA picture on the clipboard.
    pub fn setClipboardImage(w: *Window, rgba: []const u8, pw: u32, ph: u32) Error!void {
        if (pw == 0 or ph == 0 or pw > 32768 or ph > 32768 or rgba.len != @as(usize, pw) * ph * 4) return error.BadPicture;
        const need = DIB_HEADER + rgba.len;
        const h = x.GlobalAlloc(2, need) orelse return error.TooLarge;
        errdefer _ = x.GlobalFree(h);
        const p = x.GlobalLock(h) orelse return error.TooLarge;
        writeDib(rgba, pw, ph, @as([*]u8, @ptrCast(p))[0..need]);
        _ = x.GlobalUnlock(h);
        try w.give(x.CF_DIBV5, h);
    }

    fn pasted(w: *Window) Event {
        if (x.IsClipboardFormatAvailable(x.CF_HDROP) != 0) {
            w.openClipboard() catch return .{ .transfer_failed = .busy };
            defer _ = x.CloseClipboard();
            const h = x.GetClipboardData(x.CF_HDROP) orelse return .{ .transfer_failed = .busy };
            return .{ .paste_files = fileNames(h, w.options.transfer, &w.files) catch return .{ .transfer_failed = .too_large } };
        }
        if (x.IsClipboardFormatAvailable(x.CF_UNICODETEXT) != 0) {
            return .{ .paste = w.clipboardText(w.options.transfer) catch |e| return .{ .transfer_failed = if (e == error.TooLarge) .too_large else .busy } };
        }
        if (x.IsClipboardFormatAvailable(x.CF_DIB) != 0) {
            w.openClipboard() catch return .{ .transfer_failed = .busy };
            defer _ = x.CloseClipboard();
            const h = x.GetClipboardData(x.CF_DIBV5) orelse return .{ .transfer_failed = .unsupported };
            const p = x.GlobalLock(h) orelse return .{ .transfer_failed = .busy };
            defer _ = x.GlobalUnlock(h);
            const d = dibInfo(@as([*]const u8, @ptrCast(p))[0..x.GlobalSize(h)]) catch return .{ .transfer_failed = .unsupported };
            return .{ .paste_image = .{ .w = d.w, .h = d.h } };
        }
        return .{ .transfer_failed = .unsupported };
    }

    // ── Icon and tray ───────────────────────────────────────────────────────

    /// The window's (and tray's) icon from a straight RGBA square, 16 to 256
    /// pixels a side.
    pub fn setIcon(w: *Window, rgba: []const u8, side: u32) Error!void {
        if (side < 16 or side > 256 or rgba.len != @as(usize, side) * side * 4) return error.BadPicture;
        const bmi = w32.BITMAPINFO{ .bmiHeader = .{ .biWidth = @intCast(side), .biHeight = -@as(i32, @intCast(side)), .biBitCount = 32 } };
        var bits: ?*anyopaque = null;
        const color = w32.CreateDIBSection(null, &bmi, 0, &bits, null, 0) orelse return error.BadPicture;
        defer _ = w32.DeleteObject(@ptrCast(color));
        const out = @as([*]u8, @ptrCast(bits.?))[0..rgba.len];
        var i: usize = 0;
        while (i < out.len) : (i += 4) out[i..][0..4].* = .{ rgba[i + 2], rgba[i + 1], rgba[i], rgba[i + 3] };
        const mask = x.CreateBitmap(@intCast(side), @intCast(side), 1, 1, null) orelse return error.BadPicture;
        defer _ = w32.DeleteObject(@ptrCast(mask));
        const icon = x.CreateIconIndirect(&.{ .fIcon = 1, .xHotspot = 0, .yHotspot = 0, .hbmMask = mask, .hbmColor = color });
        if (icon == null) return error.BadPicture;
        w.takeIcons(icon, icon);
    }

    /// The same from the program's own resources, in the drawings made for
    /// the sizes that Windows wants here.
    pub fn setIconResource(w: *Window, id: u16) Error!void {
        const program = w32.GetModuleHandleW(null);
        const dpi = x.GetDpiForWindow(w.hwnd);
        const large = Numbered.LoadImageW(program, id, 1, x.GetSystemMetricsForDpi(11, dpi), x.GetSystemMetricsForDpi(12, dpi), 0) orelse return error.BadPicture;
        const small = Numbered.LoadImageW(program, id, 1, x.GetSystemMetricsForDpi(49, dpi), x.GetSystemMetricsForDpi(50, dpi), 0) orelse {
            _ = w32.DestroyIcon(@ptrCast(large));
            return error.BadPicture;
        };
        w.takeIcons(@ptrCast(small), @ptrCast(large));
    }

    /// The name is a number here, which no pointer to letters can be.
    const Numbered = struct {
        extern "user32" fn LoadImageW(?w32.HINSTANCE, usize, u32, i32, i32, u32) callconv(.c) ?*opaque {};
    };

    /// `icon` is also the tray's.
    fn takeIcons(w: *Window, icon: w32.HICON, large: w32.HICON) void {
        const old = w.icon;
        const old_large = w.icon_large;
        w.icon = icon;
        w.icon_large = large;
        _ = x.SendMessageW(w.hwnd, 0x80, 0, @bitCast(@intFromPtr(icon)));
        _ = x.SendMessageW(w.hwnd, 0x80, 1, @bitCast(@intFromPtr(large)));
        if (w.tray != null) {
            var d = w.trayData(2);
            _ = x.Shell_NotifyIconW(w32.NIM_MODIFY, &d);
        }
        if (old_large != null and old_large != old) _ = w32.DestroyIcon(old_large);
        if (old != null) _ = w32.DestroyIcon(old);
    }

    fn trayData(w: *Window, flags: u32) x.NOTIFYICONDATAW {
        const icon = if (w.icon != null) w.icon else @as(w32.HICON, @ptrCast(w32.LoadImageW(null, @ptrFromInt(32512), 1, 0, 0, w32.LR_SHARED)));
        return .{ .hWnd = w.hwnd, .uID = 1, .uFlags = flags, .uCallbackMessage = WM_TRAY, .hIcon = icon, .szTip = w.tray_tip };
    }

    /// An icon beside the clock with a menu on the right button. `menu` stays
    /// the caller's and in place; call again with another menu or tip.
    pub fn setTray(w: *Window, tip: []const u8, menu: []const MenuItem) Error!void {
        w.tray_tip = @splat(0);
        _ = try wide(tip, &w.tray_tip);
        const had = w.tray != null;
        w.tray = menu;
        var d = w.trayData(1 | 2 | 4);
        if (x.Shell_NotifyIconW(if (had) w32.NIM_MODIFY else w32.NIM_ADD, &d) == 0) {
            if (!had) w.tray = null;
            return error.TrayFailed;
        }
    }

    pub fn removeTray(w: *Window) void {
        if (w.tray == null) return;
        w.tray = null;
        var d = w.trayData(0);
        _ = x.Shell_NotifyIconW(w32.NIM_DELETE, &d);
    }

    /// A system notification from the tray icon.
    pub fn notify(w: *Window, title: []const u8, text: []const u8) Error!void {
        if (w.tray == null) return error.TrayFailed;
        var d = w.trayData(0x10);
        _ = try wide(title, &d.szInfoTitle);
        _ = try wide(text, &d.szInfo);
        if (x.Shell_NotifyIconW(w32.NIM_MODIFY, &d) == 0) return error.TrayFailed;
    }

    /// A menu of the system at the pointer; the id chosen, or null.
    pub fn popup(w: *Window, items: []const MenuItem) Error!?u16 {
        const menu = w32.CreatePopupMenu();
        if (menu == null) return error.CreateFailed;
        defer _ = w32.DestroyMenu(menu);
        for (items) |it| {
            var buf: [256]u16 = undefined;
            const flags: u32 = if (it.id == 0 and it.label.len == 0) w32.MF_SEPARATOR else (if (it.checked) @as(u32, 8) else 0) | (if (it.disabled) @as(u32, 3) else 0);
            _ = w32.AppendMenuW(menu, flags, it.id, try wide(it.label, &buf));
        }
        var pt = w32.POINT{};
        _ = w32.GetCursorPos(&pt);
        // (without this a click elsewhere would not close it)
        _ = w32.SetForegroundWindow(w.hwnd);
        const id = w32.TrackPopupMenu(menu, w32.TPM_RIGHTBUTTON | w32.TPM_BOTTOMALIGN | 0x100, pt.x, pt.y, 0, w.hwnd, null);
        _ = x.PostMessageW(w.hwnd, 0, 0, 0);
        return if (id > 0) @intCast(id) else null;
    }

    // ── File dialogs ────────────────────────────────────────────────────────
    // They run their own loop: the window's `frame` keeps it drawn.

    /// Ask for files to open; names into `out`, slices into `files`. Empty
    /// when the user cancels; `files.len` 1 allows one.
    pub fn openFiles(w: *Window, d: Dialog, out: []u8, files: [][]const u8) Error![]const []const u8 {
        return w.dialog(d, .open, out, files);
    }
    /// Ask for a folder.
    pub fn openFolder(w: *Window, d: Dialog, out: []u8) Error!?[]const u8 {
        var one: [1][]const u8 = undefined;
        const got = try w.dialog(d, .folder, out, &one);
        return if (got.len == 0) null else got[0];
    }
    /// Ask where to save; Windows asks before an existing file is replaced.
    pub fn saveFile(w: *Window, d: Dialog, out: []u8) Error!?[]const u8 {
        var one: [1][]const u8 = undefined;
        const got = try w.dialog(d, .save, out, &one);
        return if (got.len == 0) null else got[0];
    }

    const What = enum { open, folder, save };

    fn dialog(w: *Window, d: Dialog, what: What, out: []u8, files: [][]const u8) Error![]const []const u8 {
        const started = x.CoInitializeEx(null, 2) >= 0;
        defer if (started) x.CoUninitialize();
        const f = try makeDialog(d, what, files.len > 1);
        defer _ = f.v.Release(f);
        if (w.context != null) _ = x.SetTimer(w.hwnd, FRAME_TIMER, 16, null);
        defer _ = x.KillTimer(w.hwnd, FRAME_TIMER);
        const shown = f.v.Show(f, w.hwnd);
        if (shown == @as(i32, @bitCast(@as(u32, 0x800704C7)))) return files[0..0];
        if (shown < 0) return error.DialogFailed;
        if (what != .open) {
            var item: ?*x.ShellItem = null;
            if (f.v.GetResult(f, &item) < 0 or item == null) return error.DialogFailed;
            files[0] = try itemPath(item.?, out);
            return files[0..1];
        }
        var list: ?*x.ShellItemArray = null;
        if (f.v.GetResults(f, &list) < 0) return error.DialogFailed;
        const items = list orelse return error.DialogFailed;
        defer _ = items.v.Release(items);
        var n: u32 = 0;
        _ = items.v.GetCount(items, &n);
        if (n > files.len) return error.TooLarge;
        var used: usize = 0;
        for (0..n) |i| {
            var item: ?*x.ShellItem = null;
            if (items.v.GetItemAt(items, @intCast(i), &item) < 0 or item == null) return error.DialogFailed;
            files[i] = try itemPath(item.?, out[used..]);
            used += files[i].len;
        }
        return files[0..n];
    }

    // ── Messages ────────────────────────────────────────────────────────────

    fn logical(w: *const Window, lp: isize) kit.canvas.Vec2 {
        const p = pointOf(lp);
        return .{ .x = @as(f32, @floatFromInt(p.x)) / w.scale, .y = @as(f32, @floatFromInt(p.y)) / w.scale };
    }

    fn logicalFromScreen(w: *const Window, lp: isize) kit.canvas.Vec2 {
        var p = pointOf(lp);
        _ = w32.ScreenToClient(w.hwnd, &p);
        return .{ .x = @as(f32, @floatFromInt(p.x)) / w.scale, .y = @as(f32, @floatFromInt(p.y)) / w.scale };
    }

    fn moved(w: *Window, p: kit.canvas.Vec2, nc: bool) void {
        if (!w.tracking) {
            var t = x.TRACKMOUSEEVENT{ .cbSize = @sizeOf(x.TRACKMOUSEEVENT), .dwFlags = if (nc) 0x12 else 2, .hwndTrack = w.hwnd, .dwHoverTime = 0 };
            w.tracking = x.TrackMouseEvent(&t) != 0;
        }
        w.push(.{ .mouse_move = .{ .x = p.x, .y = p.y, .buttons = w.buttons, .mods = modifiers() } });
    }

    fn pressed(w: *Window, p: kit.canvas.Vec2, button: input.Button, screen: w32.POINT, time: i32) void {
        const near = @abs(screen.x - w.click_at.x) * 2 <= w32.GetSystemMetrics(36) and @abs(screen.y - w.click_at.y) * 2 <= w32.GetSystemMetrics(37);
        const soon = time -% w.click_time >= 0 and time -% w.click_time <= @as(i64, x.GetDoubleClickTime());
        w.clicks = if (near and soon and w.click_button == button and w.clicks > 0 and w.clicks < 3) w.clicks + 1 else 1;
        w.click_time = time;
        w.click_at = screen;
        w.click_button = button;
        w.buttons = w.buttons.with(button, true);
        _ = x.SetCapture(w.hwnd);
        w.push(.{ .mouse_down = .{ .x = p.x, .y = p.y, .button = button, .clicks = w.clicks, .mods = modifiers() } });
    }

    fn released(w: *Window, p: kit.canvas.Vec2, button: input.Button) void {
        // (not pressed here: the end of a drag that began elsewhere)
        const bit = @as(u8, 1) << @intCast(@intFromEnum(button));
        if (@as(u8, @bitCast(w.buttons)) & bit == 0) return;
        w.buttons = w.buttons.with(button, false);
        w.push(.{ .mouse_up = .{ .x = p.x, .y = p.y, .button = button, .clicks = w.clicks, .mods = modifiers() } });
        if (!w.buttons.any()) _ = x.ReleaseCapture();
    }

    fn key(w: *Window, wp: usize, lp: isize, down: bool) void {
        const bits: usize = @bitCast(lp);
        const k = keyOf(@truncate(wp), @truncate((bits >> 16) & 0xFF), (bits >> 24) & 1 != 0);
        const press = input.KeyPress{ .key = k, .mods = modifiers(), .repeat = down and (bits >> 30) & 1 != 0 };
        if (!down) return w.push(.{ .key_up = press });
        if (press.is(.{ .ctrl = true }, .v) or press.is(.{ .shift = true }, .insert)) {
            if (!press.repeat) w.put(.paste);
            return;
        }
        w.push(.{ .key_down = press });
    }

    fn hitTest(w: *Window, lp: isize) isize {
        var p = pointOf(lp);
        var r = x.RECT{};
        _ = x.GetWindowRect(w.hwnd, &r);
        if (w32.IsZoomed(w.hwnd) == 0) {
            const edge: i32 = @max(4, px(6 * w.scale));
            const corner = edge * 2;
            const left = p.x < r.left + edge;
            const right = p.x >= r.right - edge;
            const top = p.y < r.top + edge;
            const bottom = p.y >= r.bottom - edge;
            const near_left = p.x < r.left + corner;
            const near_right = p.x >= r.right - corner;
            const near_top = p.y < r.top + corner;
            const near_bottom = p.y >= r.bottom - corner;
            if ((top and near_left) or (left and near_top)) return w32.HTTOPLEFT;
            if ((top and near_right) or (right and near_top)) return w32.HTTOPRIGHT;
            if ((bottom and near_left) or (left and near_bottom)) return w32.HTBOTTOMLEFT;
            if ((bottom and near_right) or (right and near_bottom)) return w32.HTBOTTOMRIGHT;
            if (left) return w32.HTLEFT;
            if (right) return w32.HTRIGHT;
            if (top) return w32.HTTOP;
            if (bottom) return w32.HTBOTTOM;
        }
        const ask = w.options.hit orelse return w32.HTCLIENT;
        _ = w32.ScreenToClient(w.hwnd, &p);
        return switch (ask(w.options.ctx, @as(f32, @floatFromInt(p.x)) / w.scale, @as(f32, @floatFromInt(p.y)) / w.scale)) {
            .client => w32.HTCLIENT,
            .caption => w32.HTCAPTION,
            .maximize => w32.HTMAXBUTTON,
        };
    }

    fn redraw(w: *Window) void {
        if (w.options.frame) |f| f(w.options.ctx);
    }

    /// Null: Windows' own handling.
    fn message(w: *Window, msg: u32, wp: usize, lp: isize) ?isize {
        if (msg == taskbar_created and msg != 0) {
            // Explorer started anew and has forgotten the icon.
            if (w.tray != null) {
                var d = w.trayData(1 | 2 | 4);
                _ = x.Shell_NotifyIconW(w32.NIM_ADD, &d);
            }
            return 0;
        }
        switch (msg) {
            w32.WM_NCCALCSIZE => {
                if (wp == 0) return null;
                // The whole window is ours; maximised, what the monitor has
                // beside its bars.
                const r: *x.RECT = @ptrFromInt(@as(usize, @bitCast(lp)));
                if (w32.IsZoomed(w.hwnd) != 0) {
                    var info = w32.MONITORINFO{};
                    if (w32.GetMonitorInfoW(x.MonitorFromRect(r, w32.MONITOR_DEFAULTTONEAREST), &info) != 0) {
                        r.* = info.rcWork;
                        // A hidden taskbar needs a line to be called back by.
                        var bar = x.APPBARDATA{ .cbSize = @sizeOf(x.APPBARDATA), .hWnd = null, .uCallbackMessage = 0, .uEdge = 0, .rc = .{}, .lParam = 0 };
                        if (x.SHAppBarMessage(4, &bar) & 1 != 0) r.bottom -= 1;
                    }
                }
                return 0;
            },
            w32.WM_NCACTIVATE => return w32.DefWindowProcW(w.hwnd, msg, wp, -1),
            w32.WM_NCHITTEST => return w.hitTest(lp),
            w32.WM_GETMINMAXINFO => {
                const m: *w32.MINMAXINFO = @ptrFromInt(@as(usize, @bitCast(lp)));
                m.ptMinTrackSize = .{ .x = px(w.options.min_width * w.scale), .y = px(w.options.min_height * w.scale) };
                // On a small screen with a large scale it still fits.
                var info = w32.MONITORINFO{};
                if (w32.GetMonitorInfoW(w32.MonitorFromWindow(w.hwnd, w32.MONITOR_DEFAULTTONEAREST), &info) != 0) {
                    m.ptMinTrackSize.x = @min(m.ptMinTrackSize.x, info.rcWork.right - info.rcWork.left);
                    m.ptMinTrackSize.y = @min(m.ptMinTrackSize.y, info.rcWork.bottom - info.rcWork.top);
                }
                return 0;
            },
            w32.WM_SIZE => {
                w.minimized_(wp == x.SIZE_MINIMIZED);
                if (wp == x.SIZE_MINIMIZED) return 0;
                const max = wp == x.SIZE_MAXIMIZED;
                if (max != w.maximized or (wp == x.SIZE_MAXIMIZED and w.width == 0)) {
                    w.maximized = max;
                    w.push(.{ .maximized = max });
                }
                w.measure();
                w.push(.{ .resize = w.sizeEvent() });
                w.redraw();
                return 0;
            },
            x.WM_DPICHANGED => {
                const r: *const x.RECT = @ptrFromInt(@as(usize, @bitCast(lp)));
                w.scale = @as(f32, @floatFromInt(@max(48, wp & 0xFFFF))) / 96;
                w.push(.{ .scale = w.scale });
                _ = w32.SetWindowPos(w.hwnd, null, r.left, r.top, r.right - r.left, r.bottom - r.top, w32.SWP_NOZORDER | x.SWP_NOACTIVATE);
                w.measure();
                w.push(.{ .resize = w.sizeEvent() });
                return 0;
            },
            w32.WM_PAINT => {
                var ps: x.PAINTSTRUCT = undefined;
                _ = x.BeginPaint(w.hwnd, &ps);
                _ = x.EndPaint(w.hwnd, &ps);
                w.needs_paint = true;
                return 0;
            },
            x.WM_ERASEBKGND => return 1,
            x.WM_ENTERSIZEMOVE => {
                _ = x.SetTimer(w.hwnd, FRAME_TIMER, 16, null);
                return 0;
            },
            x.WM_EXITSIZEMOVE => {
                _ = x.KillTimer(w.hwnd, FRAME_TIMER);
                return 0;
            },
            w32.WM_TIMER => {
                if (wp == FRAME_TIMER) w.redraw() else if (wp >= TIMER_BASE) w.push(.{ .timer = @intCast(wp - TIMER_BASE) }) else return null;
                return 0;
            },
            w32.WM_CLOSE => {
                w.push(.close);
                return 0;
            },
            x.WM_ENDSESSION => {
                if (wp != 0) w.push(.close);
                return 0;
            },
            x.WM_SETFOCUS, x.WM_KILLFOCUS => {
                w.focused = msg == x.WM_SETFOCUS;
                w.high_surrogate = 0;
                w.push(.{ .focus = w.focused });
                return 0;
            },
            x.WM_SETCURSOR => {
                if (@as(usize, @bitCast(lp)) & 0xFFFF != w32.HTCLIENT) return null;
                _ = x.SetCursor(@ptrCast(cursorHandle(w.cursor)));
                return 1;
            },

            // The mouse.
            w32.WM_MOUSEMOVE => w.moved(w.logical(lp), false),
            w32.WM_LBUTTONDOWN, w32.WM_LBUTTONDBLCLK => w.pressed(w.logical(lp), .left, w.screenOf(lp), x.GetMessageTime()),
            w32.WM_LBUTTONUP => w.released(w.logical(lp), .left),
            x.WM_RBUTTONDOWN, x.WM_RBUTTONDBLCLK => w.pressed(w.logical(lp), .right, w.screenOf(lp), x.GetMessageTime()),
            w32.WM_RBUTTONUP => w.released(w.logical(lp), .right),
            x.WM_MBUTTONDOWN => w.pressed(w.logical(lp), .middle, w.screenOf(lp), x.GetMessageTime()),
            x.WM_MBUTTONUP => w.released(w.logical(lp), .middle),
            x.WM_XBUTTONDOWN => {
                w.pressed(w.logical(lp), if (wp >> 16 == 1) .back else .forward, w.screenOf(lp), x.GetMessageTime());
                return 1;
            },
            x.WM_XBUTTONUP => {
                w.released(w.logical(lp), if (wp >> 16 == 1) .back else .forward);
                return 1;
            },
            w32.WM_MOUSEWHEEL, x.WM_MOUSEHWHEEL => {
                const p = w.logicalFromScreen(lp);
                const turn = @as(f32, @floatFromInt(@as(i16, @bitCast(@as(u16, @truncate(wp >> 16)))))) / 120;
                const mods = modifiers();
                var e = input.Wheel{ .x = p.x, .y = p.y, .mods = mods };
                // Shift turns a wheel sideways.
                if (msg == x.WM_MOUSEHWHEEL) e.dx = turn else if (mods.shift) e.dx = -turn else e.dy = turn;
                w.push(.{ .wheel = e });
                return 0;
            },
            x.WM_MOUSELEAVE => {
                w.tracking = false;
                w.push(.mouse_leave);
            },
            x.WM_NCMOUSELEAVE => {
                w.tracking = false;
                w.push(.mouse_leave);
                return null;
            },
            x.WM_CAPTURECHANGED => if (w.buttons.any()) {
                w.buttons = .{};
                w.push(.mouse_cancel);
            },
            // Over the maximise button Windows sees a frame: ours again.
            x.WM_NCMOUSEMOVE => {
                if (wp != w32.HTMAXBUTTON) return null;
                w.moved(w.logicalFromScreen(lp), true);
            },
            x.WM_NCLBUTTONDOWN, x.WM_NCLBUTTONDBLCLK => {
                if (wp != w32.HTMAXBUTTON) return null;
                w.pressed(w.logicalFromScreen(lp), .left, pointOf(lp), x.GetMessageTime());
            },
            x.WM_NCLBUTTONUP => {
                if (wp != w32.HTMAXBUTTON) return null;
                w.released(w.logicalFromScreen(lp), .left);
            },
            x.WM_NCRBUTTONUP => {
                if (wp != w32.HTCAPTION) return null;
                const menu = x.GetSystemMenu(w.hwnd, 0);
                const p = pointOf(lp);
                const id = w32.TrackPopupMenu(menu, w32.TPM_RIGHTBUTTON | 0x100, p.x, p.y, 0, w.hwnd, null);
                if (id != 0) _ = x.PostMessageW(w.hwnd, x.WM_SYSCOMMAND, @intCast(id), 0);
            },

            // Keys.
            w32.WM_KEYDOWN => w.key(wp, lp, true),
            w32.WM_KEYUP => w.key(wp, lp, false),
            x.WM_SYSKEYDOWN => {
                w.key(wp, lp, true);
                // F10 would freeze the window in a menu it does not have.
                return if (wp == 0x79) 0 else null;
            },
            x.WM_SYSKEYUP => {
                w.key(wp, lp, false);
                return null;
            },
            // (Alt+Space opens the window's menu; other letters would beep)
            x.WM_SYSCHAR => return if (wp == ' ') null else 0,
            x.WM_SYSCOMMAND => return if (wp & 0xFFF0 == x.SC_KEYMENU and lp == 0) 0 else null,
            w32.WM_CHAR => w.typed(@truncate(wp)),

            // Input methods.
            x.WM_IME_SETCONTEXT => return w32.DefWindowProcW(w.hwnd, msg, wp, @bitCast(@as(usize, @bitCast(lp)) & ~@as(usize, 0x80000000))),
            x.WM_IME_STARTCOMPOSITION => w.placeIme(),
            x.WM_IME_COMPOSITION => {
                const c = x.ImmGetContext(w.hwnd) orelse return null;
                defer _ = x.ImmReleaseContext(w.hwnd, c);
                const what: usize = @bitCast(lp);
                if (what & x.GCS_RESULTSTR != 0) {
                    if (w.imeString(c, x.GCS_RESULTSTR, null)) |s| w.put(.{ .commit = .{ .at = s.at, .len = s.len } });
                }
                if (what & x.GCS_COMPSTR != 0) {
                    var cursor: u32 = @intCast(@max(0, x.ImmGetCompositionStringW(c, x.GCS_CURSORPOS, null, 0)) & 0xFFFF);
                    if (w.imeString(c, x.GCS_COMPSTR, &cursor)) |s| w.put(.{ .preedit = .{ .at = s.at, .len = s.len, .cursor = cursor } });
                }
                w.placeIme();
            },
            x.WM_IME_ENDCOMPOSITION => w.put(.{ .preedit = .{ .at = 0, .len = 0, .cursor = 0 } }),
            x.WM_IME_CHAR => return 0,

            x.WM_DROPFILES => {
                const h: x.HANDLE = @ptrFromInt(wp);
                var p = w32.POINT{};
                _ = x.DragQueryPoint(h, &p);
                w.put(.{ .drop = .{ .handle = h, .px = @as(f32, @floatFromInt(p.x)) / w.scale, .py = @as(f32, @floatFromInt(p.y)) / w.scale } });
            },
            WM_TRAY => switch (@as(u32, @truncate(@as(usize, @bitCast(lp))))) {
                // (0x405: the notification was clicked)
                w32.WM_LBUTTONUP, 0x0405 => w.push(.tray),
                w32.WM_RBUTTONUP => if (w.tray) |menu| {
                    if (w.popup(menu) catch null) |id| w.push(.{ .menu = id });
                },
                else => {},
            },
            // A line of the tray's menu, asked for by a message: `popup` gives
            // its own answer back and sends none.
            w32.WM_COMMAND => {
                if (lp != 0) return null;
                const id: u16 = @truncate(wp);
                for (w.tray orelse return null) |m| if (id != 0 and m.id == id and !m.disabled) {
                    w.push(.{ .menu = id });
                    return 0;
                };
                return null;
            },
            WM_WAKE => {
                w.waking.store(0, .release);
                w.push(.wake);
            },
            else => return null,
        }
        return 0;
    }

    fn minimized_(w: *Window, on: bool) void {
        if (w.minimized == on) return;
        w.minimized = on;
        w.push(.{ .minimized = on });
    }

    fn screenOf(w: *const Window, lp: isize) w32.POINT {
        var p = pointOf(lp);
        _ = x.ClientToScreen(w.hwnd, &p);
        return p;
    }

    fn typed(w: *Window, unit: u16) void {
        if (unit >= 0xD800 and unit < 0xDC00) {
            w.high_surrogate = unit;
            return;
        }
        var cp: u21 = unit;
        if (unit >= 0xDC00 and unit < 0xE000) {
            if (w.high_surrogate == 0) return;
            cp = 0x10000 + (@as(u21, w.high_surrogate - 0xD800) << 10) + (unit - 0xDC00);
        }
        w.high_surrogate = 0;
        // (Enter, Backspace, Ctrl+letter are keys)
        if (cp < 0x20 or cp == 0x7F) return;
        w.put(.{ .char = cp });
    }
};

/// Handle the messages of this thread's windows. Waits up to `timeout_ms` for
/// the first (0: does not wait), then sends every window a `tick`.
pub fn pump(timeout_ms: u32) void {
    if (on_mac) return mac.pump(timeout_ms);
    var it = windows;
    while (it) |w| : (it = w.link) {
        if (w.count == 0) w.ime_n = 0;
        // (events are waiting: no time to sleep)
        if (w.count > 0) break;
    }
    if (it == null and timeout_ms > 0) _ = x.MsgWaitForMultipleObjectsEx(0, null, timeout_ms, 0x04FF, 4);
    var msg = w32.MSG{};
    while (w32.PeekMessageW(&msg, null, 0, 0, w32.PM_REMOVE) != 0) {
        _ = w32.TranslateMessage(&msg);
        _ = w32.DispatchMessageW(&msg);
    }
    it = windows;
    while (it) |w| : (it = w.link) w.push(.{ .tick = now() });
}

/// Milliseconds since the computer started; what `tick` carries.
pub fn now() u64 {
    if (on_mac) return mac.now();
    return x.GetTickCount64();
}

fn procedure(hwnd: w32.HWND, msg: u32, wp: usize, lp: w32.LPARAM) callconv(.c) w32.LRESULT {
    if (msg == x.WM_NCCREATE) {
        const c: *const x.CREATESTRUCTW = @ptrFromInt(@as(usize, @bitCast(lp)));
        const w: *Window = @ptrCast(@alignCast(c.lpCreateParams.?));
        w.hwnd = hwnd;
        _ = x.SetWindowLongPtrW(hwnd, x.GWLP_USERDATA, @bitCast(@intFromPtr(w)));
        return w32.DefWindowProcW(hwnd, msg, wp, lp);
    }
    if (msg == x.WM_NCDESTROY) _ = x.SetWindowLongPtrW(hwnd, x.GWLP_USERDATA, 0);
    const p: usize = @bitCast(x.GetWindowLongPtrW(hwnd, x.GWLP_USERDATA));
    if (p != 0) {
        const w: *Window = @ptrFromInt(p);
        if (w.message(msg, wp, lp)) |r| return r;
    }
    return w32.DefWindowProcW(hwnd, msg, wp, lp);
}

// ── Pieces ──────────────────────────────────────────────────────────────────

fn px(v: f32) i32 {
    return @intFromFloat(@round(std.math.clamp(v, -1e6, 1e6)));
}

fn pointOf(lp: isize) w32.POINT {
    const v: usize = @bitCast(lp);
    return .{ .x = @as(i16, @bitCast(@as(u16, @truncate(v)))), .y = @as(i16, @bitCast(@as(u16, @truncate(v >> 16)))) };
}

/// Enough of the window's top on a monitor to take hold of.
fn visibleOnScreen(r: x.RECT) bool {
    const top = x.RECT{ .left = r.left + 40, .top = r.top + 8, .right = r.right - 40, .bottom = r.top + 40 };
    return x.MonitorFromRect(&top, 0) != null;
}

fn modifiers() input.Mods {
    const down = struct {
        fn f(vk: i32) bool {
            return w32.GetKeyState(vk) < 0;
        }
    }.f;
    const altgr = down(0xA5) and down(0xA2);
    return .{
        .ctrl = down(0x11) and !(altgr and !down(0xA3)),
        .shift = down(0x10),
        .alt = down(0x12) and !(altgr and !down(0xA4)),
        .super = down(0x5B) or down(0x5C),
        .altgr = altgr,
    };
}

fn cursorHandle(c: Cursor) w32.HCURSOR {
    const id: usize = switch (c) {
        .arrow => 32512,
        .text => 32513,
        .busy => 32514,
        .cross => 32515,
        .resize_nwse => 32642,
        .resize_nesw => 32643,
        .resize_h => 32644,
        .resize_v => 32645,
        .move => 32646,
        .forbidden => 32648,
        .hand => 32649,
        .wait => 32650,
        .none => return null,
    };
    // A number in the place of a name (MAKEINTRESOURCE). It is no address:
    // the odd ones, such as the hand's, can not be a pointer to UTF-16.
    const by_number = struct {
        extern "user32" fn LoadCursorW(?w32.HINSTANCE, usize) callconv(.c) w32.HCURSOR;
    };
    return by_number.LoadCursorW(null, id);
}

fn keyOf(vk: u8, scan: u8, extended: bool) input.Key {
    if (vk >= 'A' and vk <= 'Z') return @enumFromInt(@intFromEnum(input.Key.a) + vk - 'A');
    if (vk >= '0' and vk <= '9') return @enumFromInt(@intFromEnum(input.Key.@"0") + vk - '0');
    if (vk >= 0x60 and vk <= 0x69) return @enumFromInt(@intFromEnum(input.Key.@"0") + vk - 0x60);
    if (vk >= 0x70 and vk <= 0x7B) return @enumFromInt(@intFromEnum(input.Key.f1) + vk - 0x70);
    return switch (vk) {
        0x08 => .backspace,
        0x09 => .tab,
        0x0D => if (extended) .pad_enter else .enter,
        0x10, 0xA0, 0xA1 => .shift,
        0x11, 0xA2, 0xA3 => .control,
        0x12, 0xA4, 0xA5 => .alt,
        0x13 => .pause,
        0x14 => .caps_lock,
        0x1B => .escape,
        0x20 => .space,
        0x21 => .page_up,
        0x22 => .page_down,
        0x23 => .end,
        0x24 => .home,
        0x25 => .left,
        0x26 => .up,
        0x27 => .right,
        0x28 => .down,
        0x2C => .print_screen,
        0x2D => .insert,
        0x2E => .delete,
        0x5B, 0x5C => .super,
        0x5D => .menu,
        0x6A => .pad_multiply,
        0x6B => .pad_add,
        0x6D => .pad_subtract,
        0x6E => .period,
        0x6F => .pad_divide,
        // (0xE5: an input method took the key)
        0xE5 => .unknown,
        // Punctuation by position.
        else => switch (scan) {
            0x0C => .minus,
            0x0D => .equal,
            0x1A => .left_bracket,
            0x1B => .right_bracket,
            0x27 => .semicolon,
            0x28 => .apostrophe,
            0x29 => .grave,
            0x2B, 0x56 => .backslash,
            0x33 => .comma,
            0x34 => .period,
            0x35 => .slash,
            else => .unknown,
        },
    };
}

/// UTF-8 to a zero-terminated Windows string.
fn wide(s: []const u8, buf: []u16) Error!w32.LPCWSTR {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const d = kit.unicode.decode(s, i);
        i += d.len;
        if (d.cp == 0) continue;
        if (n + 3 > buf.len) return error.TextTooLong;
        n += encode16(d.cp, buf[n..][0..2]);
    }
    if (n >= buf.len) return error.TextTooLong;
    buf[n] = 0;
    return @ptrCast(buf.ptr);
}

fn encode16(cp: u32, out: *[2]u16) usize {
    if (cp < 0x10000) {
        out[0] = @intCast(cp);
        return 1;
    }
    out[0] = @intCast(0xD800 + ((cp - 0x10000) >> 10));
    out[1] = @intCast(0xDC00 + ((cp - 0x10000) & 0x3FF));
    return 2;
}

/// Windows text as UTF-8; halves of pairs become U+FFFD.
fn narrow(s: []const u16, out: []u8) Error![]u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const cp = decode16(s, &i);
        var b: [4]u8 = undefined;
        const len = kit.unicode.encode(cp, &b);
        if (n + len > out.len) return error.TooLarge;
        @memcpy(out[n..][0..len], b[0..len]);
        n += len;
    }
    return out[0..n];
}

fn narrowLen(s: []const u16) usize {
    var n: usize = 0;
    var i: usize = 0;
    var b: [4]u8 = undefined;
    while (i < s.len) n += kit.unicode.encode(decode16(s, &i), &b);
    return n;
}

fn decode16(s: []const u16, i: *usize) u32 {
    const a = s[i.*];
    i.* += 1;
    if (a < 0xD800 or a >= 0xE000) return a;
    if (a < 0xDC00 and i.* < s.len and s[i.*] >= 0xDC00 and s[i.*] < 0xE000) {
        const b = s[i.*];
        i.* += 1;
        return 0x10000 + (@as(u32, a - 0xD800) << 10) + (b - 0xDC00);
    }
    return 0xFFFD;
}

/// "\r\n" and "\r" to "\n", in place.
fn unixLines(s: []u8) []u8 {
    var n: usize = 0;
    for (s, 0..) |c, i| {
        if (c == '\r') {
            if (i + 1 < s.len and s[i + 1] == '\n') continue;
            s[n] = '\n';
        } else s[n] = c;
        n += 1;
    }
    return s[0..n];
}

fn fileNames(h: x.HANDLE, out: []u8, files: *[MAX_FILES][]const u8) Error![]const []const u8 {
    const n = x.DragQueryFileW(h, 0xFFFFFFFF, null, 0);
    if (n > files.len) return error.TooLarge;
    var used: usize = 0;
    for (files[0..n], 0..) |*f, i| {
        var name: [4096]u16 = undefined;
        if (x.DragQueryFileW(h, @intCast(i), null, 0) >= name.len) return error.TooLarge;
        const len = x.DragQueryFileW(h, @intCast(i), &name, name.len);
        f.* = try narrow(name[0..len], out[used..]);
        used += f.len;
    }
    return files[0..n];
}

fn makeDialog(d: Dialog, what: Window.What, many: bool) Error!*x.FileDialog {
    var made: ?*x.FileDialog = null;
    const save = what == .save;
    if (x.CoCreateInstance(if (save) &x.CLSID_FileSaveDialog else &x.CLSID_FileOpenDialog, null, 1, if (save) &x.IID_IFileSaveDialog else &x.IID_IFileOpenDialog, &made) < 0) return error.DialogFailed;
    const f = made orelse return error.DialogFailed;
    errdefer _ = f.v.Release(f);
    var options: u32 = 0;
    if (f.v.GetOptions(f, &options) < 0) return error.DialogFailed;
    // Files only, and leave the working directory alone.
    options |= 0x40 | 0x8;
    if (what == .folder) options |= 0x20;
    if (many) options |= 0x200;
    if (f.v.SetOptions(f, options) < 0) return error.DialogFailed;
    var buf: [2048]u16 = undefined;
    if (d.title.len > 0 and f.v.SetTitle(f, try wide(d.title, &buf)) < 0) return error.DialogFailed;
    if (d.name.len > 0 and f.v.SetFileName(f, try wide(d.name, &buf)) < 0) return error.DialogFailed;
    if (d.filters.len > 0 and what != .folder) {
        var specs: [16]x.FILTERSPEC = undefined;
        if (d.filters.len > specs.len) return error.TextTooLong;
        var n: usize = 0;
        for (d.filters, specs[0..d.filters.len]) |filter, *spec| {
            spec.name = try wide(filter.name, buf[n..]);
            n += std.mem.len(spec.name) + 1;
            spec.spec = try wide(filter.patterns, buf[n..]);
            n += std.mem.len(spec.spec) + 1;
        }
        if (f.v.SetFileTypes(f, @intCast(d.filters.len), &specs) < 0) return error.DialogFailed;
    }
    if (d.extension.len > 0 and f.v.SetDefaultExtension(f, try wide(d.extension, &buf)) < 0) return error.DialogFailed;
    return f;
}

fn itemPath(item: *x.ShellItem, out: []u8) Error![]const u8 {
    defer _ = item.v.Release(item);
    var name: ?[*:0]u16 = null;
    if (item.v.GetDisplayName(item, 0x80058000, &name) < 0) return error.DialogFailed;
    const p = name orelse return error.DialogFailed;
    defer x.CoTaskMemFree(p);
    return narrow(std.mem.span(p), out);
}

// ── Pictures on the clipboard: device-independent bitmaps ───────────────────

const Dib = struct { w: u32, h: u32, top_down: bool, bits: u16, masks: [4]u32, at: usize, stride: usize, palette: usize, colors: usize };

fn dibInfo(b: []const u8) Error!Dib {
    if (b.len < 40) return error.Unsupported;
    const u32At = struct {
        fn f(s: []const u8, i: usize) u32 {
            return std.mem.readInt(u32, s[i..][0..4], .little);
        }
    }.f;
    const header = u32At(b, 0);
    if (header < 40 or header > 1024 or header > b.len) return error.Unsupported;
    const iw: i32 = @bitCast(u32At(b, 4));
    const ih: i32 = @bitCast(u32At(b, 8));
    if (iw <= 0 or iw > 32768 or ih == 0 or ih > 32768 or ih < -32768) return error.Unsupported;
    const bits = std.mem.readInt(u16, b[14..16], .little);
    const compression = u32At(b, 16);
    var d = Dib{ .w = @intCast(iw), .h = @abs(ih), .top_down = ih < 0, .bits = bits, .masks = .{ 0xFF0000, 0xFF00, 0xFF, 0 }, .at = header, .stride = 0, .palette = header, .colors = 0 };
    switch (bits) {
        8 => {
            d.colors = u32At(b, 32);
            if (d.colors == 0) d.colors = 256;
            if (d.colors > 256 or compression != 0) return error.Unsupported;
            d.at += d.colors * 4;
        },
        24 => if (compression != 0) return error.Unsupported,
        16, 32 => {
            if (bits == 16) d.masks = .{ 0x7C00, 0x3E0, 0x1F, 0 };
            if (compression == 3) {
                if (b.len < 52) return error.Unsupported;
                for (d.masks[0..3], 0..) |*m, i| m.* = u32At(b, 40 + 4 * i);
                if (header >= 56 and b.len >= 56) d.masks[3] = u32At(b, 52);
                if (header == 40) d.at += 12;
            } else if (compression != 0) return error.Unsupported;
        },
        else => return error.Unsupported,
    }
    d.stride = (@as(usize, d.w) * bits + 31) / 32 * 4;
    if (d.at + d.stride * d.h > b.len) {
        // (some programs count the masks after a long header, some do not)
        return error.Unsupported;
    }
    return d;
}

fn channel(v: u32, mask: u32) u8 {
    if (mask == 0) return 0;
    const low: u5 = @intCast(@ctz(mask));
    const top = mask >> low;
    return @intCast((@as(u64, (v & mask) >> low) * 255 + top / 2) / top);
}

pub fn readDib(b: []const u8, out: []u8) Error!Picture {
    const d = try dibInfo(b);
    const need = @as(usize, d.w) * d.h * 4;
    if (out.len < need) return error.TooLarge;
    var any_alpha = false;
    for (0..d.h) |y| {
        const row = b[d.at + d.stride * (if (d.top_down) y else d.h - 1 - y) ..][0..d.stride];
        for (0..d.w) |i| {
            const o = out[(y * d.w + i) * 4 ..][0..4];
            switch (d.bits) {
                8 => {
                    const k = row[i];
                    if (k >= d.colors) {
                        o.* = .{ 0, 0, 0, 255 };
                        continue;
                    }
                    const c = b[d.palette + 4 * @as(usize, k) ..][0..4];
                    o.* = .{ c[2], c[1], c[0], 255 };
                },
                24 => o.* = .{ row[i * 3 + 2], row[i * 3 + 1], row[i * 3], 255 },
                else => {
                    const v: u32 = if (d.bits == 16) std.mem.readInt(u16, row[i * 2 ..][0..2], .little) else std.mem.readInt(u32, row[i * 4 ..][0..4], .little);
                    for (o[0..3], d.masks[0..3]) |*ch, m| ch.* = channel(v, m);
                    // 32-bit pictures without an alpha mask often have alpha
                    // all the same; then it is used if it is not all zero.
                    const m = if (d.masks[3] != 0) d.masks[3] else if (d.bits == 32) ~(d.masks[0] | d.masks[1] | d.masks[2]) else 0;
                    o[3] = if (m == 0) 255 else channel(v, m);
                    any_alpha = any_alpha or o[3] != 0;
                },
            }
        }
    }
    if (d.bits >= 16 and d.bits != 24 and !any_alpha) {
        var i: usize = 3;
        while (i < need) : (i += 4) out[i] = 255;
    }
    return .{ .w = d.w, .h = d.h, .rgba = out[0..need] };
}

/// BITMAPV5HEADER.
const DIB_HEADER = 124;

fn writeDib(rgba: []const u8, w: u32, h: u32, out: []u8) void {
    @memset(out[0..DIB_HEADER], 0);
    const fields = [_][2]u32{
        .{ 0, DIB_HEADER },    .{ 4, w },             .{ 8, h },
        .{ 12, 1 | (32 << 16) }, .{ 16, 3 },            .{ 20, @intCast(rgba.len) },
        .{ 40, 0xFF0000 },     .{ 44, 0xFF00 },       .{ 48, 0xFF },
        .{ 52, 0xFF000000 },   .{ 56, 0x7352_4742 },  .{ 108, 4 },
    };
    for (fields) |f| std.mem.writeInt(u32, out[f[0]..][0..4], f[1], .little);
    for (0..h) |y| {
        const src = rgba[y * w * 4 ..][0 .. w * 4];
        const dst = out[DIB_HEADER + (h - 1 - y) * w * 4 ..][0 .. w * 4];
        var i: usize = 0;
        while (i < src.len) : (i += 4) dst[i..][0..4].* = .{ src[i + 2], src[i + 1], src[i], src[i + 3] };
    }
}

// ── Tests ───────────────────────────────────────────────────────────────────
// The window tests open real windows, behind all others and never active,
// and send them messages themselves.

const testing = std.testing;

const T = struct {
    var w: Window = undefined;
    var second: Window = undefined;
    var transfer: [4096]u8 = undefined;
    var frames: usize = 0;

    fn hit(_: ?*anyopaque, _: f32, py: f32) Area {
        return if (py < 40) .caption else if (py < 60) .maximize else .client;
    }
    fn frame(_: ?*anyopaque) void {
        frames += 1;
    }
    fn open(w_: *Window) !void {
        try w_.open(.{
            .class_name = w32.L("ZpmAppWindowTest"),
            .title = "test \u{5E9}",
            .width = 600,
            .height = 400,
            .behind = true,
            .no_activate = true,
            .transfer = &transfer,
            .hit = hit,
            .frame = frame,
        });
    }
    fn send(msg: u32, wp: usize, px_: i32, py_: i32) isize {
        const lp = @as(usize, @as(u16, @bitCast(@as(i16, @intCast(px_))))) | (@as(usize, @as(u16, @bitCast(@as(i16, @intCast(py_))))) << 16);
        return x.SendMessageW(w.hwnd, msg, wp, @bitCast(lp));
    }
    fn drain() void {
        while (w.next()) |_| {}
    }
    /// The next event that is not a tick, a move or a paint.
    fn event() ?Event {
        while (w.next()) |e| switch (e) {
            .tick, .mouse_leave, .mouse_move => {},
            else => return e,
        };
        return null;
    }
};

test "placement text" {
    var buf: [64]u8 = undefined;
    const p = Placement{ .x = -1200, .y = 40, .w = 1100, .h = 720, .maximized = true };
    try testing.expectEqual(p, Placement.parse(try p.format(&buf)).?);
    for ([_][]const u8{ "", "1 2 3", "1 2 300 400 big", "1 2 3 4 max", "1 2 300 400 max 5", "a 2 300 400 max" }) |s| try testing.expectEqual(@as(?Placement, null), Placement.parse(s));
}

test "UTF-16 and line ends" {
    var u: [64]u16 = undefined;
    const p = try wide("a\u{5E9}\u{1F600}", &u);
    var b: [64]u8 = undefined;
    try testing.expectEqualStrings("a\u{5E9}\u{1F600}", try narrow(std.mem.span(p), &b));
    try testing.expectEqualStrings("\u{FFFD}x", try narrow(&.{ 0xD83D, 'x' }, &b));
    try testing.expectError(error.TooLarge, narrow(&.{ 'a', 'b' }, b[0..1]));
    try testing.expectError(error.TextTooLong, wide("abcdef", u[0..4]));
    @memcpy(b[0..9], "a\r\nb\rc\n\r\r");
    try testing.expectEqualStrings("a\nb\nc\n\n\n", unixLines(b[0..9]));
}

test "clipboard pictures: written and read back, and other forms" {
    const rgba = [_]u8{ 255, 0, 0, 255, 0, 255, 0, 128, 0, 0, 255, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 };
    var dib: [DIB_HEADER + rgba.len]u8 = undefined;
    writeDib(&rgba, 3, 2, &dib);
    var out: [256]u8 = undefined;
    const p = try readDib(&dib, &out);
    try testing.expectEqual(@as(u32, 3), p.w);
    try testing.expectEqualSlices(u8, &rgba, p.rgba);
    try testing.expectError(error.TooLarge, readDib(&dib, out[0..10]));
    for (0..dib.len) |n| {
        if (readDib(dib[0..n], &out)) |_| return error.TestUnexpectedResult else |_| {}
    }
    // 24 bits, rows padded, bottom up.
    var b24: [40 + 16]u8 = @splat(0);
    b24[0] = 40;
    b24[4] = 1;
    b24[8] = 2;
    b24[12] = 1;
    b24[14] = 24;
    b24[40..43].* = .{ 1, 2, 3 };
    b24[44..47].* = .{ 4, 5, 6 };
    try testing.expectEqualSlices(u8, &.{ 6, 5, 4, 255, 3, 2, 1, 255 }, (try readDib(b24[0..48], &out)).rgba);
    // 32 bits whose fourth byte is unused: opaque.
    var b32: [44]u8 = @splat(0);
    b32[0] = 40;
    b32[4] = 1;
    b32[8] = 1;
    b32[12] = 1;
    b32[14] = 32;
    b32[40..43].* = .{ 1, 2, 3 };
    try testing.expectEqualSlices(u8, &.{ 3, 2, 1, 255 }, (try readDib(&b32, &out)).rgba);
    var rng = std.Random.DefaultPrng.init(3);
    for (0..5000) |_| {
        var d = dib;
        for (0..4) |_| d[rng.random().uintLessThan(usize, 60)] = rng.random().int(u8);
        _ = readDib(&d, &out) catch continue;
    }
}

test "a window: size, resize edges, areas, minimum size, placement" {
    try T.open(&T.w);
    defer T.w.close();
    const w = &T.w;
    const s = w.size();
    try testing.expectApproxEqAbs(@as(f32, 600), s.x, 1);
    try testing.expectApproxEqAbs(@as(f32, 400), s.y, 1);
    try testing.expect(w.next().? == .resize);
    // No frame: inside and window are the same size.
    var r = x.RECT{};
    _ = x.GetWindowRect(w.hwnd, &r);
    try testing.expectEqual(@as(i32, @intCast(w.width)), r.right - r.left);
    try testing.expectEqual(@as(isize, w32.HTTOPLEFT), T.send(w32.WM_NCHITTEST, 0, r.left + 1, r.top + 1));
    try testing.expectEqual(@as(isize, w32.HTRIGHT), T.send(w32.WM_NCHITTEST, 0, r.right - 1, r.top + 200));
    try testing.expectEqual(@as(isize, w32.HTBOTTOM), T.send(w32.WM_NCHITTEST, 0, r.left + 200, r.bottom - 1));
    const at = struct {
        fn f(win: *Window, rect: x.RECT, y: f32) i32 {
            return rect.top + px(y * win.scale);
        }
    }.f;
    try testing.expectEqual(@as(isize, w32.HTCAPTION), T.send(w32.WM_NCHITTEST, 0, r.left + 200, at(w, r, 20)));
    try testing.expectEqual(@as(isize, w32.HTMAXBUTTON), T.send(w32.WM_NCHITTEST, 0, r.left + 200, at(w, r, 50)));
    try testing.expectEqual(@as(isize, w32.HTCLIENT), T.send(w32.WM_NCHITTEST, 0, r.left + 200, at(w, r, 100)));
    // Smaller than allowed is not possible.
    T.drain();
    _ = w32.SetWindowPos(w.hwnd, null, 0, 0, 50, 50, w32.SWP_NOMOVE | w32.SWP_NOZORDER | x.SWP_NOACTIVATE);
    try testing.expectApproxEqAbs(@as(f32, 480), w.size().x, 1);
    try testing.expect(T.event().? == .resize);
    try testing.expect(T.frames > 0);
    // Reopened where it was.
    const p = w.placement();
    try testing.expectEqual(@as(i32, @intCast(w.width)), p.w);
    try T.second.open(.{ .class_name = w32.L("ZpmAppWindowTest"), .title = "2", .behind = true, .no_activate = true, .transfer = &T.transfer, .placement = p });
    defer T.second.close();
    try testing.expectEqual(p, T.second.placement());
    // Off every screen: placed anew.
    T.second.place(.{ .x = 90_000, .y = 0, .w = 500, .h = 500 });
    try testing.expect(T.second.placement().x < 80_000);
    try testing.expect(w32.GetSystemMetrics(0) > 0);
    // It never took the keyboard.
    try testing.expect(!w.focused and !T.second.focused);
}

test "Windows has every shape of the pointer" {
    for (std.enums.values(Cursor)) |c| try std.testing.expect((cursorHandle(c) != null) == (c != .none));
}

test "a letter is the one that is typed, wherever its key lies" {
    // Windows names the letter in the number of the key; the place comes
    // apart. On a Dvorak keyboard B is where N is on others.
    try testing.expectEqual(input.Key.b, keyOf('B', 0x30, false));
    try testing.expectEqual(input.Key.b, keyOf('B', 0x31, false));
    try testing.expectEqual(input.Key.n, keyOf('N', 0x26, false));
}
test "messages become events" {
    try T.open(&T.w);
    defer T.w.close();
    const w = &T.w;
    pump(0);
    T.drain();
    // The mouse: a double click, dragging, the wheel.
    const m = px(100 * w.scale);
    for (0..2) |i| {
        _ = T.send(w32.WM_LBUTTONDOWN, 1, m, m);
        const d = T.event().?.mouse_down;
        try testing.expectApproxEqAbs(@as(f32, 100), d.x, 0.6);
        try testing.expectEqual(@as(u8, @intCast(i + 1)), d.clicks);
        _ = T.send(w32.WM_LBUTTONUP, 0, m, m);
        try testing.expect(T.event().? == .mouse_up);
    }
    _ = T.send(x.WM_RBUTTONDOWN, 2, m, m);
    try testing.expectEqual(@as(u8, 1), T.event().?.mouse_down.clicks);
    _ = T.send(x.WM_CAPTURECHANGED, 0, 0, 0);
    try testing.expect(T.event().? == .mouse_cancel);
    _ = T.send(w32.WM_RBUTTONUP, 0, m, m);
    var p = w32.POINT{ .x = m, .y = m };
    _ = x.ClientToScreen(w.hwnd, &p);
    _ = T.send(w32.WM_MOUSEWHEEL, @as(usize, @as(u16, @bitCast(@as(i16, -60)))) << 16, p.x, p.y);
    const wheel = T.event().?.wheel;
    try testing.expectApproxEqAbs(@as(f32, 100), wheel.x, 0.6);
    try testing.expectApproxEqAbs(@as(f32, -0.5), wheel.dy + wheel.dx, 0.001);
    // Moves in a row: the newest.
    for (0..700) |i| _ = T.send(w32.WM_MOUSEMOVE, 0, @intCast(i), 5);
    try testing.expectEqual(@as(u32, 0), w.lost);
    var last: f32 = -1;
    while (w.next()) |e| if (e == .mouse_move) {
        last = e.mouse_move.x;
    };
    try testing.expectApproxEqAbs(699 / w.scale, last, 0.01);

    // The tray's menu by message: only what is in it and can be chosen.
    w.tray = &.{ .{ .id = 1, .label = "Open" }, .{}, .{ .id = 2, .label = "Not now", .disabled = true } };
    for ([_]usize{ 2, 0, 7, 1 }) |id| _ = x.SendMessageW(w.hwnd, w32.WM_COMMAND, id, 0);
    try testing.expectEqual(@as(u16, 1), T.event().?.menu);
    w.tray = null;

    // Keys and text; a pair of halves is one character.
    _ = x.SendMessageW(w.hwnd, w32.WM_KEYDOWN, 'P', 0x0019_0001);
    try testing.expectEqual(input.Key.p, T.event().?.key_down.key);
    _ = x.SendMessageW(w.hwnd, w32.WM_KEYDOWN, 0x0D, 0x411C_0001);
    const enter = T.event().?.key_down;
    try testing.expect(enter.key == .pad_enter and enter.repeat);
    _ = x.SendMessageW(w.hwnd, w32.WM_KEYUP, 0xBD, 0x000C_0001);
    try testing.expectEqual(input.Key.minus, T.event().?.key_up.key);
    for ([_]u16{ 'h', 0x5E9, 0xD83D, 0xDE00, 8, 13 }) |u| _ = x.SendMessageW(w.hwnd, w32.WM_CHAR, u, 1);
    try testing.expectEqualStrings("h\u{5E9}\u{1F600}", T.event().?.text);
    try testing.expectEqual(@as(?Event, null), T.event());

    // Another DPI: a scale, then the new size.
    var r = x.RECT{};
    _ = x.GetWindowRect(w.hwnd, &r);
    _ = x.SendMessageW(w.hwnd, x.WM_DPICHANGED, 144 | (144 << 16), @bitCast(@intFromPtr(&r)));
    try testing.expectApproxEqAbs(@as(f32, 1.5), T.event().?.scale, 0.001);

    // Closing asks; timers; waking from another thread.
    T.drain();
    _ = x.SendMessageW(w.hwnd, w32.WM_CLOSE, 0, 0);
    try testing.expect(T.event().? == .close);
    const t = try std.Thread.spawn(.{}, Window.wake, .{w});
    const start = now();
    while (now() - start < 2000) {
        pump(2000);
        const e = T.event() orelse continue;
        if (e == .wake) break;
    } else return error.TestUnexpectedResult;
    t.join();
    try testing.expect(now() - start < 1500);
    w.setTimer(7, 10);
    var got = false;
    while (now() - start < 4000 and !got) {
        pump(100);
        while (w.next()) |e| if (e == .timer) {
            try testing.expectEqual(@as(u32, 7), e.timer);
            got = true;
        };
    }
    try testing.expect(got);
    w.stopTimer(7);
    // More than fits: counted.
    T.drain();
    for (0..EVENTS + 5) |_| w.push(.close);
    try testing.expectEqual(@as(u32, 5), w.lost);
}

test "dropped files arrive with their names" {
    try T.open(&T.w);
    defer T.w.close();
    pump(0);
    T.drain();
    // What Explorer would send: DROPFILES, then names.
    const names = [_]u16{ 'C', ':', '\\', 'a', '.', 't', 'x', 't', 0, 'D', ':', '\\', 0x5E9, 0, 0 };
    const h = x.GlobalAlloc(0x42, 20 + names.len * 2).?;
    const b = @as([*]u8, @ptrCast(x.GlobalLock(h).?));
    std.mem.writeInt(u32, b[0..4], 20, .little);
    std.mem.writeInt(u32, b[4..8], @intCast(px(30 * T.w.scale)), .little);
    std.mem.writeInt(u32, b[8..12], @intCast(px(40 * T.w.scale)), .little);
    std.mem.writeInt(u32, b[16..20], 1, .little);
    @memcpy(b[20..][0 .. names.len * 2], std.mem.sliceAsBytes(&names));
    _ = x.GlobalUnlock(h);
    _ = x.SendMessageW(T.w.hwnd, x.WM_DROPFILES, @intFromPtr(h), 0);
    const d = T.event().?.drop;
    try testing.expectEqual(@as(usize, 2), d.files.len);
    try testing.expectEqualStrings("C:\\a.txt", d.files[0]);
    try testing.expectEqualStrings("D:\\\u{5E9}", d.files[1]);
    try testing.expectApproxEqAbs(@as(f32, 40), d.y, 0.6);
}

test "file dialogs are made with every setting (not shown)" {
    try testing.expect(x.CoInitializeEx(null, 2) >= 0);
    defer x.CoUninitialize();
    const d = Dialog{ .title = "Choose", .filters = &.{ .{ .name = "Pictures", .patterns = "*.png;*.jpg" }, .{ .name = "All", .patterns = "*.*" } }, .name = "a.png", .extension = "png" };
    for ([_]Window.What{ .open, .folder, .save }) |what| {
        const f = try makeDialog(d, what, what == .open);
        try testing.expectEqual(@as(u32, 0), f.v.Release(f));
    }
}

test "an icon from pixels" {
    try T.open(&T.w);
    defer T.w.close();
    const rgba: [32 * 32 * 4]u8 = @splat(200);
    try T.w.setIcon(&rgba, 32);
    try T.w.setIcon(&rgba, 32);
    try testing.expectError(error.BadPicture, T.w.setIcon(&rgba, 33));
    try testing.expectEqual(@as(usize, 976), @sizeOf(x.NOTIFYICONDATAW));
}
