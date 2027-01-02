//! app_window.sig on macOS: the same windows and events through AppKit. The
//! system draws the three round buttons at the top left (`BUTTONS`) and the
//! shadow, everything else is the program's, in the window's OpenGL context.
//!
//! Command arrives as `ctrl` and Control as `super`, so a program's shortcuts
//! are where a Mac user looks for them. Option with a letter types a
//! character (`altgr`); with the arrows it moves by words, as Ctrl does
//! elsewhere, and Command with them goes to the line's ends.
//!
//! All of it belongs to the main thread, except `wake`.

const std = @import("std");
const kit = @import("ui_kit");
const objc = @import("objc");
const common = @import("app_window.sig");

const input = kit.input;
const Event = input.Event;
const Rect = kit.canvas.Rect;
const Id = objc.Id;
const Sel = objc.Sel;
const send = objc.send;
const class = objc.class;

const Error = common.Error;
const Options = common.Options;
const Placement = common.Placement;
const Cursor = common.Cursor;
const MenuItem = common.MenuItem;
const Dialog = common.Dialog;
const Picture = common.Picture;
const MAX_FILES = common.MAX_FILES;

/// The system's buttons, in logical pixels from the window's top left; keep
/// it free. Full screen has none.
pub const BUTTONS = Rect.init(0, 0, 78, 44);

const EVENTS = 512;
const TIMERS = 16;

const Queued = union(enum) {
    ready: Event,
    char: u21,
    paste,
    /// Names still on their own pasteboard, which is kept until asked for.
    drop: struct { board: Id, px: f32, py: f32 },
    preedit: struct { at: u32, len: u32, cursor: u32 },
    commit: struct { at: u32, len: u32 },
};
const Timer = struct { id: u16 = 0, ms: u32 = 0, due: u64 = 0 };

var windows: ?*Window = null;
var our_class: Id = null;
var delegate: Id = null;
var status_item: Id = null;
/// What a menu of ours gave, while it is open.
var picked: u16 = 0;
var picking = false;
/// The user chose Quit in the system's menu, or the session ends. Ask after
/// `close`, which comes with it.
pub var quit_asked = false;

pub const Window = struct {
    window: Id,
    view: Id,
    context: Id,
    options: Options,
    scale: f32,
    width: u32,
    height: u32,
    maximized: bool,
    minimized: bool,
    focused: bool,
    needs_paint: bool,
    lost: u32,

    queue: [EVENTS]Queued,
    head: usize,
    count: usize,
    chars: [64]u8,
    files: [MAX_FILES][]const u8,
    ime: [8192]u8,
    ime_n: usize,
    /// Text an input method holds, in UTF-16 units; 0 when it holds none.
    marked: usize,
    ime_on: bool,
    /// The input method took the key it was given.
    ime_took: bool,
    ime_rect: Rect,
    buttons: input.Buttons,
    clicks: u8,
    inside: bool,
    cursor: Cursor,
    hidden_cursor: bool,
    waking: std.atomic.Value(u32),
    timers: [TIMERS]Timer,
    tray: ?[]const MenuItem,
    icon: Id,
    drawing: bool,
    link: ?*Window,

    // ── Life ────────────────────────────────────────────────────────────────

    pub fn open(w: *Window, options: Options) Error!void {
        const pool = objc.Pool.open();
        defer pool.close();
        if (!objc.framework("AppKit")) return error.CreateFailed;
        w.* = .{
            .window = null,
            .view = null,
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
            .marked = 0,
            .ime_on = true,
            .ime_took = false,
            .ime_rect = .{},
            .buttons = .{},
            .clicks = 0,
            .inside = false,
            .cursor = .arrow,
            .hidden_cursor = false,
            .waking = .init(0),
            .timers = @splat(.{}),
            .tray = null,
            .icon = null,
            .drawing = false,
            .link = null,
        };
        start(!(options.behind or options.no_activate));
        const size_ = objc.Size{ .w = options.width, .h = options.height };
        // titled, closable, miniaturizable, resizable, content under the title
        const style: usize = 1 | 2 | 4 | 8 | (1 << 15);
        const made = send(Id, class("NSWindow"), "alloc", .{});
        w.window = send(Id, made, "initWithContentRect:styleMask:backing:defer:", .{ objc.Rect{ .x = 0, .y = 0, .w = size_.w, .h = size_.h }, style, @as(usize, 2), @as(objc.Bool, 0) }) orelse return error.CreateFailed;
        send(void, w.window, "setReleasedWhenClosed:", .{@as(objc.Bool, 0)});
        send(void, w.window, "setTitlebarAppearsTransparent:", .{@as(objc.Bool, 1)});
        send(void, w.window, "setTitleVisibility:", .{@as(isize, 1)});
        send(void, w.window, "setMovable:", .{@as(objc.Bool, 0)});
        send(void, w.window, "setTabbingMode:", .{@as(isize, 2)});
        send(void, w.window, "setAcceptsMouseMovedEvents:", .{@as(objc.Bool, 1)});
        // (its own button makes it fill the screen)
        send(void, w.window, "setCollectionBehavior:", .{@as(usize, 1 << 7)});
        const view = send(Id, class("ZpmAppView"), "alloc", .{});
        w.view = send(Id, view, "initWithFrame:", .{objc.Rect{ .x = 0, .y = 0, .w = size_.w, .h = size_.h }}) orelse return error.CreateFailed;
        send(void, w.view, "setWantsBestResolutionOpenGLSurface:", .{@as(objc.Bool, 1)});
        w.link = windows;
        windows = w;
        errdefer w.close();
        send(void, w.window, "setContentView:", .{w.view});
        send(void, w.window, "setDelegate:", .{w.view});
        _ = send(objc.Bool, w.window, "makeFirstResponder:", .{w.view});
        // in and out, moved, always, all that is visible, also while dragging
        const tracking = send(Id, class("NSTrackingArea"), "alloc", .{});
        const area = send(Id, tracking, "initWithRect:options:owner:userInfo:", .{ objc.Rect{ .x = 0, .y = 0, .w = 0, .h = 0 }, @as(usize, 1 | 2 | 0x80 | 0x200 | 0x400), w.view, null });
        send(void, w.view, "addTrackingArea:", .{area});
        send(void, area, "release", .{});
        if (objc.constant("NSPasteboardTypeFileURL")) |kind|
            send(void, w.view, "registerForDraggedTypes:", .{send(Id, class("NSArray"), "arrayWithObject:", .{@as(Id, kind)})});
        send(void, w.window, "setContentMinSize:", .{objc.Size{ .w = options.min_width, .h = options.min_height }});
        try w.setTitle(options.title);
        w.setLook(options.opacity, true);
        if (options.owner) |o| send(void, o.window, "addChildWindow:ordered:", .{ w.window, @as(isize, 1) });
        w.place(options.placement);
        w.measure();
        if (options.visible) w.show();
        w.push(.{ .resize = w.sizeEvent() });
    }

    pub fn close(w: *Window) void {
        const pool = objc.Pool.open();
        defer pool.close();
        w.removeTray();
        var p = &windows;
        while (p.*) |o| {
            if (o == w) {
                p.* = w.link;
                break;
            }
            p = &o.link;
        }
        w.pointer(true);
        while (w.count > 0) {
            const q = w.pop();
            if (q == .drop) send(void, q.drop.board, "release", .{});
        }
        if (w.context != null) {
            send(void, class("NSOpenGLContext"), "clearCurrentContext", .{});
            send(void, w.context, "clearDrawable", .{});
            send(void, w.context, "release", .{});
            w.context = null;
        }
        send(void, w.window, "setDelegate:", .{null});
        send(void, w.window, "close", .{});
        send(void, w.view, "release", .{});
        send(void, w.window, "release", .{});
        send(void, w.icon, "release", .{});
        w.icon = null;
        w.view = null;
        w.window = null;
    }

    fn place(w: *Window, saved: ?Placement) void {
        if (saved) |p| {
            const r = objc.Rect{ .x = float(p.x), .y = float(p.y), .w = float(p.w), .h = float(p.h) };
            if (visibleOnScreen(r)) {
                send(void, w.window, "setFrame:display:", .{ r, @as(objc.Bool, 0) });
                if (p.maximized) {
                    send(void, w.window, "zoom:", .{null});
                    w.maximized = true;
                }
                return;
            }
        }
        const screen = send(Id, class("NSScreen"), "mainScreen", .{});
        if (screen != null) {
            const a = send(objc.Rect, screen, "visibleFrame", .{});
            const fw = @min(@as(f64, w.options.width), a.w);
            const fh = @min(@as(f64, w.options.height), a.h);
            send(void, w.window, "setFrame:display:", .{ objc.Rect{ .x = @round(a.x + (a.w - fw) / 2), .y = @round(a.y + (a.h - fh) / 2), .w = fw, .h = fh }, @as(objc.Bool, 0) });
        }
    }

    fn measure(w: *Window) void {
        const r = send(objc.Rect, w.view, "bounds", .{});
        const device = send(objc.Rect, w.view, "convertRectToBacking:", .{r});
        w.width = @intFromFloat(@max(0, @round(device.w)));
        w.height = @intFromFloat(@max(0, @round(device.h)));
        const s = send(f64, w.window, "backingScaleFactor", .{});
        w.scale = if (s > 0) @floatCast(s) else 1;
    }

    fn sizeEvent(w: *const Window) input.Resize {
        return .{ .w = @as(f32, @floatFromInt(w.width)) / w.scale, .h = @as(f32, @floatFromInt(w.height)) / w.scale, .scale = w.scale };
    }

    /// In the screen's points, from its bottom left: for this system only.
    pub fn placement(w: *const Window) Placement {
        const r = send(objc.Rect, w.window, "frame", .{});
        return .{ .x = whole(r.x), .y = whole(r.y), .w = whole(r.w), .h = whole(r.h), .maximized = w.maximized };
    }

    pub fn show(w: *Window) void {
        const pool = objc.Pool.open();
        defer pool.close();
        if (w.options.behind) return send(void, w.window, "orderBack:", .{null});
        if (w.options.no_activate) return send(void, w.window, "orderFrontRegardless", .{});
        send(void, w.window, "makeKeyAndOrderFront:", .{null});
        send(void, app(), "activateIgnoringOtherApps:", .{@as(objc.Bool, 1)});
    }

    pub fn hide(w: *Window) void {
        send(void, w.window, "orderOut:", .{null});
    }
    pub fn minimize(w: *Window) void {
        send(void, w.window, "miniaturize:", .{null});
    }
    pub fn toggleMaximize(w: *Window) void {
        const pool = objc.Pool.open();
        defer pool.close();
        if (w.fullScreen()) send(void, w.window, "toggleFullScreen:", .{null}) else send(void, w.window, "zoom:", .{null});
    }
    fn fullScreen(w: *const Window) bool {
        return send(usize, w.window, "styleMask", .{}) & (1 << 14) != 0;
    }
    pub fn activate(w: *Window) void {
        if (send(objc.Bool, w.window, "isMiniaturized", .{}) != 0) send(void, w.window, "deminiaturize:", .{null});
        w.show();
    }
    /// Let its picture in the Dock jump once.
    pub fn flash(_: *Window) void {
        _ = send(isize, app(), "requestUserAttention:", .{@as(usize, 10)});
    }

    /// Said on the program's picture in the Dock.
    pub const Progress = union(enum) { none, busy, part: u16, failed };
    pub fn setProgress(_: *Window, p: Progress) bool {
        const pool = objc.Pool.open();
        defer pool.close();
        var buf: [8]u8 = undefined;
        const text: Id = switch (p) {
            .none => null,
            .busy => objc.string("…"),
            .part => |n| objc.string(std.fmt.bufPrint(&buf, "{d}%", .{@min(n, 1000) / 10}) catch "…"),
            .failed => objc.string("!"),
        };
        send(void, send(Id, app(), "dockTile", .{}), "setBadgeLabel:", .{text});
        return true;
    }

    pub fn setLook(w: *Window, opacity: u8, dark: bool) void {
        const pool = objc.Pool.open();
        defer pool.close();
        send(void, w.window, "setAlphaValue:", .{@as(f64, float(opacity)) / 255});
        const name = if (dark) objc.constant("NSAppearanceNameDarkAqua") else objc.constant("NSAppearanceNameAqua");
        send(void, w.window, "setAppearance:", .{send(Id, class("NSAppearance"), "appearanceNamed:", .{name})});
        w.options.opacity = opacity;
    }

    pub fn setTitle(w: *Window, title: []const u8) Error!void {
        const pool = objc.Pool.open();
        defer pool.close();
        send(void, w.window, "setTitle:", .{objc.string(title) orelse return});
        w.placeButtons();
    }

    /// The system's three buttons, in the middle of a taller title bar.
    fn placeButtons(w: *Window) void {
        if (w.fullScreen()) return;
        for (0..3) |i| {
            const b = send(Id, w.window, "standardWindowButton:", .{i});
            const above = send(Id, b, "superview", .{});
            if (above == null) continue;
            const r = send(objc.Rect, b, "frame", .{});
            const bar = send(objc.Rect, above, "frame", .{});
            const y = bar.h - @as(f64, BUTTONS.h) / 2 - r.h / 2;
            send(void, b, "setFrameOrigin:", .{objc.Point{ .x = 14 + 20 * float(i), .y = @max(0, y) }});
        }
    }

    pub fn size(w: *const Window) kit.canvas.Vec2 {
        const s = w.sizeEvent();
        return .{ .x = s.w, .y = s.h };
    }

    // ── OpenGL ──────────────────────────────────────────────────────────────

    pub fn makeCurrent(w: *Window) Error!void {
        const pool = objc.Pool.open();
        defer pool.close();
        if (w.context == null) {
            // double buffer, 24 bits of colour, 8 of alpha, 24 of depth, also
            // on a graphics card without a screen
            const want = [_]u32{ 5, 8, 24, 11, 8, 12, 24, 96, 0 };
            const made = send(Id, class("NSOpenGLPixelFormat"), "alloc", .{});
            const format = send(Id, made, "initWithAttributes:", .{@as([*]const u32, &want)}) orelse return error.NoOpenGl;
            defer send(void, format, "release", .{});
            const c = send(Id, class("NSOpenGLContext"), "alloc", .{});
            w.context = send(Id, c, "initWithFormat:shareContext:", .{ format, null }) orelse return error.NoOpenGl;
            send(void, w.context, "setView:", .{w.view});
            const interval: i32 = @intFromBool(w.options.vsync);
            send(void, w.context, "setValues:forParameter:", .{ @as(*const i32, &interval), @as(isize, 222) });
        }
        send(void, w.context, "makeCurrentContext", .{});
    }

    pub fn swap(w: *Window) void {
        const pool = objc.Pool.open();
        defer pool.close();
        w.needs_paint = false;
        send(void, w.context, "flushBuffer", .{});
    }

    // ── Events ──────────────────────────────────────────────────────────────

    pub fn next(w: *Window) ?Event {
        if (w.count == 0) return null;
        switch (w.pop()) {
            .ready => |e| return e,
            .char => |first| {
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
                const pool = objc.Pool.open();
                defer pool.close();
                defer send(void, d.board, "release", .{});
                const files = w.fileNames(d.board) catch return .{ .transfer_failed = .too_large };
                if (files.len == 0) return .{ .transfer_failed = .unsupported };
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
            if (q == .drop) send(void, q.drop.board, "release", .{});
            return;
        }
        w.queue[(w.head + w.count) % EVENTS] = q;
        w.count += 1;
    }

    fn push(w: *Window, e: Event) void {
        w.put(.{ .ready = e });
    }

    pub fn setTimer(w: *Window, id: u16, ms: u32) void {
        w.stopTimer(id);
        for (&w.timers) |*t| if (t.ms == 0) {
            t.* = .{ .id = id, .ms = @max(10, ms), .due = now() + @max(10, ms) };
            return;
        };
        w.lost += 1;
    }
    pub fn stopTimer(w: *Window, id: u16) void {
        for (&w.timers) |*t| if (t.ms != 0 and t.id == id) {
            t.* = .{};
        };
    }

    pub fn wake(w: *Window) void {
        if (w.waking.swap(1, .acq_rel) != 0) return;
        const pool = objc.Pool.open();
        defer pool.close();
        post();
    }

    pub fn setCursor(w: *Window, c: Cursor) void {
        if (w.cursor == c) return;
        w.cursor = c;
        if (w.inside) w.showCursor();
    }

    fn showCursor(w: *Window) void {
        w.pointer(w.cursor != .none);
        const C = class("NSCursor");
        const which = switch (w.cursor) {
            .text => send(Id, C, "IBeamCursor", .{}),
            .hand => send(Id, C, "pointingHandCursor", .{}),
            .resize_h => send(Id, C, "resizeLeftRightCursor", .{}),
            .resize_v => send(Id, C, "resizeUpDownCursor", .{}),
            .move => send(Id, C, "closedHandCursor", .{}),
            .cross => send(Id, C, "crosshairCursor", .{}),
            .forbidden => send(Id, C, "operationNotAllowedCursor", .{}),
            // (there is none for a corner; waiting is the system's to show)
            .none => return,
            .arrow, .resize_nwse, .resize_nesw, .wait, .busy => send(Id, C, "arrowCursor", .{}),
        };
        send(void, which, "set", .{});
    }

    /// Hiding is counted by the system: once each way.
    fn pointer(w: *Window, visible: bool) void {
        if (visible != w.hidden_cursor) return;
        w.hidden_cursor = !visible;
        if (visible) send(void, class("NSCursor"), "unhide", .{}) else send(void, class("NSCursor"), "hide", .{});
    }

    pub fn setImeRect(w: *Window, r: Rect) void {
        if (std.meta.eql(r, w.ime_rect)) return;
        w.ime_rect = r;
        if (w.marked > 0) send(void, send(Id, w.view, "inputContext", .{}), "invalidateCharacterCoordinates", .{});
    }

    pub fn setImeEnabled(w: *Window, on: bool) void {
        if (w.ime_on == on) return;
        w.ime_on = on;
        if (!on and w.marked > 0) {
            send(void, send(Id, w.view, "inputContext", .{}), "discardMarkedText", .{});
            w.marked = 0;
            w.put(.{ .preedit = .{ .at = 0, .len = 0, .cursor = 0 } });
        }
    }

    // ── Clipboard ───────────────────────────────────────────────────────────

    pub fn clipboardText(_: *Window, out: []u8) Error![]u8 {
        return textOf("public.utf8-plain-text", out);
    }

    /// As it stands there; where it has no head, all of it was copied.
    pub fn clipboardHtml(_: *Window, out: []u8) Error![]u8 {
        return textOf("public.html", out);
    }

    fn textOf(kind: []const u8, out: []u8) Error![]u8 {
        const pool = objc.Pool.open();
        defer pool.close();
        const s = send(Id, board(), "stringForType:", .{objc.string(kind)}) orelse return error.ClipboardEmpty;
        return unixLines(objc.utf8(s, out) orelse return error.TooLarge);
    }

    pub fn setClipboardText(_: *Window, text: []const u8) Error!void {
        const pool = objc.Pool.open();
        defer pool.close();
        const s = objc.string(text) orelse return error.Unsupported;
        const b = board();
        _ = send(isize, b, "clearContents", .{});
        if (send(objc.Bool, b, "setString:forType:", .{ s, objc.string("public.utf8-plain-text") }) == 0) return error.ClipboardBusy;
    }

    pub fn clipboardImage(_: *Window, out: []u8) Error!Picture {
        const pool = objc.Pool.open();
        defer pool.close();
        const cg = cgImage() orelse return error.ClipboardEmpty;
        const g = Graphics.get() orelse return error.Unsupported;
        const pw = g.CGImageGetWidth(cg);
        const ph = g.CGImageGetHeight(cg);
        if (pw == 0 or ph == 0 or pw > 32768 or ph > 32768) return error.Unsupported;
        const need = pw * ph * 4;
        if (need > out.len) return error.TooLarge;
        @memset(out[0..need], 0);
        const space = g.CGColorSpaceCreateDeviceRGB();
        defer g.CGColorSpaceRelease(space);
        const c = g.CGBitmapContextCreate(out.ptr, pw, ph, 8, pw * 4, space, 1) orelse return error.Unsupported;
        defer g.CGContextRelease(c);
        g.CGContextDrawImage(c, .{ .x = 0, .y = 0, .w = float(pw), .h = float(ph) }, cg);
        // (it draws with the alpha multiplied in)
        var i: usize = 0;
        while (i < need) : (i += 4) {
            const a: u32 = out[i + 3];
            if (a == 0 or a == 255) continue;
            for (out[i..][0..3]) |*v| v.* = @intCast(@min(255, (@as(u32, v.*) * 255 + a / 2) / a));
        }
        return .{ .w = @intCast(pw), .h = @intCast(ph), .rgba = out[0..need] };
    }

    pub fn setClipboardImage(_: *Window, rgba: []const u8, pw: u32, ph: u32) Error!void {
        if (pw == 0 or ph == 0 or pw > 32768 or ph > 32768 or rgba.len != @as(usize, pw) * ph * 4) return error.BadPicture;
        const pool = objc.Pool.open();
        defer pool.close();
        const rep = try bitmap(rgba, pw, ph);
        defer send(void, rep, "release", .{});
        const png = send(Id, rep, "representationUsingType:properties:", .{ @as(usize, 4), send(Id, class("NSDictionary"), "dictionary", .{}) }) orelse return error.BadPicture;
        const b = board();
        _ = send(isize, b, "clearContents", .{});
        if (send(objc.Bool, b, "setData:forType:", .{ png, objc.string("public.png") }) == 0) return error.ClipboardBusy;
    }

    fn pasted(w: *Window) Event {
        const pool = objc.Pool.open();
        defer pool.close();
        const files = w.fileNames(board()) catch return .{ .transfer_failed = .too_large };
        if (files.len > 0) return .{ .paste_files = files };
        if (w.clipboardText(w.options.transfer)) |text| return .{ .paste = text } else |e| if (e == error.TooLarge) return .{ .transfer_failed = .too_large };
        const g = Graphics.get() orelse return .{ .transfer_failed = .unsupported };
        const cg = cgImage() orelse return .{ .transfer_failed = .unsupported };
        return .{ .paste_image = .{ .w = @intCast(@min(g.CGImageGetWidth(cg), 1 << 20)), .h = @intCast(@min(g.CGImageGetHeight(cg), 1 << 20)) } };
    }

    /// The files named on a pasteboard, in the window's transfer buffer.
    fn fileNames(w: *Window, from: Id) Error![]const []const u8 {
        const only = send(Id, class("NSDictionary"), "dictionaryWithObject:forKey:", .{ send(Id, class("NSNumber"), "numberWithBool:", .{@as(objc.Bool, 1)}), objc.constant("NSPasteboardURLReadingFileURLsOnlyKey") });
        const kinds = send(Id, class("NSArray"), "arrayWithObject:", .{class("NSURL")});
        const list = send(Id, from, "readObjectsForClasses:options:", .{ kinds, only });
        return pathsOf(list, w.options.transfer, &w.files);
    }

    // ── Icon and menu bar ───────────────────────────────────────────────────

    /// For the menu bar. The Dock shows the program bundle's own.
    pub fn setIcon(w: *Window, rgba: []const u8, side: u32) Error!void {
        if (side < 16 or side > 256 or rgba.len != @as(usize, side) * side * 4) return error.BadPicture;
        const pool = objc.Pool.open();
        defer pool.close();
        const rep = try bitmap(rgba, side, side);
        defer send(void, rep, "release", .{});
        const made = send(Id, class("NSImage"), "alloc", .{});
        const image = send(Id, made, "initWithSize:", .{objc.Size{ .w = 18, .h = 18 }}) orelse return error.BadPicture;
        send(void, rep, "setSize:", .{objc.Size{ .w = 18, .h = 18 }});
        send(void, image, "addRepresentation:", .{rep});
        send(void, w.icon, "release", .{});
        w.icon = image;
        if (w.tray != null) send(void, send(Id, status_item, "button", .{}), "setImage:", .{image});
    }

    /// Programs here carry their icon in the bundle, not as a resource.
    pub fn setIconResource(_: *Window, _: u16) Error!void {
        return error.BadPicture;
    }

    /// An icon in the menu bar that opens `menu`, which stays the caller's
    /// and in place.
    pub fn setTray(w: *Window, tip: []const u8, menu: []const MenuItem) Error!void {
        const pool = objc.Pool.open();
        defer pool.close();
        if (status_item == null) {
            const bar = send(Id, class("NSStatusBar"), "systemStatusBar", .{});
            status_item = send(Id, send(Id, bar, "statusItemWithLength:", .{@as(f64, -2)}), "retain", .{});
            if (status_item == null) return error.TrayFailed;
        }
        w.tray = menu;
        const button = send(Id, status_item, "button", .{});
        if (w.icon != null) send(void, button, "setImage:", .{w.icon}) else send(void, button, "setTitle:", .{objc.string("●")});
        send(void, button, "setToolTip:", .{objc.string(tip)});
        send(void, status_item, "setMenu:", .{try w.makeMenu(menu)});
    }

    pub fn removeTray(w: *Window) void {
        if (w.tray == null) return;
        w.tray = null;
        const pool = objc.Pool.open();
        defer pool.close();
        send(void, send(Id, class("NSStatusBar"), "systemStatusBar", .{}), "removeStatusItem:", .{status_item});
        send(void, status_item, "release", .{});
        status_item = null;
    }

    /// A system notification. Only a program in a bundle may send them, and
    /// the system asks the user at the first.
    pub fn notify(_: *Window, title: []const u8, text: []const u8) Error!void {
        const pool = objc.Pool.open();
        defer pool.close();
        if (send(Id, send(Id, class("NSBundle"), "mainBundle", .{}), "bundleIdentifier", .{}) == null) return error.TrayFailed;
        if (!objc.framework("UserNotifications")) return error.TrayFailed;
        const center = send(Id, class("UNUserNotificationCenter"), "currentNotificationCenter", .{});
        // badge 1, sound 2, alert 4
        send(void, center, "requestAuthorizationWithOptions:completionHandler:", .{ @as(usize, 4), nothing() });
        const made = send(Id, class("UNMutableNotificationContent"), "alloc", .{});
        const content = send(Id, made, "init", .{}) orelse return error.TrayFailed;
        defer send(void, content, "release", .{});
        send(void, content, "setTitle:", .{objc.string(title)});
        send(void, content, "setBody:", .{objc.string(text)});
        var buf: [32]u8 = undefined;
        const name = objc.string(std.fmt.bufPrint(&buf, "n{d}", .{now()}) catch "n");
        const request = send(Id, class("UNNotificationRequest"), "requestWithIdentifier:content:trigger:", .{ name, content, null });
        send(void, center, "addNotificationRequest:withCompletionHandler:", .{ request, null });
    }

    fn makeMenu(w: *Window, items: []const MenuItem) Error!Id {
        const menu = send(Id, send(Id, send(Id, class("NSMenu"), "alloc", .{}), "init", .{}), "autorelease", .{});
        if (menu == null) return error.CreateFailed;
        send(void, menu, "setAutoenablesItems:", .{@as(objc.Bool, 0)});
        for (items) |it| {
            if (it.id == 0 and it.label.len == 0) {
                send(void, menu, "addItem:", .{send(Id, class("NSMenuItem"), "separatorItem", .{})});
                continue;
            }
            const one = send(Id, menu, "addItemWithTitle:action:keyEquivalent:", .{ objc.string(it.label), objc.selector("zpmPick:"), objc.string("") });
            send(void, one, "setTarget:", .{w.view});
            send(void, one, "setTag:", .{@as(isize, it.id)});
            send(void, one, "setState:", .{@as(isize, @intFromBool(it.checked))});
            send(void, one, "setEnabled:", .{@as(objc.Bool, @intFromBool(!it.disabled))});
        }
        return menu;
    }

    pub fn popup(w: *Window, items: []const MenuItem) Error!?u16 {
        const pool = objc.Pool.open();
        defer pool.close();
        const menu = try w.makeMenu(items);
        const at = send(objc.Point, w.view, "convertPoint:fromView:", .{ send(objc.Point, w.window, "mouseLocationOutsideOfEventStream", .{}), null });
        picked = 0;
        picking = true;
        defer picking = false;
        const drawn = w.frames();
        defer stopFrames(drawn);
        _ = send(objc.Bool, menu, "popUpMenuPositioningItem:atLocation:inView:", .{ null, at, w.view });
        return if (picked != 0) picked else null;
    }

    // ── File dialogs ────────────────────────────────────────────────────────

    pub fn openFiles(w: *Window, d: Dialog, out: []u8, files: [][]const u8) Error![]const []const u8 {
        return w.dialog(d, .open, out, files);
    }
    pub fn openFolder(w: *Window, d: Dialog, out: []u8) Error!?[]const u8 {
        var one: [1][]const u8 = undefined;
        const got = try w.dialog(d, .folder, out, &one);
        return if (got.len == 0) null else got[0];
    }
    pub fn saveFile(w: *Window, d: Dialog, out: []u8) Error!?[]const u8 {
        var one: [1][]const u8 = undefined;
        const got = try w.dialog(d, .save, out, &one);
        return if (got.len == 0) null else got[0];
    }

    fn dialog(w: *Window, d: Dialog, what: enum { open, folder, save }, out: []u8, files: [][]const u8) Error![]const []const u8 {
        const pool = objc.Pool.open();
        defer pool.close();
        const panel = if (what == .save) send(Id, class("NSSavePanel"), "savePanel", .{}) else send(Id, class("NSOpenPanel"), "openPanel", .{});
        if (panel == null) return error.DialogFailed;
        if (d.title.len > 0) send(void, panel, "setMessage:", .{objc.string(d.title)});
        send(void, panel, "setCanCreateDirectories:", .{@as(objc.Bool, 1)});
        if (what != .save) {
            send(void, panel, "setCanChooseFiles:", .{@as(objc.Bool, @intFromBool(what == .open))});
            send(void, panel, "setCanChooseDirectories:", .{@as(objc.Bool, @intFromBool(what == .folder))});
            send(void, panel, "setAllowsMultipleSelection:", .{@as(objc.Bool, @intFromBool(files.len > 1))});
        } else if (d.name.len > 0) send(void, panel, "setNameFieldStringValue:", .{objc.string(d.name)});
        // One list of endings; a filter for everything takes them all away.
        const kinds = send(Id, class("NSMutableArray"), "array", .{});
        var all = d.filters.len == 0;
        for (d.filters) |f| {
            var it = std.mem.tokenizeScalar(u8, f.patterns, ';');
            while (it.next()) |p| {
                const ending = if (std.mem.startsWith(u8, p, "*.")) p[2..] else "";
                if (ending.len == 0 or std.mem.indexOfScalar(u8, ending, '*') != null) all = true else send(void, kinds, "addObject:", .{objc.string(ending) orelse continue});
            }
        }
        if (what == .save and all and d.extension.len > 0) {
            send(void, kinds, "addObject:", .{objc.string(d.extension)});
            send(void, panel, "setAllowsOtherFileTypes:", .{@as(objc.Bool, 1)});
            all = false;
        }
        // (an empty list would allow no file at all)
        if (what != .folder and !all and send(usize, kinds, "count", .{}) > 0) send(void, panel, "setAllowedFileTypes:", .{kinds});
        const drawn = w.frames();
        defer stopFrames(drawn);
        defer if (!w.options.behind) send(void, w.window, "makeKeyWindow", .{});
        if (send(isize, panel, "runModal", .{}) != 1) return files[0..0];
        if (what == .open) return pathsOf(send(Id, panel, "URLs", .{}), out, files);
        files[0] = try pathOf(send(Id, panel, "URL", .{}), out);
        return files[0..1];
    }

    /// Keeps the window drawn while the system runs a loop of its own.
    fn frames(w: *Window) Id {
        if (w.context == null or w.options.frame == null) return null;
        const t = send(Id, class("NSTimer"), "timerWithTimeInterval:target:selector:userInfo:repeats:", .{ @as(f64, 0.016), w.view, objc.selector("zpmFrame:"), null, @as(objc.Bool, 1) });
        send(void, send(Id, class("NSRunLoop"), "currentRunLoop", .{}), "addTimer:forMode:", .{ t, objc.constant("NSRunLoopCommonModes") });
        return t;
    }
    fn stopFrames(t: Id) void {
        send(void, t, "invalidate", .{});
    }

    fn redraw(w: *Window) void {
        const f = w.options.frame orelse return;
        if (w.drawing or w.context == null) return;
        w.drawing = true;
        defer w.drawing = false;
        f(w.options.ctx);
    }

    // ── Messages ────────────────────────────────────────────────────────────

    fn whereIs(w: *const Window, e: Id) kit.canvas.Vec2 {
        const p = send(objc.Point, w.view, "convertPoint:fromView:", .{ send(objc.Point, e, "locationInWindow", .{}), null });
        return .{ .x = @floatCast(p.x), .y = @floatCast(p.y) };
    }

    fn moved(w: *Window, e: Id) void {
        w.inside = true;
        const p = w.whereIs(e);
        w.showCursor();
        w.push(.{ .mouse_move = .{ .x = p.x, .y = p.y, .buttons = w.buttons, .mods = modsOf(e) } });
    }

    fn pressed(w: *Window, e: Id, which: input.Button) void {
        const p = w.whereIs(e);
        const flags = send(usize, e, "modifierFlags", .{});
        // (Control and a click is the other button)
        const button: input.Button = if (which == .left and flags & CONTROL != 0) .right else which;
        const times = send(isize, e, "clickCount", .{});
        if (button == .left) if (w.options.hit) |ask| if (ask(w.options.ctx, p.x, p.y) == .caption) {
            if (times == 2) return w.titleDoubleClick();
            send(void, w.window, "setMovable:", .{@as(objc.Bool, 1)});
            send(void, w.window, "performWindowDragWithEvent:", .{e});
            return;
        };
        w.clicks = @intCast(@mod(@max(1, times) - 1, 3) + 1);
        w.buttons = w.buttons.with(button, true);
        w.push(.{ .mouse_down = .{ .x = p.x, .y = p.y, .button = button, .clicks = w.clicks, .mods = modsOf(e) } });
    }

    fn released(w: *Window, e: Id, which: input.Button) void {
        send(void, w.window, "setMovable:", .{@as(objc.Bool, 0)});
        // (pressed with Control held: still that button)
        const button: input.Button = if (which == .left and !w.buttons.left and w.buttons.right) .right else which;
        const bit = @as(u8, 1) << @intCast(@intFromEnum(button));
        if (@as(u8, @bitCast(w.buttons)) & bit == 0) return;
        const p = w.whereIs(e);
        w.buttons = w.buttons.with(button, false);
        w.push(.{ .mouse_up = .{ .x = p.x, .y = p.y, .button = button, .clicks = w.clicks, .mods = modsOf(e) } });
    }

    /// What the user chose for it in the system's settings.
    fn titleDoubleClick(w: *Window) void {
        const settings = send(Id, class("NSUserDefaults"), "standardUserDefaults", .{});
        var buf: [32]u8 = undefined;
        const what = objc.utf8(send(Id, settings, "stringForKey:", .{objc.string("AppleActionOnDoubleClick")}), &buf) orelse "Maximize";
        if (std.mem.eql(u8, what, "None")) return;
        if (std.mem.eql(u8, what, "Minimize")) w.minimize() else w.toggleMaximize();
    }

    fn key(w: *Window, e: Id, down: bool) void {
        const code = send(u16, e, "keyCode", .{});
        const flags = send(usize, e, "modifierFlags", .{});
        var press = input.KeyPress{ .key = keyOf(e, code), .mods = modsOf(e), .repeat = down and send(objc.Bool, e, "isARepeat", .{}) != 0 };
        asElsewhere(&press, flags);
        if (!down) return w.push(.{ .key_up = press });
        const command = flags & COMMAND != 0;
        // An input method in the middle of a word gets every key first.
        if (w.marked > 0 and !command) {
            w.ime_took = true;
            w.interpret(e);
            if (w.ime_took) return;
        }
        if (press.is(.{ .ctrl = true }, .v) or press.is(.{ .shift = true }, .insert)) {
            if (!press.repeat) w.put(.paste);
            return;
        }
        w.push(.{ .key_down = press });
        if (command or flags & CONTROL != 0) return;
        if (w.ime_on) {
            w.interpret(e);
        } else {
            var buf: [64]u8 = undefined;
            w.typed(objc.utf8(send(Id, e, "characters", .{}), &buf) orelse return);
        }
    }

    fn interpret(w: *Window, e: Id) void {
        send(void, w.view, "interpretKeyEvents:", .{send(Id, class("NSArray"), "arrayWithObject:", .{e})});
    }

    fn typed(w: *Window, text: []const u8) void {
        var i: usize = 0;
        while (i < text.len) {
            const d = kit.unicode.decode(text, i);
            i += d.len;
            // (Enter and such are keys; the system numbers arrows and
            // function keys as characters from U+F700)
            if (d.cp < 0x20 or d.cp == 0x7F or (d.cp >= 0xF700 and d.cp <= 0xF8FF)) continue;
            w.put(.{ .char = @intCast(d.cp) });
        }
    }

    /// Keeps text of an input method until its event is asked for.
    fn keep(w: *Window, s: Id) ?struct { at: u32, len: u32 } {
        // (marked text may come with its underlines)
        const plain = if (send(objc.Bool, s, "isKindOfClass:", .{class("NSAttributedString")}) != 0) send(Id, s, "string", .{}) else s;
        const text = objc.utf8(plain, w.ime[w.ime_n..]) orelse {
            w.lost += 1;
            return null;
        };
        const at_ = w.ime_n;
        w.ime_n += text.len;
        return .{ .at = @intCast(at_), .len = @intCast(text.len) };
    }

    fn sized(w: *Window) void {
        w.measure();
        const max = send(objc.Bool, w.window, "isZoomed", .{}) != 0 or w.fullScreen();
        if (max != w.maximized) {
            w.maximized = max;
            w.push(.{ .maximized = max });
        }
        send(void, w.context, "update", .{});
        w.placeButtons();
        w.push(.{ .resize = w.sizeEvent() });
        w.redraw();
    }
};

// ── The program ─────────────────────────────────────────────────────────────

fn app() Id {
    return send(Id, class("NSApplication"), "sharedApplication", .{});
}

/// Once: the application object, its menu and our classes. `front`: with a
/// place in the Dock.
fn start(front: bool) void {
    const a = app();
    if (our_class == null) {
        our_class = makeView();
        const D = makeDelegate();
        delegate = send(Id, send(Id, D, "alloc", .{}), "init", .{});
        send(void, a, "setDelegate:", .{delegate});
        _ = send(objc.Bool, a, "setActivationPolicy:", .{@as(isize, if (front) 0 else 1)});
        systemMenu(a);
        // Holding a letter repeats it, as in every editor.
        const settings = send(Id, class("NSUserDefaults"), "standardUserDefaults", .{});
        const off = send(Id, class("NSDictionary"), "dictionaryWithObject:forKey:", .{ send(Id, class("NSNumber"), "numberWithBool:", .{@as(objc.Bool, 0)}), objc.string("ApplePressAndHoldEnabled") });
        send(void, settings, "registerDefaults:", .{off});
        send(void, a, "finishLaunching", .{});
    }
}

/// The menu bar: what every program has there, and Edit, without which the
/// system's own dialogs do not know copy and paste.
fn systemMenu(a: Id) void {
    const bar = send(Id, send(Id, send(Id, class("NSMenu"), "alloc", .{}), "init", .{}), "autorelease", .{});
    const info = send(Id, class("NSProcessInfo"), "processInfo", .{});
    const name = send(Id, info, "processName", .{});
    const Line = struct { []const u8, ?[:0]const u8, []const u8, bool };
    const first = [_]Line{
        .{ "Hide ", "hide:", "h", true },
        .{ "Hide Others", "hideOtherApplications:", "", false },
        .{ "Show All", "unhideAllApplications:", "", false },
        .{ "", null, "", false },
        .{ "Quit ", "terminate:", "q", true },
    };
    const edit = [_]Line{
        .{ "Cut", "cut:", "x", false },
        .{ "Copy", "copy:", "c", false },
        .{ "Paste", "paste:", "v", false },
        .{ "Select All", "selectAll:", "a", false },
    };
    const view = [_]Line{
        .{ "Minimize", "performMiniaturize:", "", false },
        .{ "Zoom", "performZoom:", "", false },
        .{ "Enter Full Screen", "toggleFullScreen:", "", false },
    };
    inline for (.{ .{ "", &first }, .{ "Edit", &edit }, .{ "Window", &view } }) |m| {
        const menu = send(Id, send(Id, send(Id, class("NSMenu"), "alloc", .{}), "initWithTitle:", .{objc.string(m[0])}), "autorelease", .{});
        inline for (m[1]) |l| {
            if (l[1]) |action| {
                const title = if (l[3]) send(Id, objc.string(l[0]), "stringByAppendingString:", .{name}) else objc.string(l[0]);
                _ = send(Id, menu, "addItemWithTitle:action:keyEquivalent:", .{ title, objc.selector(action), objc.string(l[2]) });
            } else send(void, menu, "addItem:", .{send(Id, class("NSMenuItem"), "separatorItem", .{})});
        }
        const top = send(Id, bar, "addItemWithTitle:action:keyEquivalent:", .{ objc.string(m[0]), @as(?Sel, null), objc.string("") });
        send(void, top, "setSubmenu:", .{menu});
    }
    send(void, a, "setMainMenu:", .{bar});
}

/// Handle what happened to the windows. Waits up to `timeout_ms` for the
/// first, then sends every window a `tick`.
pub fn pump(timeout_ms: u32) void {
    const pool = objc.Pool.open();
    defer pool.close();
    var wait = timeout_ms;
    var it = windows;
    while (it) |w| : (it = w.link) {
        if (w.count == 0) w.ime_n = 0 else wait = 0;
        for (&w.timers) |*t| if (t.ms != 0) {
            wait = @min(wait, @as(u32, @intCast(@min(t.due -| now(), 1 << 30))));
        };
    }
    const a = app();
    const mode = objc.constant("NSDefaultRunLoopMode");
    while (true) {
        const until = if (wait == 0) send(Id, class("NSDate"), "distantPast", .{}) else send(Id, class("NSDate"), "dateWithTimeIntervalSinceNow:", .{@as(f64, float(wait)) / 1000});
        wait = 0;
        const e = send(Id, a, "nextEventMatchingMask:untilDate:inMode:dequeue:", .{ @as(usize, std.math.maxInt(usize)), until, mode, @as(objc.Bool, 1) });
        if (e == null) break;
        if (!direct(e)) send(void, a, "sendEvent:", .{e});
    }
    it = windows;
    while (it) |w| : (it = w.link) {
        if (w.waking.swap(0, .acq_rel) != 0) w.push(.wake);
        for (&w.timers) |*t| if (t.ms != 0 and t.due <= now()) {
            t.due = now() + t.ms;
            w.push(.{ .timer = t.id });
        };
        w.push(.{ .tick = now() });
    }
}

/// Keys with Command go to the window itself: the system would first look
/// for a menu, and never tells that they were let go. All but the system's.
fn direct(e: Id) bool {
    const kind = send(usize, e, "type", .{});
    if (kind != 10 and kind != 11) return false;
    const flags = send(usize, e, "modifierFlags", .{});
    if (flags & COMMAND == 0) return false;
    const w = ofWindow(send(Id, e, "window", .{})) orelse return false;
    if (send(Id, w.window, "attachedSheet", .{}) != null) return false;
    const k = keyOf(e, send(u16, e, "keyCode", .{}));
    if (flags & (SHIFT | CONTROL | OPTION) == 0) switch (k) {
        .q, .h => return false,
        .m => {
            if (kind == 10) w.minimize();
            return true;
        },
        else => {},
    };
    // (full screen)
    if (k == .f and flags & CONTROL != 0) {
        if (kind == 10) send(void, w.window, "toggleFullScreen:", .{null});
        return true;
    }
    w.key(e, kind == 10);
    return true;
}

pub fn now() u64 {
    return clock_gettime_nsec_np(8) / 1_000_000; // CLOCK_UPTIME_RAW
}
extern "c" fn clock_gettime_nsec_np(clock: c_uint) u64;

/// An event of no meaning that ends the waiting; from any thread.
fn post() void {
    const F = *const fn (*anyopaque, Sel, usize, objc.Point, usize, f64, isize, Id, c_short, isize, isize) callconv(.c) Id;
    const f = objc.entry(F);
    const e = f(class("NSEvent").?, objc.selector("otherEventWithType:location:modifierFlags:timestamp:windowNumber:context:subtype:data1:data2:"), 15, .{ .x = 0, .y = 0 }, 0, 0, 0, null, 0, 0, 0);
    if (e != null) send(void, app(), "postEvent:atStart:", .{ e, @as(objc.Bool, 0) });
}

// ── Our classes ─────────────────────────────────────────────────────────────

fn ofView(view: Id) ?*Window {
    var it = windows;
    while (it) |w| : (it = w.link) if (w.view == view) return w;
    return null;
}
fn ofWindow(window: Id) ?*Window {
    var it = windows;
    while (it) |w| : (it = w.link) if (window != null and w.window == window) return w;
    return null;
}

const View = struct {
    fn yes(_: Id, _: Sel) callconv(.c) objc.Bool {
        return 1;
    }
    fn yesTo(_: Id, _: Sel, _: Id) callconv(.c) objc.Bool {
        return 1;
    }
    fn nothingWith(_: Id, _: Sel, _: Id) callconv(.c) void {}
    fn moved(v: Id, _: Sel, e: Id) callconv(.c) void {
        if (ofView(v)) |w| w.moved(e);
    }
    fn exited(v: Id, _: Sel, _: Id) callconv(.c) void {
        const w = ofView(v) orelse return;
        w.inside = false;
        w.pointer(true);
        w.push(.mouse_leave);
    }
    fn leftDown(v: Id, _: Sel, e: Id) callconv(.c) void {
        if (ofView(v)) |w| w.pressed(e, .left);
    }
    fn leftUp(v: Id, _: Sel, e: Id) callconv(.c) void {
        if (ofView(v)) |w| w.released(e, .left);
    }
    fn rightDown(v: Id, _: Sel, e: Id) callconv(.c) void {
        if (ofView(v)) |w| w.pressed(e, .right);
    }
    fn rightUp(v: Id, _: Sel, e: Id) callconv(.c) void {
        if (ofView(v)) |w| w.released(e, .right);
    }
    fn other(e: Id) ?input.Button {
        return switch (send(isize, e, "buttonNumber", .{})) {
            2 => .middle,
            3 => .back,
            4 => .forward,
            else => null,
        };
    }
    fn otherDown(v: Id, _: Sel, e: Id) callconv(.c) void {
        if (ofView(v)) |w| w.pressed(e, other(e) orelse return);
    }
    fn otherUp(v: Id, _: Sel, e: Id) callconv(.c) void {
        if (ofView(v)) |w| w.released(e, other(e) orelse return);
    }
    fn wheel(v: Id, _: Sel, e: Id) callconv(.c) void {
        const w = ofView(v) orelse return;
        const p = w.whereIs(e);
        // A touchpad says points, of which a notch has about 40; a wheel
        // says lines, and the more the faster it turns.
        const fine = send(objc.Bool, e, "hasPreciseScrollingDeltas", .{}) != 0;
        const notch: f64 = if (fine) 40 else 1.5;
        const dx = send(f64, e, "scrollingDeltaX", .{}) / notch;
        const dy = send(f64, e, "scrollingDeltaY", .{}) / notch;
        if (dx == 0 and dy == 0) return;
        w.push(.{ .wheel = .{ .x = p.x, .y = p.y, .dx = @floatCast(-dx), .dy = @floatCast(dy), .mods = modsOf(e) } });
    }
    fn keyDown(v: Id, _: Sel, e: Id) callconv(.c) void {
        if (ofView(v)) |w| w.key(e, true);
    }
    fn keyUp(v: Id, _: Sel, e: Id) callconv(.c) void {
        if (ofView(v)) |w| w.key(e, false);
    }
    fn flagsChanged(v: Id, _: Sel, e: Id) callconv(.c) void {
        const w = ofView(v) orelse return;
        const flags = send(usize, e, "modifierFlags", .{});
        const k: input.Key, const bit: usize = switch (send(u16, e, "keyCode", .{})) {
            54, 55 => .{ .control, COMMAND },
            56, 60 => .{ .shift, SHIFT },
            58, 61 => .{ .alt, OPTION },
            59, 62 => .{ .super, CONTROL },
            57 => .{ .caps_lock, 1 << 16 },
            else => return,
        };
        const press = input.KeyPress{ .key = k, .mods = modsOf(e) };
        w.push(if (flags & bit != 0) .{ .key_down = press } else .{ .key_up = press });
    }

    // What an input method asks (NSTextInputClient).
    fn insertText(v: Id, _: Sel, s: Id, _: objc.Range) callconv(.c) void {
        const w = ofView(v) orelse return;
        const composed = w.marked > 0;
        w.marked = 0;
        if (composed) {
            if (w.keep(s)) |t| w.put(.{ .commit = .{ .at = t.at, .len = t.len } });
            w.put(.{ .preedit = .{ .at = 0, .len = 0, .cursor = 0 } });
            return;
        }
        const before = w.ime_n;
        const t = w.keep(s) orelse return;
        w.typed(w.ime[t.at..][0..t.len]);
        w.ime_n = before;
    }
    fn setMarked(v: Id, _: Sel, s: Id, selected: objc.Range, _: objc.Range) callconv(.c) void {
        const w = ofView(v) orelse return;
        const t = w.keep(s) orelse return;
        const text = w.ime[t.at..][0..t.len];
        w.marked = unitsOf(text);
        w.put(.{ .preedit = .{ .at = t.at, .len = t.len, .cursor = @intCast(bytesOf(text, selected.at)) } });
    }
    fn unmark(v: Id, _: Sel) callconv(.c) void {
        const w = ofView(v) orelse return;
        if (w.marked == 0) return;
        w.marked = 0;
        w.put(.{ .preedit = .{ .at = 0, .len = 0, .cursor = 0 } });
    }
    fn hasMarked(v: Id, _: Sel) callconv(.c) objc.Bool {
        const w = ofView(v) orelse return 0;
        return @intFromBool(w.marked > 0);
    }
    fn markedRange(v: Id, _: Sel) callconv(.c) objc.Range {
        const w = ofView(v) orelse return .{ .at = objc.not_found, .len = 0 };
        return if (w.marked > 0) .{ .at = 0, .len = w.marked } else .{ .at = objc.not_found, .len = 0 };
    }
    fn selectedRange(_: Id, _: Sel) callconv(.c) objc.Range {
        return .{ .at = 0, .len = 0 };
    }
    fn validAttributes(_: Id, _: Sel) callconv(.c) Id {
        return send(Id, class("NSArray"), "array", .{});
    }
    fn substring(_: Id, _: Sel, _: objc.Range, _: ?*objc.Range) callconv(.c) Id {
        return null;
    }
    fn indexAt(_: Id, _: Sel, _: objc.Point) callconv(.c) usize {
        return 0;
    }
    /// Where the caret is, on the screen.
    fn caret(v: Id, _: Sel, _: objc.Range, _: ?*objc.Range) callconv(.c) objc.Rect {
        const w = ofView(v) orelse return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        const r = w.ime_rect;
        const in = send(objc.Rect, w.view, "convertRect:toView:", .{ objc.Rect{ .x = r.x, .y = r.y, .w = r.w, .h = r.h }, null });
        return send(objc.Rect, w.window, "convertRectToScreen:", .{in});
    }
    /// A key that is no text. During a word it is still the input method's.
    fn command(_: Id, _: Sel, _: ?Sel) callconv(.c) void {}

    // Files dragged in.
    fn dragEntered(_: Id, _: Sel, _: Id) callconv(.c) usize {
        return 1; // (copy)
    }
    fn dropped(v: Id, _: Sel, info: Id) callconv(.c) objc.Bool {
        const w = ofView(v) orelse return 0;
        const p = send(objc.Point, v, "convertPoint:fromView:", .{ send(objc.Point, info, "draggingLocation", .{}), null });
        const from = send(Id, send(Id, info, "draggingPasteboard", .{}), "retain", .{});
        w.put(.{ .drop = .{ .board = from, .px = @floatCast(p.x), .py = @floatCast(p.y) } });
        return 1;
    }

    // What happens to the window.
    fn windowOf(note: Id) ?*Window {
        return ofWindow(send(Id, note, "object", .{}));
    }
    fn shouldClose(v: Id, _: Sel, _: Id) callconv(.c) objc.Bool {
        if (ofView(v)) |w| w.push(.close);
        return 0;
    }
    fn resized(_: Id, _: Sel, n: Id) callconv(.c) void {
        if (windowOf(n)) |w| w.sized();
    }
    fn otherScale(_: Id, _: Sel, n: Id) callconv(.c) void {
        const w = windowOf(n) orelse return;
        const before = w.scale;
        w.measure();
        if (w.scale != before) w.push(.{ .scale = w.scale });
        w.sized();
    }
    fn gotKeys(_: Id, _: Sel, n: Id) callconv(.c) void {
        const w = windowOf(n) orelse return;
        w.focused = true;
        w.placeButtons();
        w.push(.{ .focus = true });
    }
    fn lostKeys(_: Id, _: Sel, n: Id) callconv(.c) void {
        const w = windowOf(n) orelse return;
        w.focused = false;
        if (w.buttons.any()) {
            w.buttons = .{};
            w.push(.mouse_cancel);
        }
        w.push(.{ .focus = false });
    }
    fn small(_: Id, _: Sel, n: Id) callconv(.c) void {
        const w = windowOf(n) orelse return;
        w.minimized = true;
        w.push(.{ .minimized = true });
    }
    fn large(_: Id, _: Sel, n: Id) callconv(.c) void {
        const w = windowOf(n) orelse return;
        w.minimized = false;
        w.push(.{ .minimized = false });
    }
    fn visible(_: Id, _: Sel, n: Id) callconv(.c) void {
        if (windowOf(n)) |w| w.needs_paint = true;
    }
    fn draw(v: Id, _: Sel, _: objc.Rect) callconv(.c) void {
        if (ofView(v)) |w| w.needs_paint = true;
    }

    fn frame(v: Id, _: Sel, _: Id) callconv(.c) void {
        if (ofView(v)) |w| w.redraw();
    }
    fn pick(v: Id, _: Sel, item: Id) callconv(.c) void {
        const id: u16 = @truncate(@as(usize, @bitCast(send(isize, item, "tag", .{}))));
        if (picking) picked = id else if (ofView(v)) |w| w.push(.{ .menu = id });
    }
};

fn makeView() Id {
    const m = objc.Maker.begin("ZpmAppView", class("NSView"));
    m.add("isFlipped", &View.yes, "c@:");
    m.add("acceptsFirstResponder", &View.yes, "c@:");
    m.add("isOpaque", &View.yes, "c@:");
    m.add("acceptsFirstMouse:", &View.yesTo, "c@:@");
    m.add("mouseMoved:", &View.moved, "v@:@");
    m.add("mouseEntered:", &View.moved, "v@:@");
    m.add("mouseDragged:", &View.moved, "v@:@");
    m.add("rightMouseDragged:", &View.moved, "v@:@");
    m.add("otherMouseDragged:", &View.moved, "v@:@");
    m.add("mouseExited:", &View.exited, "v@:@");
    m.add("mouseDown:", &View.leftDown, "v@:@");
    m.add("mouseUp:", &View.leftUp, "v@:@");
    m.add("rightMouseDown:", &View.rightDown, "v@:@");
    m.add("rightMouseUp:", &View.rightUp, "v@:@");
    m.add("otherMouseDown:", &View.otherDown, "v@:@");
    m.add("otherMouseUp:", &View.otherUp, "v@:@");
    m.add("scrollWheel:", &View.wheel, "v@:@");
    m.add("keyDown:", &View.keyDown, "v@:@");
    m.add("keyUp:", &View.keyUp, "v@:@");
    m.add("flagsChanged:", &View.flagsChanged, "v@:@");
    m.add("drawRect:", &View.draw, "v@:{CGRect={CGPoint=dd}{CGSize=dd}}");
    m.protocol("NSTextInputClient");
    m.add("insertText:replacementRange:", &View.insertText, "v@:@{_NSRange=QQ}");
    m.add("setMarkedText:selectedRange:replacementRange:", &View.setMarked, "v@:@{_NSRange=QQ}{_NSRange=QQ}");
    m.add("unmarkText", &View.unmark, "v@:");
    m.add("hasMarkedText", &View.hasMarked, "c@:");
    m.add("markedRange", &View.markedRange, "{_NSRange=QQ}@:");
    m.add("selectedRange", &View.selectedRange, "{_NSRange=QQ}@:");
    m.add("validAttributesForMarkedText", &View.validAttributes, "@@:");
    m.add("attributedSubstringForProposedRange:actualRange:", &View.substring, "@@:{_NSRange=QQ}^{_NSRange=QQ}");
    m.add("characterIndexForPoint:", &View.indexAt, "Q@:{CGPoint=dd}");
    m.add("firstRectForCharacterRange:actualRange:", &View.caret, "{CGRect={CGPoint=dd}{CGSize=dd}}@:{_NSRange=QQ}^{_NSRange=QQ}");
    m.add("doCommandBySelector:", &View.command, "v@::");
    m.protocol("NSDraggingDestination");
    m.add("draggingEntered:", &View.dragEntered, "Q@:@");
    m.add("draggingUpdated:", &View.dragEntered, "Q@:@");
    m.add("prepareForDragOperation:", &View.yesTo, "c@:@");
    m.add("performDragOperation:", &View.dropped, "c@:@");
    m.protocol("NSWindowDelegate");
    m.add("windowShouldClose:", &View.shouldClose, "c@:@");
    m.add("windowDidResize:", &View.resized, "v@:@");
    m.add("windowDidEnterFullScreen:", &View.resized, "v@:@");
    m.add("windowDidExitFullScreen:", &View.resized, "v@:@");
    m.add("windowDidChangeBackingProperties:", &View.otherScale, "v@:@");
    m.add("windowDidBecomeKey:", &View.gotKeys, "v@:@");
    m.add("windowDidResignKey:", &View.lostKeys, "v@:@");
    m.add("windowDidMiniaturize:", &View.small, "v@:@");
    m.add("windowDidDeminiaturize:", &View.large, "v@:@");
    m.add("windowDidChangeOcclusionState:", &View.visible, "v@:@");
    m.add("zpmFrame:", &View.frame, "v@:@");
    m.add("zpmPick:", &View.pick, "v@:@");
    return m.register();
}

const Program = struct {
    /// Quitting is the program's to do, when its work is saved.
    fn terminate(_: Id, _: Sel, _: Id) callconv(.c) usize {
        // When the person logs out or turns the Mac off, a "not now" would stop
        // that. ('why?' is kAEQuitReason; 1 is NSTerminateNow.)
        const event = send(Id, send(Id, objc.class("NSAppleEventManager"), "sharedAppleEventManager", .{}), "currentAppleEvent", .{});
        if (send(Id, event, "attributeDescriptorForKeyword:", .{@as(u32, 0x7768793F)}) != null) return 1;
        quit_asked = true;
        if (oldest()) |w| w.push(.close);
        post();
        return 0;
    }
    /// A click on its picture in the Dock.
    fn reopen(_: Id, _: Sel, _: Id, _: objc.Bool) callconv(.c) objc.Bool {
        if (oldest()) |w| w.push(.tray);
        return 0;
    }
    fn stays(_: Id, _: Sel, _: Id) callconv(.c) objc.Bool {
        return 0;
    }
    /// The program's first window.
    fn oldest() ?*Window {
        var w = windows orelse return null;
        while (w.link) |n| w = n;
        return w;
    }
};

fn makeDelegate() Id {
    const m = objc.Maker.begin("ZpmAppDelegate", class("NSObject"));
    m.protocol("NSApplicationDelegate");
    m.add("applicationShouldTerminate:", &Program.terminate, "Q@:@");
    m.add("applicationShouldHandleReopen:hasVisibleWindows:", &Program.reopen, "c@:@c");
    m.add("applicationShouldTerminateAfterLastWindowClosed:", &Program.stays, "c@:@");
    m.add("applicationSupportsSecureRestorableState:", &View.yesTo, "c@:@");
    return m.register();
}

/// A block that does nothing, where the system insists on being given one.
fn nothing() Id {
    const Block = extern struct { isa: Id, flags: c_int, reserved: c_int = 0, run: *const anyopaque, about: *const [2]usize };
    const S = struct {
        const about = [2]usize{ 0, @sizeOf(Block) };
        var block: Block = undefined;
        fn run(_: Id, _: objc.Bool, _: Id) callconv(.c) void {}
    };
    // (global: never copied, never freed)
    const isa = objc.symbol(*anyopaque, "_NSConcreteGlobalBlock") orelse return null;
    S.block = .{ .isa = isa, .flags = 1 << 28, .run = @ptrCast(&S.run), .about = &S.about };
    return @ptrCast(&S.block);
}

// ── Pieces ──────────────────────────────────────────────────────────────────

const SHIFT: usize = 1 << 17;
const CONTROL: usize = 1 << 18;
const OPTION: usize = 1 << 19;
const COMMAND: usize = 1 << 20;

fn float(v: anytype) f64 {
    return @floatFromInt(v);
}
fn whole(v: f64) i32 {
    return @intFromFloat(@round(std.math.clamp(v, -1e6, 1e6)));
}

fn board() Id {
    return send(Id, class("NSPasteboard"), "generalPasteboard", .{});
}

/// Enough of the window's top on a screen to take hold of.
fn visibleOnScreen(r: objc.Rect) bool {
    const screens = send(Id, class("NSScreen"), "screens", .{});
    for (0..send(usize, screens, "count", .{})) |i| {
        const s = send(objc.Rect, send(Id, screens, "objectAtIndex:", .{i}), "visibleFrame", .{});
        const top = r.y + r.h;
        if (r.x + r.w - 40 > s.x and r.x + 40 < s.x + s.w and top - 40 < s.y + s.h and top - 8 > s.y) return true;
    }
    return false;
}

fn modsOf(e: Id) input.Mods {
    const flags = send(usize, e, "modifierFlags", .{});
    return .{
        .ctrl = flags & COMMAND != 0,
        .shift = flags & SHIFT != 0,
        .alt = flags & OPTION != 0,
        .super = flags & CONTROL != 0,
    };
}

/// The same wish under its name elsewhere (see the top).
fn asElsewhere(p: *input.KeyPress, flags: usize) void {
    const option = flags & OPTION != 0;
    const command = flags & COMMAND != 0;
    switch (p.key) {
        .left, .right => if (command) {
            p.mods.ctrl = false;
            p.key = if (p.key == .left) .home else .end;
        } else if (option) {
            p.mods.alt = false;
            p.mods.ctrl = true;
        },
        .up, .down => if (command) {
            p.key = if (p.key == .up) .home else .end;
        },
        .backspace, .delete => if (option and !command) {
            p.mods.alt = false;
            p.mods.ctrl = true;
        },
        else => if (option and !command and flags & CONTROL == 0 and types(p.key)) {
            p.mods.alt = false;
            p.mods.altgr = true;
        },
    }
}

fn types(k: input.Key) bool {
    const n = @intFromEnum(k);
    return (n >= @intFromEnum(input.Key.a) and n <= @intFromEnum(input.Key.@"9")) or (n >= @intFromEnum(input.Key.minus) and n <= @intFromEnum(input.Key.slash)) or k == .space;
}

/// Letters and digits by what they type without any other key, the rest by
/// where they are.
fn keyOf(e: Id, code: u16) input.Key {
    const place = placeOf(code);
    if (place == .unknown or !types(place) or place == .space) return place;
    var buf: [8]u8 = undefined;
    const s = objc.utf8(send(Id, e, "charactersByApplyingModifiers:", .{@as(usize, 0)}), &buf) orelse return place;
    if (s.len != 1) return place;
    return switch (s[0]) {
        'a'...'z' => @enumFromInt(@intFromEnum(input.Key.a) + s[0] - 'a'),
        '0'...'9' => @enumFromInt(@intFromEnum(input.Key.@"0") + s[0] - '0'),
        '-' => .minus,
        '=' => .equal,
        '[' => .left_bracket,
        ']' => .right_bracket,
        '\\' => .backslash,
        ';' => .semicolon,
        '\'' => .apostrophe,
        '`' => .grave,
        ',' => .comma,
        '.' => .period,
        '/' => .slash,
        else => place,
    };
}

/// The system's numbers for keys, on a US keyboard.
fn placeOf(code: u16) input.Key {
    return switch (code) {
        0 => .a,
        1 => .s,
        2 => .d,
        3 => .f,
        4 => .h,
        5 => .g,
        6 => .z,
        7 => .x,
        8 => .c,
        9 => .v,
        11 => .b,
        12 => .q,
        13 => .w,
        14 => .e,
        15 => .r,
        16 => .y,
        17 => .t,
        18 => .@"1",
        19 => .@"2",
        20 => .@"3",
        21 => .@"4",
        22 => .@"6",
        23 => .@"5",
        24 => .equal,
        25 => .@"9",
        26 => .@"7",
        27 => .minus,
        28 => .@"8",
        29 => .@"0",
        30 => .right_bracket,
        31 => .o,
        32 => .u,
        33 => .left_bracket,
        34 => .i,
        35 => .p,
        36 => .enter,
        37 => .l,
        38 => .j,
        39 => .apostrophe,
        40 => .k,
        41 => .semicolon,
        42, 10 => .backslash,
        43 => .comma,
        44 => .slash,
        45 => .n,
        46 => .m,
        47, 65 => .period,
        48 => .tab,
        49 => .space,
        50 => .grave,
        51 => .backspace,
        53 => .escape,
        67 => .pad_multiply,
        69 => .pad_add,
        75 => .pad_divide,
        76 => .pad_enter,
        78 => .pad_subtract,
        81 => .equal,
        82 => .@"0",
        83 => .@"1",
        84 => .@"2",
        85 => .@"3",
        86 => .@"4",
        87 => .@"5",
        88 => .@"6",
        89 => .@"7",
        91 => .@"8",
        92 => .@"9",
        96 => .f5,
        97 => .f6,
        98 => .f7,
        99 => .f3,
        100 => .f8,
        101 => .f9,
        103 => .f11,
        109 => .f10,
        111 => .f12,
        114 => .insert,
        115 => .home,
        116 => .page_up,
        117 => .delete,
        118 => .f4,
        119 => .end,
        120 => .f2,
        121 => .page_down,
        122 => .f1,
        123 => .left,
        124 => .right,
        125 => .down,
        126 => .up,
        else => .unknown,
    };
}

fn unitsOf(text: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const d = kit.unicode.decode(text, i);
        i += d.len;
        n += if (d.cp > 0xFFFF) 2 else 1;
    }
    return n;
}

/// Where the `units`th UTF-16 unit is in UTF-8.
fn bytesOf(text: []const u8, units: usize) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len and n < units) {
        const d = kit.unicode.decode(text, i);
        i += d.len;
        n += if (d.cp > 0xFFFF) 2 else 1;
    }
    return i;
}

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

fn pathOf(url: Id, out: []u8) Error![]const u8 {
    const p = send(?[*:0]const u8, url, "fileSystemRepresentation", .{}) orelse return error.DialogFailed;
    const s = std.mem.span(p);
    if (s.len > out.len) return error.TooLarge;
    @memcpy(out[0..s.len], s);
    return out[0..s.len];
}

fn pathsOf(list: Id, out: []u8, files: [][]const u8) Error![]const []const u8 {
    const n = send(usize, list, "count", .{});
    if (n > files.len) return error.TooLarge;
    var used: usize = 0;
    for (files[0..n], 0..) |*f, i| {
        f.* = try pathOf(send(Id, list, "objectAtIndex:", .{i}), out[used..]);
        used += f.len;
    }
    return files[0..n];
}

// ── Pictures ────────────────────────────────────────────────────────────────

const Graphics = struct {
    CGImageGetWidth: *const fn (Id) callconv(.c) usize,
    CGImageGetHeight: *const fn (Id) callconv(.c) usize,
    CGColorSpaceCreateDeviceRGB: *const fn () callconv(.c) Id,
    CGColorSpaceRelease: *const fn (Id) callconv(.c) void,
    CGBitmapContextCreate: *const fn (?*anyopaque, usize, usize, usize, usize, Id, u32) callconv(.c) Id,
    CGContextRelease: *const fn (Id) callconv(.c) void,
    CGContextDrawImage: *const fn (Id, objc.Rect, Id) callconv(.c) void,

    fn get() ?Graphics {
        if (!objc.framework("CoreGraphics")) return null;
        var g: Graphics = undefined;
        inline for (@typeInfo(Graphics).@"struct".field_names, @typeInfo(Graphics).@"struct".field_types) |name, F|
            @field(g, name) = objc.symbol(F, name) orelse return null;
        return g;
    }
};

/// The pasteboard's picture, autoreleased.
fn cgImage() Id {
    const reps = send(Id, class("NSBitmapImageRep"), "imageRepsWithPasteboard:", .{board()});
    if (send(usize, reps, "count", .{}) == 0) return null;
    return send(Id, send(Id, reps, "objectAtIndex:", .{@as(usize, 0)}), "CGImage", .{});
}

/// A picture object with a copy of straight RGBA. The caller releases it.
fn bitmap(rgba: []const u8, w: u32, h: u32) Error!Id {
    const F = *const fn (*anyopaque, Sel, ?*anyopaque, isize, isize, isize, isize, objc.Bool, objc.Bool, Id, usize, isize, isize) callconv(.c) Id;
    const made = send(Id, class("NSBitmapImageRep"), "alloc", .{}) orelse return error.BadPicture;
    // (alpha not multiplied in)
    const rep = objc.entry(F)(made, objc.selector("initWithBitmapDataPlanes:pixelsWide:pixelsHigh:bitsPerSample:samplesPerPixel:hasAlpha:isPlanar:colorSpaceName:bitmapFormat:bytesPerRow:bitsPerPixel:"), null, w, h, 8, 4, 1, 0, objc.constant("NSDeviceRGBColorSpace"), 2, @as(isize, w) * 4, 32) orelse return error.BadPicture;
    const p = send(?[*]u8, rep, "bitmapData", .{}) orelse {
        send(void, rep, "release", .{});
        return error.BadPicture;
    };
    @memcpy(p[0..rgba.len], rgba);
    return rep;
}

test "UTF-16 positions in UTF-8" {
    try std.testing.expectEqual(4, unitsOf("aé👋"));
    try std.testing.expectEqual(3, bytesOf("aé👋", 2));
    try std.testing.expectEqual(7, bytesOf("aé👋", 4));
}

test "keys as elsewhere" {
    var p = input.KeyPress{ .key = .left, .mods = .{ .ctrl = true } };
    asElsewhere(&p, COMMAND);
    try std.testing.expect(p.is(.{}, .home));
    p = .{ .key = .left, .mods = .{ .alt = true, .shift = true } };
    asElsewhere(&p, OPTION | SHIFT);
    try std.testing.expect(p.is(.{ .ctrl = true, .shift = true }, .left));
    p = .{ .key = .l, .mods = .{ .alt = true } };
    asElsewhere(&p, OPTION);
    try std.testing.expect(p.is(.{ .altgr = true }, .l));
}
