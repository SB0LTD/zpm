//! The immediate-mode context every widget works in. A frame:
//!
//!     var rest: []const Event = events;
//!     while (true) {
//!         rest = ui.begin(&list, &text, rest, now_ms, &theme);
//!         draw(&state, &ui, ui.window);
//!         const out = try ui.end();   // cursor, clipboard, when to draw next
//!         if (rest.len == 0) break;
//!     }
//!
//! `begin` takes events up to and including the first one that can change
//! what is on screen (a click, Enter, Tab, a paste ...) and returns those it
//! left, so nothing in one batch acts on a page that no longer looks so.
//!
//! Widgets do not return errors: the first failure (a full display list, a
//! full store) is kept and `end` returns it. What a pointer event hits is
//! decided by what the previous frame showed there.
//!
//! No globals and no system calls: two windows are two `Ui` values.

const std = @import("std");
const canvas = @import("../canvas.sig");
const text = @import("../text.sig");
const input = @import("../input.sig");
const themes = @import("theme.sig");
const icons = @import("icons.sig");

pub const Rect = canvas.Rect;
pub const Vec2 = canvas.Vec2;
pub const Color = canvas.Color;
pub const Event = input.Event;
pub const Key = input.Key;
pub const Mods = input.Mods;
pub const Shortcut = input.Shortcut;
pub const Theme = themes.Theme;
pub const Tone = themes.Tone;
pub const TextStyle = themes.TextStyle;
pub const Icon = icons.Icon;

/// A widget: the hash of its path ("sidebar/chats/17"). 0 is no widget.
pub const Id = u64;

pub const Error = text.Error || error{
    /// More widgets, or more of their text, than one frame holds.
    ElementsFull,
    /// The id-keyed store has no free slot.
    StateFull,
    /// A path of nested keys longer than MAX_PATH.
    PathTooLong,
    TooManyOverlays,
};

pub const Role = enum {
    text, heading, button, link, toggle, checkbox, radio, tab, slider, stepper,
    text_field, text_area, search, select, combobox, option, menu, menu_item,
    dialog, sheet, popover, tooltip, toast, progress, image, list, list_item,
    table, column_header, row, tree, tree_item, scrollbar, splitter, card,
    chart, drop_zone, group, status, picker,
};

/// One thing on screen, for tests and for screen readers. Strings hold until
/// the next `begin`.
pub const Element = struct {
    id: Id,
    /// The keys that lead to it, joined with "/".
    path: []const u8,
    role: Role,
    label: []const u8,
    value: []const u8,
    /// Why it is disabled, or what is wrong with its content.
    note: []const u8,
    rect: Rect,
    /// Some of it is inside the window and its scroll areas.
    visible: bool,
    enabled: bool,
    focused: bool,
    selected: bool,
    checked: ?bool,
    expanded: ?bool,
    layer: u8,
    /// Of the canvas: what it moves with when the window is turned round.
    island: u16 = 0,
};

/// Same names and order as app_window.Cursor: convert with @enumFromInt.
pub const Cursor = enum { arrow, text, hand, resize_h, resize_v, resize_nwse, resize_nesw, move, wait, busy, cross, forbidden, none };

/// What the application does after a frame.
pub const Output = struct {
    cursor: Cursor = .arrow,
    /// Draw again at this time (ms); null: only when something happens.
    next_ms: ?u64 = null,
    /// Put this on the clipboard. Holds until the next `begin`.
    copy: ?[]const u8 = null,
    /// "Paste" was chosen in a menu: read the clipboard and send `.paste`.
    want_paste: bool = false,
    /// Where typed text goes, for the input method's window; null: turn the
    /// input method off.
    ime: ?Rect = null,
};

pub const MAX_ELEMENTS = 4096;
pub const MAX_CHARS = 512 * 1024;
pub const MAX_PATH = 512;
pub const MAX_BATCH = 256;
pub const MAX_OVERLAYS = 12;
pub const STATE_SLOTS = 4096;
/// Bytes of state one widget can keep under one name.
pub const STATE_SIZE = 96;
const PROBE = 24;
/// The layers of toasts and of the tooltip, above all overlays.
const TOP = 100;
const TIP = 200;

const Slot = struct { data: [STATE_SIZE]u8 align(16) = undefined, key: u64 = 0, frame: u32 = 0 };

const Hit = struct {
    id: Id,
    rect: Rect,
    layer: u8,
    kind: Kind,
    enabled: bool = true,
    focus: FocusBy = .clear,
    /// Of a scroll area: where it can still go (up, down, left, right).
    ways: [4]bool = @splat(false),

    const Kind = enum { widget, block, backdrop, scroll };
};
const FocusBy = enum { take, keep, clear };

const Overlay = struct {
    id: Id,
    anchor: Id,
    prev_focus: Id,
    prev_ring: bool,
    opened_ms: u64,
    opened_frame: u32,
    seen: u32 = 0,
    modal: bool = false,
    trap: bool = true,
    outside: bool = true,
    escape: bool = true,
    closing: bool = false,
    restore: bool = true,
    settled: bool = false,
};

const Stop = struct { id: Id, layer: u8, last: bool = false };
const Segment = struct { start: usize, end: usize, layer: u8 };
const Saved = struct { layer: u8, alpha: f32, alpha_depth: usize, isle: ?Isle = null, number: u16 = 0 };
/// From where to where a part reaches that is not turned round.
const Isle = struct { a: f32, b: f32 };

pub const Spec = struct {
    role: Role = .button,
    label: []const u8 = "",
    value: []const u8 = "",
    /// Not null: the widget is off, and this says why (shown on hover).
    disabled: ?[]const u8 = null,
    tip: []const u8 = "",
    note: []const u8 = "",
    /// tab: a tab stop; stop: a tab stop that a click does not focus; click:
    /// only a click focuses it; keep: a click leaves the focus where it is;
    /// none: a click takes the focus away.
    focus: enum { tab, stop, click, keep, none } = .tab,
    /// Enter and Space act as a click while focused.
    activate: bool = true,
    selected: bool = false,
    checked: ?bool = null,
    expanded: ?bool = null,
    cursor: Cursor = .hand,
};

/// What happened to a widget this frame.
pub const Inter = struct {
    id: Id = 0,
    rect: Rect = .{},
    /// Some of it shows: worth drawing.
    visible: bool = true,
    enabled: bool = true,
    hover: bool = false,
    /// The button is down on it (also while the pointer has left it).
    held: bool = false,
    /// The button went down on it this frame.
    pressed: bool = false,
    /// Clicked, or activated by the keyboard.
    clicked: bool = false,
    by_key: bool = false,
    /// 1 for a click, 2 for a double click.
    clicks: u8 = 0,
    right_clicked: bool = false,
    focused: bool = false,
    /// Draw the focus ring (focused, and the keyboard is in use).
    ring: bool = false,

    pub fn look(i: Inter) Theme.Look {
        if (!i.enabled) return .disabled;
        if (i.held and i.hover) return .pressed;
        return if (i.hover) .hover else .idle;
    }
};

pub const Anim = struct { from: f32, to: f32, start: u64, ms: u32 };

pub const Spell = struct { ctx: *anyopaque, wrong: *const fn (ctx: *anyopaque, str: []const u8) []const [2]u32 };

/// About 1.4 MB: keep it in static storage and call `init`.
pub const Ui = struct {
    // The frame.
    list: *canvas.List,
    sys: *text.System,
    theme: *const Theme,
    now: u64,
    /// Set by the application: which bytes of a text are spelled wrong, in
    /// order. Asked for the text area that has the focus.
    spell: ?Spell = null,
    /// Set by the application: the interface is for a language written from
    /// right to left. Pages are drawn as ever, from left to right; `end`
    /// turns the finished window round, and `begin` the pointer to match.
    /// Whatever must keep its left and right (a picture that is painted on,
    /// a curve, code) is drawn inside `island`.
    mirror: bool,
    isle: ?Isle,
    turned_events: [MAX_BATCH]Event,
    /// Milliseconds since the frame before, at most 100.
    dt: f32,
    frame: u32,
    window: Rect,
    events: []const Event,
    used: [MAX_BATCH]bool,
    out: Output,
    failure: ?Error,
    /// The path of a widget whose key was used twice in the last frame.
    duplicate: ?[]const u8,

    // The pointer.
    mouse: Vec2,
    mouse_in: bool,
    mods: Mods,
    hot: Id,
    hot_layer: u8,
    /// The widget the button went down on; it has the pointer until release.
    active: Id,
    active_right: Id,
    press_at: Vec2,
    pressed: Id,
    clicked: Id,
    right_clicked: Id,
    clicks: u8,
    /// Buttons were taken away: drags end without acting.
    cancelled: Id,
    wheel_id: Id,
    wheel: Vec2,
    dropped: ?input.Drop,

    // The keyboard.
    focus: Id,
    /// The keyboard is in use: show the focus ring.
    keyboard: bool,
    window_focused: bool,
    focus_layer: u8,
    focus_seen: bool,
    focus_frame: u32,
    /// The focus was moved by a key: scroll areas show it.
    reveal: bool,
    reveal_next: bool,
    /// The focused widget edits text (it keeps its editing keys).
    editing: bool,
    editing_now: bool,
    eat_space: bool,

    // What this and the last frame showed.
    hits: [2][MAX_ELEMENTS]Hit,
    n_hits: [2]usize,
    side: u1,
    elements_buf: [MAX_ELEMENTS]Element,
    n_elements: usize,
    order: [MAX_ELEMENTS]Stop,
    n_order: usize,
    seen: [2 * MAX_ELEMENTS]struct { id: Id, frame: u32 },
    chars: [MAX_CHARS]u8,
    n_chars: usize,

    // Paths.
    path: [MAX_PATH]u8,
    path_len: usize,
    depth: usize,

    // Overlays.
    overlays: [MAX_OVERLAYS]Overlay,
    n_overlays: usize,
    layer: u8,
    saved: [MAX_OVERLAYS + 2]Saved,
    n_saved: usize,
    segments: [128]Segment,
    n_segments: usize,

    // The tooltip.
    tip: ?struct { text: []const u8, rect: Rect },
    tip_id: Id,
    tip_since: u64,
    tip_last: u64,
    tip_hide: Id,
    tip_wanted: bool,

    // Dragging a payload between widgets (drag.sig).
    cargo: ?Cargo,

    slots: [STATE_SLOTS]Slot,
    spill: [STATE_SIZE]u8 align(16),

    // The one number being typed (slider.sig).
    number: @import("edit.sig").EditBuf(48),
    number_idle: @import("edit.sig").EditBuf(48),
    number_id: Id,

    // Text an input method is composing in the field `preedit_id`.
    preedit: [512]u8,
    preedit_len: usize,
    preedit_caret: usize,
    preedit_id: Id,

    pub const Cargo = struct { source: Id, kind: u32, payload: u64, label: [64]u8, label_len: u8 };

    pub fn init(ui: *Ui) void {
        ui.* = undefined;
        ui.now = 0;
        ui.spell = null;
        ui.mirror = false;
        ui.isle = null;
        ui.frame = 0;
        ui.failure = null;
        ui.duplicate = null;
        ui.mouse = .{ .x = -1, .y = -1 };
        ui.mouse_in = false;
        ui.mods = .{};
        ui.hot = 0;
        ui.hot_layer = 0;
        ui.active = 0;
        ui.active_right = 0;
        ui.press_at = .{ .x = 0, .y = 0 };
        ui.focus = 0;
        ui.keyboard = false;
        ui.window_focused = true;
        ui.focus_layer = 0;
        ui.focus_seen = false;
        ui.focus_frame = 0;
        ui.reveal = false;
        ui.reveal_next = false;
        ui.editing = false;
        ui.editing_now = false;
        ui.eat_space = false;
        ui.n_hits = .{ 0, 0 };
        ui.side = 0;
        ui.n_elements = 0;
        ui.n_order = 0;
        ui.n_chars = 0;
        ui.n_overlays = 0;
        ui.tip = null;
        ui.tip_id = 0;
        ui.tip_since = 0;
        ui.tip_last = 0;
        ui.tip_hide = 0;
        ui.cargo = null;
        ui.number = .{};
        ui.number_idle = .{};
        ui.number_id = 0;
        ui.preedit_len = 0;
        ui.preedit_id = 0;
        for (&ui.seen) |*s| s.* = .{ .id = 0, .frame = 0 };
        for (&ui.slots) |*s| {
            s.key = 0;
            s.frame = 0;
        }
    }

    // ── The frame ───────────────────────────────────────────────────────────

    /// Start a frame; the list must have begun. Returns the events not taken:
    /// draw again with them.
    pub fn begin(ui: *Ui, list: *canvas.List, sys: *text.System, events: []const Event, now: u64, theme: *const Theme) []const Event {
        var n: usize = 0;
        while (n < events.len and n < MAX_BATCH) {
            n += 1;
            if (endsBatch(events[n - 1])) break;
        }
        const size = list.size();
        ui.list = list;
        ui.sys = sys;
        ui.theme = theme;
        ui.dt = if (ui.frame == 0 or now < ui.now) 0 else @floatFromInt(@min(100, now - ui.now));
        ui.now = now;
        ui.frame +%= 1;
        ui.window = Rect.init(0, 0, size.x, size.y);
        ui.isle = null;
        list.mirror = ui.mirror;
        sys.turned = ui.mirror;
        ui.events = if (ui.mirror) ui.turnEvents(events[0..n]) else events[0..n];
        ui.used = @splat(false);
        ui.out = .{};
        ui.failure = null;
        ui.duplicate = null;
        ui.pressed = 0;
        ui.clicked = 0;
        ui.right_clicked = 0;
        ui.cancelled = 0;
        ui.clicks = 0;
        ui.wheel_id = 0;
        ui.wheel = .{ .x = 0, .y = 0 };
        ui.dropped = null;
        ui.n_elements = 0;
        ui.n_order = 0;
        ui.n_chars = 0;
        ui.path_len = 0;
        ui.depth = 0;
        ui.layer = 0;
        ui.n_saved = 0;
        ui.segments[0] = .{ .start = 0, .end = 0, .layer = 0 };
        ui.n_segments = 1;
        ui.focus_seen = false;
        ui.reveal = ui.reveal_next;
        ui.reveal_next = false;
        ui.editing = ui.editing_now;
        ui.editing_now = false;
        ui.tip = null;
        ui.tip_wanted = false;
        for (ui.events, 0..) |e, i| ui.take(e, i);
        ui.point();
        return events[n..];
    }

    fn turnEvents(ui: *Ui, events: []const Event) []const Event {
        for (events, ui.turned_events[0..events.len]) |e, *o| {
            o.* = e;
            switch (o.*) {
                inline .mouse_move, .mouse_down, .mouse_up, .drop => |*m| m.x = ui.window.w - m.x,
                .wheel => |*m| {
                    m.x = ui.window.w - m.x;
                    m.dx = -m.dx;
                },
                else => {},
            }
        }
        return ui.turned_events[0..events.len];
    }

    /// What is drawn in `r` until `mainland` keeps its left and right when
    /// the window is turned round, and the pointer is given for it. Nothing
    /// happens unless it is turned, and inside another one.
    pub fn island(ui: *Ui, r: Rect) bool {
        if (!ui.mirror or ui.isle != null or !ui.list.enterIsland(r.x, r.w)) return false;
        ui.isle = .{ .a = r.x, .b = r.right() };
        ui.sys.turned = false;
        ui.turnPointer(ui.isle.?);
        return true;
    }
    pub fn mainland(ui: *Ui, entered: bool) void {
        if (!entered) return;
        ui.turnPointer(ui.isle.?);
        ui.isle = null;
        ui.sys.turned = true;
        ui.list.leaveIsland(true);
    }
    fn turnPointer(ui: *Ui, i: Isle) void {
        ui.mouse.x = i.a + i.b - ui.mouse.x;
        ui.press_at.x = i.a + i.b - ui.press_at.x;
    }
    /// The x of an event, as the island that is drawn on now has it.
    pub fn inner(ui: *const Ui, x: f32) f32 {
        return if (ui.isle) |i| i.a + i.b - x else x;
    }
    /// A place on the island as the rest of the window has it.
    pub fn outward(ui: *const Ui, r: Rect) Rect {
        const i = ui.isle orelse return r;
        return Rect.init(i.a + i.b - r.right(), r.y, r.w, r.h);
    }
    /// The same for a menu or a popover that was opened from an island and
    /// is drawn above it.
    pub fn anchorOf(ui: *const Ui, r: Rect) Rect {
        if (ui.isle != null or ui.n_saved == 0) return r;
        const i = ui.saved[ui.n_saved - 1].isle orelse return r;
        return Rect.init(i.a + i.b - r.right(), r.y, r.w, r.h);
    }
    /// The window from right to left: what was drawn, the elements, where
    /// typed text goes, and the arrow.
    fn turnRound(ui: *Ui) void {
        const l = ui.list;
        for (ui.elements_buf[0..ui.n_elements]) |*e| {
            if (e.island != 0) e.rect.x += l.driftOf(e.island) / l.scale else e.rect.x = ui.window.w - e.rect.right();
        }
        if (ui.out.ime) |*r| r.x = ui.window.w - r.right();
        ui.out.cursor = switch (ui.out.cursor) {
            .resize_nwse => .resize_nesw,
            .resize_nesw => .resize_nwse,
            else => |c| c,
        };
        l.turnRound();
        ui.sys.turned = false;
    }

    fn endsBatch(e: Event) bool {
        return switch (e) {
            .mouse_down, .mouse_up, .mouse_cancel, .paste, .paste_files, .paste_image, .drop, .resize, .scale => true,
            .key_down => |p| switch (p.key) {
                .enter, .pad_enter, .escape, .tab, .space, .menu => true,
                .left, .right, .up, .down, .home, .end, .page_up, .page_down, .backspace, .delete => p.mods.alt,
                .shift, .control, .alt, .super => false,
                .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => true,
                else => p.mods.ctrl or p.mods.alt or p.mods.super,
            },
            else => false,
        };
    }

    fn take(ui: *Ui, e: Event, i: usize) void {
        switch (e) {
            .mouse_move => |m| {
                ui.mouse = .{ .x = m.x, .y = m.y };
                ui.mouse_in = true;
                ui.mods = m.mods;
            },
            .mouse_leave => ui.mouse_in = false,
            .mouse_down => |m| ui.down(m),
            .mouse_up => |m| {
                ui.mouse = .{ .x = m.x, .y = m.y };
                ui.mods = m.mods;
                const hit = ui.hitAt(m.x, m.y);
                const on: Id = if (hit != null and hit.?.kind == .widget and hit.?.enabled) hit.?.id else 0;
                if (m.button == .left and ui.active != 0) {
                    // (the end of a drag is not a click)
                    if (on == ui.active and ui.cargo == null) ui.clicked = on;
                    ui.active = 0;
                    ui.clicks = m.clicks;
                }
                if (m.button == .right) {
                    if (on == ui.active_right) ui.right_clicked = on;
                    ui.active_right = 0;
                }
            },
            .mouse_cancel => {
                ui.cancelled = ui.active;
                ui.active = 0;
                ui.active_right = 0;
            },
            .wheel => |w| {
                ui.mouse = .{ .x = w.x, .y = w.y };
                ui.mouse_in = true;
                ui.mods = w.mods;
                ui.turn(w);
            },
            .key_down => |p| {
                ui.mods = p.mods;
                ui.eat_space = false;
            },
            .key_up => |p| ui.mods = p.mods,
            .text => |s| if (ui.eat_space) {
                ui.eat_space = false;
                if (std.mem.eql(u8, s, " ")) ui.used[i] = true;
            },
            .focus => |on| {
                ui.window_focused = on;
                if (!on) {
                    ui.cancelled = ui.active;
                    ui.active = 0;
                }
            },
            .drop => |d| {
                ui.mouse = .{ .x = d.x, .y = d.y };
                ui.mouse_in = true;
                ui.dropped = d;
            },
            else => {},
        }
    }

    fn down(ui: *Ui, m: input.MouseButton) void {
        ui.mouse = .{ .x = m.x, .y = m.y };
        ui.mouse_in = true;
        ui.mods = m.mods;
        ui.press_at = ui.mouse;
        ui.clicks = m.clicks;
        ui.keyboard = false;
        const hit = if (ui.hitAt(m.x, m.y)) |h| h.* else Hit{ .id = 0, .rect = .{}, .layer = 0, .kind = .block };
        // (a click on what is off shows why at once)
        if (hit.enabled) ui.tip_hide = hit.id;
        // A click beside popups closes them (their own anchor toggles them).
        var k = ui.n_overlays;
        while (k > 0) : (k -= 1) {
            const o = &ui.overlays[k - 1];
            const inside = hit.layer >= k and !(hit.layer == k and hit.kind == .backdrop);
            if (hit.layer == TOP) break;
            if (inside or !o.outside or (hit.id != 0 and hit.id == o.anchor)) break;
            o.closing = true;
            // (a backdrop click acts on nothing below: the focus goes back)
            o.restore = hit.kind == .backdrop;
        }
        if (hit.kind == .backdrop) return;
        const on = hit.kind == .widget and hit.enabled;
        switch (hit.focus) {
            .take => if (on) ui.setFocusNow(hit.id),
            .keep => {},
            .clear => ui.focus = 0,
        }
        if (!on) return;
        switch (m.button) {
            .left => {
                ui.active = hit.id;
                ui.pressed = hit.id;
            },
            .right => ui.active_right = hit.id,
            else => {},
        }
    }

    fn turn(ui: *Ui, w: input.Wheel) void {
        const top = ui.hitAt(w.x, w.y);
        const layer = if (top) |t| t.layer else 0;
        const h = &ui.hits[ui.side ^ 1];
        const dx = if (w.mods.shift and w.dx == 0) w.dy else w.dx;
        const dy = if (w.mods.shift and w.dx == 0) 0 else w.dy;
        // (an area is entered when it ends: the innermost comes first)
        for (h[0..ui.n_hits[ui.side ^ 1]]) |*s| {
            if (s.kind != .scroll or s.layer != layer or !s.rect.contains(w.x, w.y)) continue;
            if (!((dy > 0 and s.ways[0]) or (dy < 0 and s.ways[1]) or (dx > 0 and s.ways[2]) or (dx < 0 and s.ways[3]))) continue;
            if (ui.wheel_id != s.id) ui.wheel = .{ .x = 0, .y = 0 };
            ui.wheel_id = s.id;
            ui.wheel.x += dx;
            ui.wheel.y += dy;
            return;
        }
    }

    /// What the last frame showed at a point: the highest layer, and in it
    /// the last drawn.
    fn hitAt(ui: *const Ui, x: f32, y: f32) ?*const Hit {
        const h = &ui.hits[ui.side ^ 1];
        var best: ?*const Hit = null;
        for (h[0..ui.n_hits[ui.side ^ 1]]) |*s| {
            if (s.kind == .scroll or !s.rect.contains(x, y)) continue;
            if (best == null or s.layer >= best.?.layer) best = s;
        }
        return best;
    }

    fn point(ui: *Ui) void {
        ui.hot = 0;
        ui.hot_layer = 0;
        if (!ui.mouse_in and ui.active == 0) return;
        if (ui.hitAt(ui.mouse.x, ui.mouse.y)) |h| {
            ui.hot_layer = h.layer;
            if (h.kind == .widget) ui.hot = h.id;
        }
        if (ui.active != 0 and ui.hot != ui.active) ui.hot = 0;
    }

    /// Finish the frame: tooltip, Tab and Escape, overlays into place.
    pub fn end(ui: *Ui) Error!Output {
        if (ui.cargo != null) @import("drag.sig").finish(ui);
        ui.drawTip();
        ui.sortStops();
        ui.leaveKeys();
        ui.settleOverlays();
        if (ui.focus != 0 and !ui.focus_seen and ui.focus_frame != ui.frame) ui.focus = 0;
        ui.segments[ui.n_segments - 1].end = ui.list.n_cmds;
        ui.stack();
        if (ui.mirror) ui.turnRound();
        ui.side ^= 1;
        ui.n_hits[ui.side] = 0;
        if (ui.failure) |e| return e;
        if (ui.depth != 0 or ui.n_saved != 0) return error.Unbalanced;
        try ui.list.end();
        return ui.out;
    }

    /// Move the commands of each layer above those of the layers below it.
    fn stack(ui: *Ui) void {
        const cmds = ui.list.cmds;
        const segs = ui.segments[0..ui.n_segments];
        for (1..segs.len) |i| {
            const s = segs[i];
            var j = i;
            while (j > 0 and segs[j - 1].layer > s.layer) j -= 1;
            if (j == i) continue;
            const from = segs[j].start;
            const len = s.end - s.start;
            std.mem.rotate(canvas.Cmd, cmds[from..s.end], s.start - from);
            var k = i;
            while (k > j) : (k -= 1) {
                segs[k] = segs[k - 1];
                segs[k].start += len;
                segs[k].end += len;
            }
            segs[j] = .{ .start = from, .end = from + len, .layer = s.layer };
        }
    }

    /// Keep the first failure; `end` returns it.
    pub fn fail(ui: *Ui, e: Error) void {
        if (ui.failure == null) ui.failure = e;
    }

    /// Run a drawing call of the canvas or the text layer.
    pub fn ok(ui: *Ui, result: anytype) void {
        _ = result catch |e| ui.fail(e);
    }

    /// Draw another frame soon: something moves.
    pub fn again(ui: *Ui) void {
        ui.wakeAt(ui.now);
    }

    pub fn wakeAt(ui: *Ui, ms: u64) void {
        ui.out.next_ms = @min(ui.out.next_ms orelse ms, ms);
    }

    pub fn copyText(ui: *Ui, s: []const u8) void {
        ui.out.copy = s;
    }

    // ── Paths and ids ───────────────────────────────────────────────────────

    /// The id of a path from the top: what a widget drawn with these pushes
    /// and key gets.
    pub fn idOf(path: []const u8) Id {
        return std.hash.Wyhash.hash(0, path) | 1;
    }

    fn join(ui: *Ui, key: []const u8) []const u8 {
        const slash = @intFromBool(ui.path_len > 0);
        const n = ui.path_len + slash + key.len;
        if (n > MAX_PATH) {
            ui.fail(error.PathTooLong);
            return ui.path[0..ui.path_len];
        }
        if (slash == 1) ui.path[ui.path_len] = '/';
        @memcpy(ui.path[n - key.len ..][0..key.len], key);
        return ui.path[0..n];
    }

    /// The id `key` has here.
    pub fn id(ui: *Ui, key: []const u8) Id {
        return idOf(ui.join(key));
    }

    /// Keys until `pop` are inside `key`.
    pub fn push(ui: *Ui, key: []const u8) void {
        ui.path_len = ui.join(key).len;
        ui.depth += 1;
    }

    /// `push` of a number: the rows of a list. Prefer a number that stays
    /// with the thing (its database id) to its position.
    pub fn pushIndex(ui: *Ui, n: u64) void {
        var buf: [20]u8 = undefined;
        ui.push(std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable);
    }

    pub fn pop(ui: *Ui) void {
        if (ui.depth == 0) return ui.fail(error.Unbalanced);
        ui.depth -= 1;
        ui.path_len = if (ui.depth == 0) 0 else std.mem.lastIndexOfScalar(u8, ui.path[0..ui.path_len], '/') orelse 0;
    }

    // ── State that outlives a frame ─────────────────────────────────────────

    /// A small value kept for widget `id` under `name`, made from `first`
    /// the first time. Unused values go when room is needed; when all are in
    /// use the frame fails with StateFull. For anything that must last (text,
    /// a scroll position to come back to) use a struct of your own.
    pub fn keep(ui: *Ui, which: Id, comptime name: []const u8, comptime T: type, first: T) *T {
        comptime std.debug.assert(@sizeOf(T) <= STATE_SIZE and @alignOf(T) <= 16);
        const key = (which ^ comptime std.hash.Wyhash.hash(1, name)) | 1;
        const start: usize = @intCast((key *% 0x9E37_79B9_7F4A_7C15) >> 52);
        var free: ?*Slot = null;
        for (0..PROBE) |k| {
            const s = &ui.slots[(start + k) % STATE_SLOTS];
            if (s.key == key) {
                s.frame = ui.frame;
                return @ptrCast(@alignCast(&s.data));
            }
            const idle = s.key == 0 or ui.frame -% s.frame > 1;
            if (idle and (free == null or (free.?.key != 0 and (s.key == 0 or s.frame < free.?.frame)))) free = s;
        }
        const data: *T = if (free) |s| blk: {
            s.key = key;
            s.frame = ui.frame;
            break :blk @ptrCast(@alignCast(&s.data));
        } else blk: {
            ui.fail(error.StateFull);
            break :blk @ptrCast(@alignCast(&ui.spill));
        };
        data.* = first;
        return data;
    }

    /// `target`, reached smoothly over `ms` whenever it changes.
    pub fn ease(ui: *Ui, which: Id, comptime name: []const u8, target: f32, ms: u32) f32 {
        const a = ui.keep(which, name, Anim, .{ .from = target, .to = target, .start = 0, .ms = ms });
        if (!ui.theme.motion) {
            a.* = .{ .from = target, .to = target, .start = 0, .ms = ms };
            return target;
        }
        if (a.to != target) a.* = .{ .from = ui.at(a), .to = target, .start = ui.now, .ms = ms };
        return ui.at(a);
    }

    fn at(ui: *Ui, a: *const Anim) f32 {
        const t = ui.progressOf(a.start, a.ms);
        if (t >= 1) return a.to;
        ui.again();
        return a.from + (a.to - a.from) * t;
    }

    /// 0 to 1 over `ms` from `start`, slowing down at the end.
    pub fn progressOf(ui: *const Ui, start: u64, ms: u32) f32 {
        if (ui.now >= start + ms or !ui.theme.motion) return 1;
        const t = @as(f32, @floatFromInt(ui.now -| start)) / @as(f32, @floatFromInt(@max(1, ms)));
        return 1 - (1 - t) * (1 - t) * (1 - t);
    }

    // ── Widgets ─────────────────────────────────────────────────────────────

    /// Register a widget over `rect` and say what happened to it. Every
    /// interactive widget starts with this; so do your own.
    pub fn interact(ui: *Ui, rect: Rect, key: []const u8, spec: Spec) Inter {
        const path = ui.join(key);
        const me = idOf(path);
        const clip = ui.list.clipRect();
        const seen_part = rect.intersect(clip);
        const visible = seen_part.w > 0 and seen_part.h > 0;
        const enabled = spec.disabled == null;
        ui.unique(me, path);
        ui.addHit(.{
            .id = me,
            .rect = seen_part,
            .layer = ui.layer,
            .kind = .widget,
            .enabled = enabled,
            .focus = switch (spec.focus) {
                .tab, .click => .take,
                .keep, .stop => .keep,
                .none => .clear,
            },
        });
        if (enabled and (spec.focus == .tab or spec.focus == .stop)) ui.addStop(me);
        if (ui.focus == me) {
            if (enabled) {
                ui.focus_seen = true;
                ui.focus_layer = ui.layer;
            } else ui.focus = 0;
        }
        const focused = ui.focus == me;
        var r = Inter{
            .id = me,
            .rect = rect,
            .visible = visible,
            .enabled = enabled,
            .hover = ui.hot == me and ui.mouse_in,
            .held = enabled and ui.active == me,
            .pressed = enabled and ui.pressed == me,
            .clicked = enabled and ui.clicked == me,
            .by_key = false,
            .clicks = ui.clicks,
            .right_clicked = enabled and ui.right_clicked == me,
            .focused = focused,
            .ring = focused and ui.keyboard and ui.window_focused,
        };
        if (focused and spec.activate and (ui.press(me, .enter) or ui.press(me, .pad_enter) or ui.keySpace(me))) {
            r.clicked = true;
            r.by_key = true;
            r.clicks = 1;
        }
        if (r.hover or r.held) ui.out.cursor = if (enabled) spec.cursor else .forbidden;
        ui.wantTip(r, rect, spec.disabled orelse spec.tip);
        ui.record(me, path, rect, visible, spec, focused);
        return r;
    }

    fn keySpace(ui: *Ui, which: Id) bool {
        if (!ui.press(which, .space)) return false;
        ui.eat_space = true;
        return true;
    }

    /// Put something that takes no input on the element list.
    pub fn describe(ui: *Ui, rect: Rect, key: []const u8, spec: Spec) void {
        const path = if (key.len == 0) ui.path[0..ui.path_len] else ui.join(key);
        ui.record(if (key.len == 0) 0 else idOf(path), path, rect, ui.list.visible(rect), spec, false);
    }

    fn record(ui: *Ui, me: Id, path: []const u8, rect: Rect, visible: bool, spec: Spec, focused: bool) void {
        if (ui.n_elements == MAX_ELEMENTS) return ui.fail(error.ElementsFull);
        ui.elements_buf[ui.n_elements] = .{
            .id = me,
            .path = ui.string(path),
            .role = spec.role,
            .label = ui.string(spec.label),
            .value = ui.string(spec.value),
            .note = ui.string(spec.disabled orelse spec.note),
            .rect = Rect.init(rect.x, rect.y, @max(0, rect.w), @max(0, rect.h)),
            .visible = visible,
            .enabled = spec.disabled == null,
            .focused = focused,
            .selected = spec.selected,
            .checked = spec.checked,
            .expanded = spec.expanded,
            .layer = ui.layer,
            .island = ui.list.island,
        };
        ui.n_elements += 1;
    }

    fn unique(ui: *Ui, me: Id, path: []const u8) void {
        var i: usize = @intCast((me *% 0x9E37_79B9_7F4A_7C15) >> 51);
        for (0..ui.seen.len) |_| {
            const s = &ui.seen[i];
            if (s.frame != ui.frame) {
                s.* = .{ .id = me, .frame = ui.frame };
                return;
            }
            if (s.id == me) {
                if (ui.duplicate == null) ui.duplicate = ui.string(path);
                return;
            }
            i = (i + 1) % ui.seen.len;
        }
    }

    fn addHit(ui: *Ui, h: Hit) void {
        if (h.rect.w <= 0 or h.rect.h <= 0) return;
        const n = &ui.n_hits[ui.side];
        if (n.* == MAX_ELEMENTS) return ui.fail(error.ElementsFull);
        ui.hits[ui.side][n.*] = h;
        ui.hits[ui.side][n.*].rect = ui.outward(h.rect);
        n.* += 1;
    }

    fn addStop(ui: *Ui, me: Id) void {
        if (ui.n_order == MAX_ELEMENTS) return ui.fail(error.ElementsFull);
        ui.order[ui.n_order] = .{ .id = me, .layer = ui.layer };
        ui.n_order += 1;
    }

    /// Copy a string so that it lasts until the next `begin`.
    pub fn string(ui: *Ui, s: []const u8) []const u8 {
        if (s.len == 0) return "";
        if (MAX_CHARS - ui.n_chars < s.len) {
            ui.fail(error.ElementsFull);
            return "";
        }
        const out = ui.chars[ui.n_chars..][0..s.len];
        @memcpy(out, s);
        ui.n_chars += s.len;
        return out;
    }

    /// A text to be drawn later in the frame: a copy, or the text itself
    /// when it is one of the program's own, which has another language.
    fn keptText(ui: *Ui, s: []const u8) []const u8 {
        const other = ui.sys.shownFor(s);
        return if (other.ptr != s.ptr) other else ui.string(s);
    }

    /// Format a string that lasts until the next `begin`.
    pub fn print(ui: *Ui, comptime fmt: []const u8, args: anytype) []const u8 {
        const out = std.fmt.bufPrint(ui.chars[ui.n_chars..], fmt, args) catch {
            ui.fail(error.ElementsFull);
            return "";
        };
        ui.n_chars += out.len;
        return out;
    }

    /// Everything the frame showed, in drawing order.
    pub fn elements(ui: *const Ui) []const Element {
        return ui.elements_buf[0..ui.n_elements];
    }

    pub fn find(ui: *const Ui, path: []const u8) ?*const Element {
        for (ui.elements_buf[0..ui.n_elements]) |*e| {
            if (e.id != 0 and std.mem.eql(u8, e.path, path)) return e;
        }
        return null;
    }

    /// Whether the pointer is over `rect` as it shows here (not covered by an
    /// overlay, not dragging something else).
    pub fn over(ui: *const Ui, rect: Rect) bool {
        return ui.mouse_in and ui.active == 0 and ui.hot_layer <= ui.layer and rect.intersect(ui.list.clipRect()).contains(ui.mouse.x, ui.mouse.y);
    }

    /// A scroll area for the wheel; `ways`: up, down, left, right.
    pub fn takeWheel(ui: *Ui, rect: Rect, me: Id, ways: [4]bool) void {
        ui.addHit(.{ .id = me, .rect = rect.intersect(ui.list.clipRect()), .layer = ui.layer, .kind = .scroll, .ways = ways });
    }

    /// The wheel's notches for `me` this frame.
    pub fn wheelOf(ui: *const Ui, me: Id) Vec2 {
        if (ui.wheel_id != me) return .{ .x = 0, .y = 0 };
        return if (ui.isle != null) .{ .x = -ui.wheel.x, .y = ui.wheel.y } else ui.wheel;
    }

    // ── Keys and focus ──────────────────────────────────────────────────────

    /// Take one press of `key` without modifiers, if `which` has the focus.
    pub fn press(ui: *Ui, which: Id, k: Key) bool {
        return ui.pressWith(which, .{}, k);
    }

    pub fn pressWith(ui: *Ui, which: Id, mods: Mods, k: Key) bool {
        if (which == 0 or ui.focus != which) return false;
        return ui.takeKey(mods, k);
    }

    /// Take one press of a key, whoever has the focus. Escape is only for
    /// what lies on top: with a menu open, not for the page below it.
    pub fn takeKey(ui: *Ui, mods: Mods, k: Key) bool {
        if (k == .escape and ui.layer < ui.trapLayer()) return false;
        return ui.takeAny(mods, k);
    }
    fn takeAny(ui: *Ui, mods: Mods, k_: Key) bool {
        // Turned round, the next tab or the inner menu lies to the left.
        // (Text fields look at the events themselves.)
        const k: Key = if (!ui.mirror or ui.isle != null or mods.ctrl or mods.alt) k_ else switch (k_) {
            .left => .right,
            .right => .left,
            else => k_,
        };
        for (ui.events, 0..) |e, i| {
            if (ui.used[i] or e != .key_down) continue;
            if (!e.key_down.is(mods, k)) continue;
            ui.used[i] = true;
            ui.keyboard = true;
            return true;
        }
        return false;
    }

    /// Whether an application shortcut was pressed. False under an open
    /// dialog or menu (unless asked from inside it), and for keys the
    /// focused text editor uses itself.
    pub fn shortcut(ui: *Ui, s: Shortcut) bool {
        if (ui.layer < ui.trapLayer()) return false;
        if (s.key == .escape and ui.layer < ui.n_overlays) return false;
        if (ui.editing and editorKey(s)) return false;
        return ui.takeKey(s.mods, s.key);
    }

    fn editorKey(s: Shortcut) bool {
        if (s.mods.alt or s.mods.super) return false;
        return switch (s.key) {
            .left, .right, .up, .down, .home, .end, .backspace, .delete, .insert, .enter, .pad_enter, .page_up, .page_down => !(s.mods.ctrl and (s.key == .enter or s.key == .pad_enter)),
            .a, .c, .x, .v, .y => s.mods.ctrl and !s.mods.shift,
            .z => s.mods.ctrl,
            .escape, .tab, .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => false,
            else => !s.mods.ctrl,
        };
    }

    fn setFocusNow(ui: *Ui, me: Id) void {
        ui.focus = me;
        ui.focus_frame = ui.frame;
    }

    /// Give a widget the keyboard, by id or (setFocusPath) by its path. It
    /// may be one that first shows in the next frame.
    pub fn setFocus(ui: *Ui, me: Id) void {
        ui.setFocusNow(me);
        ui.reveal_next = true;
        ui.again();
    }

    pub fn setFocusPath(ui: *Ui, path: []const u8) void {
        ui.setFocus(idOf(path));
    }

    /// The layer the keyboard is confined to.
    fn trapLayer(ui: *const Ui) u8 {
        var k = ui.n_overlays;
        while (k > 0) : (k -= 1) {
            const o = &ui.overlays[k - 1];
            if (o.trap and !o.closing) return @intCast(k);
        }
        return 0;
    }

    /// Close buttons go behind everything else of their layer.
    fn sortStops(ui: *Ui) void {
        const stops = ui.order[0..ui.n_order];
        var i: usize = 0;
        var n = stops.len;
        while (i < n) {
            if (!stops[i].last) {
                i += 1;
                continue;
            }
            const s = stops[i];
            std.mem.copyForwards(Stop, stops[i .. stops.len - 1], stops[i + 1 ..]);
            stops[stops.len - 1] = s;
            n -= 1;
        }
    }

    fn leaveKeys(ui: *Ui) void {
        if (ui.takeAny(.{}, .escape)) {
            if (ui.n_overlays > 0) {
                const o = &ui.overlays[ui.n_overlays - 1];
                if (o.escape) o.closing = true;
            } else ui.tip_hide = ui.tip_id;
        }
        const back = ui.takeKey(.{ .shift = true }, .tab);
        if (!back and !ui.takeKey(.{}, .tab)) return;
        const base = ui.trapLayer();
        const stops = ui.order[0..ui.n_order];
        var first: Id = 0;
        var last: Id = 0;
        var before: Id = 0;
        var after: Id = 0;
        var met = false;
        for (stops) |s| {
            if (s.layer < base) continue;
            if (first == 0) first = s.id;
            if (met and after == 0) after = s.id;
            if (s.id == ui.focus) met = true else if (!met) before = s.id;
            last = s.id;
        }
        if (first == 0) return;
        ui.keyboard = true;
        const to = if (!met) (if (back) last else first) else if (back) (if (before != 0) before else last) else if (after != 0) after else first;
        ui.setFocus(to);
    }

    /// Move the focus among the parts of one widget (tabs, radio buttons).
    pub fn moveFocus(ui: *Ui, me: Id) void {
        ui.setFocus(me);
        ui.keyboard = true;
    }

    // ── Overlays ────────────────────────────────────────────────────────────

    /// Open the overlay `me`; `anchor` is the widget that opened it (a click
    /// on it does not count as a click outside).
    pub fn openOverlay(ui: *Ui, me: Id, anchor: Id) void {
        for (ui.overlays[0..ui.n_overlays]) |*o| {
            if (o.id != me) continue;
            o.closing = false;
            return;
        }
        // One that is closing makes room, with all above it.
        for (ui.overlays[0..ui.n_overlays], 0..) |*o, k| {
            if (!o.closing) continue;
            if (o.restore and ui.focus_layer > k and ui.focus_frame != ui.frame) {
                ui.focus = o.prev_focus;
                // (below what opens now, which takes the focus)
                ui.focus_layer = @intCast(k);
            }
            // What the closing one drew in this frame is gone in the next:
            // the focus must not go there.
            for (ui.order[0..ui.n_order]) |*stop| stop.layer = @min(stop.layer, @as(u8, @intCast(k)));
            ui.n_overlays = k;
            break;
        }
        if (ui.n_overlays == MAX_OVERLAYS) return ui.fail(error.TooManyOverlays);
        ui.overlays[ui.n_overlays] = .{
            .id = me,
            .anchor = anchor,
            .prev_focus = ui.focus,
            .prev_ring = ui.keyboard,
            .opened_ms = ui.now,
            .opened_frame = ui.frame,
        };
        ui.n_overlays += 1;
        ui.again();
    }

    pub fn closeOverlay(ui: *Ui, me: Id) void {
        if (ui.overlayOf(me)) |o| o.closing = true;
        ui.again();
    }

    /// Close every menu and popup above the page or dialog drawn now.
    pub fn closeAll(ui: *Ui) void {
        for (ui.overlays[0..ui.n_overlays]) |*o| {
            if (!o.modal) o.closing = true;
        }
        ui.again();
    }

    fn overlayOf(ui: *Ui, me: Id) ?*Overlay {
        for (ui.overlays[0..ui.n_overlays]) |*o| {
            if (o.id == me) return o;
        }
        return null;
    }

    pub fn isOpen(ui: *Ui, me: Id) bool {
        const o = ui.overlayOf(me) orelse return false;
        return !o.closing;
    }

    pub const OverlayOptions = struct {
        /// Dims and blocks everything below.
        modal: bool = false,
        /// Takes the keyboard. Off: the focus stays where it is (the list
        /// under a text field).
        trap: bool = true,
        /// A click outside closes it; so does Escape.
        outside: bool = true,
        escape: bool = true,
    };

    /// Draw above everything until endOverlay. False: not open, draw nothing.
    pub fn beginOverlay(ui: *Ui, me: Id, o: OverlayOptions) bool {
        for (ui.overlays[0..ui.n_overlays], 1..) |*v, k| {
            if (v.id != me) continue;
            if (v.closing) return false;
            v.seen = ui.frame;
            v.modal = o.modal;
            v.trap = o.trap;
            v.outside = o.outside;
            v.escape = o.escape;
            if (!ui.enterLayer(@intCast(k))) return false;
            if (o.modal) {
                const c = ui.theme.scrim;
                ui.ok(ui.list.rect(ui.window, canvas.withAlpha(c, c[3] * ui.progressOf(v.opened_ms, 140))));
                ui.addHit(.{ .id = me, .rect = ui.window, .layer = ui.layer, .kind = .backdrop, .focus = .keep });
            }
            return true;
        }
        return false;
    }

    pub fn endOverlay(ui: *Ui) void {
        ui.leaveLayer();
    }

    /// The popup's sheet, which also catches what is not on a widget. 0 to 1:
    /// how far it has opened.
    pub fn popupSheet(ui: *Ui, me: Id, r: Rect) f32 {
        const o = ui.overlayOf(me);
        const t = if (o) |v| ui.progressOf(v.opened_ms, 120) else 1;
        if (t < 1) ui.again();
        ui.addHit(.{ .id = me, .rect = r.intersect(ui.window), .layer = ui.layer, .kind = .block, .focus = .keep });
        ui.list.alpha = t;
        ui.ok(ui.theme.sheet(ui.list, r, ui.theme.panel_radius, ui.theme.popup, 12));
        return t;
    }

    /// How far overlay `me` has opened, 0 to 1.
    pub fn popupProgress(ui: *Ui, me: Id) f32 {
        const o = ui.overlayOf(me) orelse return 1;
        const t = ui.progressOf(o.opened_ms, 160);
        if (t < 1) ui.again();
        return t;
    }

    /// Frames since it opened.
    pub fn overlayAge(ui: *Ui, me: Id) u32 {
        const o = ui.overlayOf(me) orelse return 0;
        return if (o.settled) ui.frame -% o.opened_frame else 0;
    }

    /// The id of the innermost pushed key itself.
    pub fn parentId(ui: *const Ui) Id {
        return idOf(ui.path[0..ui.path_len]);
    }

    /// Draw above every overlay (toasts), until endOverlay.
    pub fn beginTop(ui: *Ui) bool {
        return ui.enterLayer(TOP);
    }

    /// Clicks on `r` that hit no widget stop here.
    pub fn catchPointer(ui: *Ui, r: Rect) void {
        ui.addHit(.{ .id = 0, .rect = r.intersect(ui.list.clipRect()), .layer = ui.layer, .kind = .block, .focus = .keep });
    }

    /// The close button of dialog `me` at `rect`: last in the Tab order.
    pub fn closeAfter(ui: *Ui, rect: Rect, me: Id, open: *bool) void {
        _ = me;
        if (basic.iconButton(ui, rect, "close", .close, "Close", .{})) {
            open.* = false;
            ui.again();
        }
        // Its stop moves behind the others when the dialog is finished.
        if (ui.n_order > 0) ui.order[ui.n_order - 1].last = true;
    }

    fn enterLayer(ui: *Ui, layer: u8) bool {
        if (ui.n_saved == ui.saved.len or ui.n_segments + 2 > ui.segments.len) {
            ui.fail(error.TooManyOverlays);
            return false;
        }
        ui.list.pushWindowClip() catch |e| {
            ui.fail(e);
            return false;
        };
        ui.saved[ui.n_saved] = .{ .layer = ui.layer, .alpha = ui.list.alpha, .alpha_depth = ui.list.alpha_depth, .isle = ui.isle, .number = ui.list.island };
        // What lies above an island belongs to the window again.
        if (ui.isle != null) {
            ui.turnPointer(ui.isle.?);
            ui.isle = null;
            ui.sys.turned = true;
            ui.list.island = 0;
        }
        ui.n_saved += 1;
        ui.list.alpha = 1;
        ui.cut(layer);
        return true;
    }

    fn leaveLayer(ui: *Ui) void {
        if (ui.n_saved == 0) return ui.fail(error.Unbalanced);
        ui.n_saved -= 1;
        const s = ui.saved[ui.n_saved];
        if (ui.list.alpha_depth != s.alpha_depth) ui.fail(error.Unbalanced);
        ui.list.alpha = s.alpha;
        ui.ok(ui.list.popClip());
        if (s.isle) |i| {
            ui.isle = i;
            ui.turnPointer(i);
            ui.sys.turned = false;
            ui.list.island = s.number;
        }
        ui.cut(s.layer);
    }

    fn cut(ui: *Ui, layer: u8) void {
        const n = ui.list.n_cmds;
        ui.segments[ui.n_segments - 1].end = n;
        ui.segments[ui.n_segments] = .{ .start = n, .end = n, .layer = layer };
        ui.n_segments += 1;
        ui.layer = layer;
    }

    fn settleOverlays(ui: *Ui) void {
        var k: usize = 0;
        while (k < ui.n_overlays) : (k += 1) {
            const o = &ui.overlays[k];
            if (o.closing or (o.seen != ui.frame and o.opened_frame != ui.frame)) {
                // It and everything opened from it.
                const layer: u8 = @intCast(k + 1);
                if (o.restore and (ui.focus == 0 or !ui.focus_seen or ui.focus_layer >= layer) and ui.focus_frame != ui.frame) {
                    ui.setFocusNow(o.prev_focus);
                    ui.keyboard = ui.keyboard or o.prev_ring;
                }
                ui.n_overlays = k;
                ui.again();
                return;
            }
            if (o.seen == ui.frame and !o.settled) {
                o.settled = true;
                ui.again();
                if (!o.trap or (ui.focus_layer > k and ui.focus_seen) or (ui.focus_frame == ui.frame and !ui.focus_seen)) continue;
                ui.focus = 0;
                for (ui.order[0..ui.n_order]) |s| {
                    if (s.layer != k + 1) continue;
                    ui.setFocusNow(s.id);
                    break;
                }
            }
        }
    }

    pub const Side = enum { below, above, right, left };

    /// Where a w x h popup goes beside `anchor`: on the asked side, on the
    /// other one if there is no room, always inside the window.
    pub fn place(ui: *const Ui, anchor: Rect, w: f32, h: f32, side: Side) Rect {
        const gap: f32 = 6;
        const win = ui.window.inset(6);
        var r = Rect.init(anchor.x, anchor.y, @min(w, win.w), @min(h, win.h));
        switch (side) {
            .below, .above => {
                const room_below = win.bottom() - anchor.bottom() - gap;
                const room_above = anchor.y - win.y - gap;
                const under = if (side == .below) room_below >= r.h or room_below >= room_above else !(room_above >= r.h or room_above >= room_below);
                r.y = if (under) anchor.bottom() + gap else anchor.y - gap - r.h;
            },
            .left, .right => {
                const room_right = win.right() - anchor.right() - gap;
                const room_left = anchor.x - win.x - gap;
                const after = if (side == .right) room_right >= r.w or room_right >= room_left else !(room_left >= r.w or room_left >= room_right);
                r.x = if (after) anchor.right() + gap else anchor.x - gap - r.w;
            },
        }
        r.x = std.math.clamp(r.x, win.x, @max(win.x, win.right() - r.w));
        r.y = std.math.clamp(r.y, win.y, @max(win.y, win.bottom() - r.h));
        return r;
    }

    // ── Tooltips ────────────────────────────────────────────────────────────

    const TIP_DELAY = 500;

    /// Show `s` beside `rect` after a moment while `i` is hovered or has the
    /// keyboard's focus.
    pub fn wantTip(ui: *Ui, i: Inter, rect: Rect, s: []const u8) void {
        if (s.len == 0 or i.held or !(i.hover or i.ring)) return;
        ui.tip_wanted = true;
        if (ui.tip_id != i.id) {
            ui.tip_id = i.id;
            // Moving along a toolbar, the next tip comes at once.
            ui.tip_since = if (ui.now -| ui.tip_last < 300 and ui.tip_last > 0) ui.now -| TIP_DELAY else ui.now;
        }
        if (ui.tip_hide == i.id) return;
        if (ui.now -| ui.tip_since < TIP_DELAY) return ui.wakeAt(ui.tip_since + TIP_DELAY);
        ui.tip_last = ui.now;
        ui.tip = .{ .text = ui.keptText(s), .rect = ui.outward(rect) };
    }

    fn drawTip(ui: *Ui) void {
        const t = ui.tip orelse {
            if (!ui.tip_wanted) {
                ui.tip_id = 0;
                if (ui.hot != ui.tip_hide) ui.tip_hide = 0;
            }
            return;
        };
        const style = ui.theme.style(.small);
        const lead = ui.theme.leading(.small);
        const max_w = @min(ui.theme.options.font_size * 24, ui.window.w - 40);
        const w = @min(ui.sys.measure(t.text, style) + 1, max_w);
        var h: f32 = 0;
        var it = ui.sys.wrapper(t.text, style, w);
        while (it.next() catch |e| return ui.fail(e)) |_| h += lead;
        const r = ui.place(t.rect, w + 20, h + 12, .below);
        if (!ui.enterLayer(TIP)) return;
        ui.ok(ui.theme.sheet(ui.list, r, 7, canvas.withAlpha(ui.theme.popup, 1), 8));
        var y = r.y + 6 + lead * 0.5;
        const cap = ui.sys.metrics(style).cap_height / 2;
        it = ui.sys.wrapper(t.text, style, w);
        while (it.next() catch null) |line| : (y += lead) {
            const x = ui.sys.lineX(t.text, line, style, r.x + 10, w, .start) catch (r.x + 10);
            ui.ok(ui.sys.drawLine(ui.list, x, y + cap, t.text, line.range(), style, ui.theme.text));
        }
        ui.record(0, "tooltip", r, true, .{ .role = .tooltip, .label = t.text }, false);
        ui.leaveLayer();
    }

    // ── The widgets, one name each ──────────────────────────────────────────

    const layout = @import("layout.sig");
    pub const sizeClass = layout.sizeClass;

    const basic = @import("basic.sig");
    pub const label = basic.label;
    pub const paragraph = basic.paragraph;
    pub const textWidth = basic.textWidth;
    pub const textHeight = basic.textHeight;
    pub const icon = basic.icon;
    pub const panel = basic.panel;
    pub const divider = basic.divider;
    pub const button = basic.button;
    pub const buttonWidth = basic.buttonWidth;
    pub const iconButton = basic.iconButton;
    pub const splitButton = basic.splitButton;
    pub const link = basic.link;
    pub const toggle = basic.toggle;
    pub const checkbox = basic.checkbox;
    pub const radio = basic.radio;
    pub const segmented = basic.segmented;
    pub const segmentedWidth = basic.segmentedWidth;
    pub const tabs = basic.tabs;
    pub const badge = basic.badge;
    pub const badgeWidth = basic.badgeWidth;
    pub const avatar = basic.avatar;
    pub const card = basic.card;
    pub const collapsible = basic.collapsible;
    pub const keys = basic.keys;
    pub const keysWidth = basic.keysWidth;
    pub const progress = basic.progress;
    pub const ring = basic.ring;
    pub const skeleton = basic.skeleton;
    pub const emptyState = basic.emptyState;
    pub const errorState = basic.errorState;
    pub const pagination = basic.pagination;
    pub const selectable = basic.selectable;
    pub const formRow = basic.formRow;
    pub const formRowHeight = basic.formRowHeight;

    const sliders = @import("slider.sig");
    pub const slider = sliders.slider;
    pub const stepper = sliders.stepper;
    pub const numberField = sliders.numberField;

    const edits = @import("edit.sig");
    pub const textField = edits.textField;
    pub const textArea = edits.textArea;
    pub const textAreaHeight = edits.textAreaHeight;
    pub const searchField = edits.searchField;

    const scrolls = @import("scroll.sig");
    pub const scroll = scrolls.scroll;
    pub const virtualList = scrolls.virtualList;
    pub const split = scrolls.split;

    const choices = @import("choice.sig");
    pub const select = choices.select;
    pub const combobox = choices.combobox;
    pub const multiSelect = choices.multiSelect;
    pub const multiSelectHeight = choices.multiSelectHeight;

    const overs = @import("overlay.sig");
    pub const menuButton = overs.menuButton;
    pub const contextMenu = overs.contextMenu;
    pub const menu = overs.menu;
    pub const popover = overs.popover;
    pub const openPopover = overs.openPopover;
    pub const endPopover = overs.endPopover;
    pub const dialog = overs.dialog;
    pub const confirm = overs.confirm;
    pub const sheet = overs.sheet;
    pub const toasts = overs.toasts;

    const tables = @import("table.sig");
    pub const table = tables.table;
    pub const tree = tables.tree;

    const drags = @import("drag.sig");
    pub const reorder = drags.reorder;
    pub const dragSource = drags.dragSource;
    pub const dropTarget = drags.dropTarget;
    pub const dropZone = drags.dropZone;

    const pickers = @import("picker.sig");
    pub const colorPicker = pickers.colorPicker;
    pub const datePicker = pickers.datePicker;

    pub const imageView = @import("image_view.sig").imageView;
    pub const chart = @import("chart.sig").chart;
};

test {
    _ = Ui;
}
