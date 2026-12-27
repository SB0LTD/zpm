//! Areas that scroll, lists of any length, and panes with a movable divider.

const std = @import("std");
const canvas = @import("../canvas.sig");
const ui_mod = @import("ui.sig");
const layout = @import("layout.sig");

const Ui = ui_mod.Ui;
const Rect = canvas.Rect;
const alpha = canvas.withAlpha;

/// Where a scroll area is. Keep one in your own state to come back to the
/// same place, or let the area keep its own while it is on screen.
pub const ScrollState = struct {
    x: f64 = 0,
    y: f64 = 0,
    /// Where it is going (wheel and keys move smoothly).
    to_x: f64 = 0,
    to_y: f64 = 0,
    /// The size of the content, as the last frame had it.
    content_w: f64 = 0,
    content_h: f64 = 0,
    view_w: f32 = 0,
    view_h: f32 = 0,
    /// Pointer offset inside the bar being dragged.
    grab: f32 = 0,

    pub fn jump(s: *ScrollState, y: f64) void {
        s.y = y;
        s.to_y = y;
    }
    pub fn toEnd(s: *ScrollState) void {
        s.to_y = s.maxY();
    }
    pub fn maxY(s: *const ScrollState) f64 {
        return @max(0, s.content_h - s.view_h);
    }
    pub fn maxX(s: *const ScrollState) f64 {
        return @max(0, s.content_w - s.view_w);
    }
    pub fn atEnd(s: *const ScrollState) bool {
        return s.to_y >= s.maxY() - 2;
    }
};

pub const ScrollOptions = struct {
    state: ?*ScrollState = null,
    /// Also from side to side, over content this wide.
    content_w: f32 = 0,
    /// Space inside the edges, which scrolls too.
    pad: f32 = 0,
    /// Follow the end while the user is at the end (a reply being written).
    follow: bool = false,
    /// Room kept for the bar.
    gutter: f32 = 10,
    /// Can be focused by itself, for pages without a widget to focus.
    focusable: bool = false,
    name: []const u8 = "",
};

const LINE: f32 = 40;

pub const Area = struct {
    ui: *Ui,
    id: ui_mod.Id,
    /// What shows, in window coordinates.
    view: Rect,
    /// Where the content goes: `y` moves with scrolling, `h` is the view's.
    content: Rect,
    state: *ScrollState,
    o: ScrollOptions,
    had_focus: bool,
    first_element: usize,
    enabled_keys: bool = true,

    /// Finish; `height`: how high the content was.
    pub fn end(a: *Area, height: f32) void {
        a.endTall(height);
    }

    pub fn endTall(a: *Area, height: f64) void {
        const ui = a.ui;
        const s = a.state;
        ui.ok(ui.list.popClip());
        const was_end = s.atEnd();
        const total = height + 2 * a.o.pad;
        if (total != s.content_h) {
            s.content_h = total;
            if (a.o.follow and was_end) {
                s.to_y = s.maxY();
                if (s.maxY() - s.y > a.view.h) s.y = s.to_y;
            }
            ui.again();
        }
        // The keyboard's focus came to something outside the view: show it.
        const inside = ui.focus_seen and !a.had_focus;
        if (inside and ui.reveal) for (ui.elements()[a.first_element..]) |e| {
            if (e.id != ui.focus or !e.focused) continue;
            const top = @as(f64, e.rect.y - a.content.y) + a.o.pad;
            if (e.rect.h < a.view.h) {
                if (top - 8 < s.to_y) s.to_y = top - 8;
                if (top + e.rect.h + 8 > s.to_y + a.view.h) s.to_y = top + e.rect.h + 8 - a.view.h;
            }
            if (e.rect.w < a.view.w and a.o.content_w > 0) {
                const left = @as(f64, e.rect.x - a.content.x) + a.o.pad;
                if (left - 8 < s.to_x) s.to_x = left - 8;
                if (left + e.rect.w + 8 > s.to_x + a.view.w) s.to_x = left + e.rect.w + 8 - a.view.w;
            }
            ui.again();
        };
        if (a.enabled_keys and (inside or (a.o.focusable and ui.focus == a.id))) a.keysOf();
        clampTo(s);
        const me = a.id;
        ui.takeWheel(a.view, me, .{ s.to_y > 0.5, s.to_y < s.maxY() - 0.5, s.to_x > 0.5, s.to_x < s.maxX() - 0.5 });
        if (s.maxY() > 0.5) bar(ui, me, a.view, s, .y);
        if (s.maxX() > 0.5) bar(ui, me, a.view, s, .x);
    }

    fn keysOf(a: *Area) void {
        const ui = a.ui;
        const s = a.state;
        if (s.maxY() <= 0) return;
        const page: f64 = @max(LINE, a.view.h - LINE);
        while (ui.takeKey(.{}, .page_down)) s.to_y += page;
        while (ui.takeKey(.{}, .page_up)) s.to_y -= page;
        while (ui.takeKey(.{}, .down)) s.to_y += LINE;
        while (ui.takeKey(.{}, .up)) s.to_y -= LINE;
        if (ui.takeKey(.{}, .home) or ui.takeKey(.{ .ctrl = true }, .home)) s.to_y = 0;
        if (ui.takeKey(.{}, .end) or ui.takeKey(.{ .ctrl = true }, .end)) s.to_y = s.maxY();
        clampTo(s);
        if (s.to_y != s.y) ui.again();
    }
};

fn clampTo(s: *ScrollState) void {
    s.to_y = std.math.clamp(s.to_y, 0, s.maxY());
    s.to_x = std.math.clamp(s.to_x, 0, s.maxX());
}

/// Begin an area; draw inside `.content` (its y already scrolled), then call
/// `.end(height)`.
pub fn scroll(ui: *Ui, rect: Rect, key: []const u8, o: ScrollOptions) Area {
    const me = ui.id(key);
    const s = o.state orelse ui.keep(me, "scroll", ScrollState, .{});
    s.view_w = rect.w - o.gutter;
    s.view_h = rect.h;
    s.content_w = if (o.content_w > 0) o.content_w + 2 * o.pad else 0;
    var had = ui.focus_seen;
    if (o.focusable) {
        const i = ui.interact(rect, key, .{ .role = .group, .label = o.name, .activate = false, .cursor = .arrow });
        if (i.ring) ui.ok(ui.theme.focusRing(ui.list, rect.inset(3), 6));
        had = ui.focus_seen;
    }
    const w = ui.wheelOf(me);
    if (w.x != 0 or w.y != 0) {
        s.to_y -= w.y * LINE * 2.5;
        s.to_x += w.x * LINE * 2.5;
    }
    clampTo(s);
    glide(ui, &s.y, s.to_y);
    glide(ui, &s.x, s.to_x);
    ui.ok(ui.list.pushClip(rect));
    // Whole pixels: text stays sharp while it moves.
    const k: f64 = ui.list.scale;
    const y: f32 = @floatCast(@round(s.y * k) / k);
    const x: f32 = @floatCast(@round(s.x * k) / k);
    return .{
        .ui = ui,
        .id = me,
        .view = rect,
        .content = Rect.init(rect.x + o.pad - x, rect.y + o.pad - y, (if (o.content_w > 0) o.content_w else @max(0, rect.w - o.gutter - 2 * o.pad)), rect.h),
        .state = s,
        .o = o,
        .had_focus = had,
        .first_element = ui.n_elements,
    };
}

fn glide(ui: *Ui, at: *f64, to: f64) void {
    if (at.* == to) return;
    const far = @abs(to - at.*);
    if (!ui.theme.motion or far < 0.4) {
        at.* = to;
        return;
    }
    at.* += (to - at.*) * (1 - @exp(-ui.dt / 55));
    ui.again();
}

fn bar(ui: *Ui, area: ui_mod.Id, view: Rect, s: *ScrollState, axis: layout.Axis) void {
    const t = ui.theme;
    const wide: f32 = 10;
    const both = s.maxX() > 0.5 and s.maxY() > 0.5;
    const cut: f32 = if (both) wide else 0;
    const track = if (axis == .y) Rect.init(view.right() - wide, view.y + 2, wide, view.h - 4 - cut) else Rect.init(view.x + 2, view.bottom() - wide, view.w - 4 - cut, wide);
    const long = if (axis == .y) track.h else track.w;
    if (long < 24) return;
    const total: f64 = if (axis == .y) s.content_h else s.content_w;
    const shown: f64 = if (axis == .y) s.view_h else s.view_w;
    const max: f64 = if (axis == .y) s.maxY() else s.maxX();
    const at: *f64 = if (axis == .y) &s.y else &s.x;
    const to: *f64 = if (axis == .y) &s.to_y else &s.to_x;
    const size: f32 = @max(24, @as(f32, @floatCast(shown / total)) * long);
    const room = long - size;
    var from: f32 = @as(f32, @floatCast(std.math.clamp(at.* / max, 0, 1))) * room;
    var buf: [32]u8 = undefined;
    const key = std.fmt.bufPrint(&buf, "{x}-{s}", .{ area, if (axis == .y) "bar" else "bar-x" }) catch unreachable;
    const i = ui.interact(track, key, .{ .role = .scrollbar, .focus = .keep, .activate = false, .cursor = .arrow, .value = ui.print("{d:.0}%", .{at.* / max * 100}) });
    const p = if (axis == .y) ui.mouse.y - track.y else ui.mouse.x - track.x;
    if (i.pressed) {
        // On the bar: take it there. Beside it: a page that way.
        if (p >= from and p < from + size) s.grab = p - from else {
            s.grab = -1;
            to.* += if (p < from) -shown * 0.9 else shown * 0.9;
        }
    }
    if (i.held and !i.pressed and s.grab >= 0 and room > 0) {
        to.* = @as(f64, std.math.clamp(p - s.grab, 0, room) / room) * max;
        at.* = to.*;
        from = @as(f32, @floatCast(at.* / max)) * room;
    }
    clampTo(s);
    if (at.* != to.*) ui.again();
    const k = ui.ease(i.id, "wide", if (i.hover or i.held) 1 else 0, 120);
    const thick = 4 + 3 * k;
    const r = if (axis == .y) Rect.init(track.right() - 2 - thick, track.y + from, thick, size) else Rect.init(track.x + from, track.bottom() - 2 - thick, size, thick);
    if (k > 0) ui.ok(ui.list.roundRect(track, wide / 2, alpha(t.hover, t.hover[3] * k)));
    ui.ok(ui.list.roundRect(r, thick / 2, alpha(canvas.mix(t.muted, t.accent, if (i.held) 0.6 else 0.15), 0.40 + 0.35 * k)));
}

// ── Lists ───────────────────────────────────────────────────────────────────

/// Heights of up to `max` rows of a list, the unknown ones estimated. Finding
/// the row at a place and changing a height both take about 17 steps for
/// 100,000 rows. Caller-owned: 4 bytes a row.
pub fn RowHeights(comptime max: usize) type {
    return struct {
        sums: [max + 1]u32 = undefined,
        rows: Rows = .{},

        const Self = @This();

        /// `n` rows, all about `estimate` high. False: more than `max`.
        pub fn reset(h: *Self, n: usize, estimate: f32) bool {
            if (n > max) return false;
            h.rows = .{ .n = n, .estimate = estimate, .version = h.rows.version +% 1 };
            const e = units(estimate);
            for (h.sums[1 .. n + 1], 1..) |*s, i| s.* = e *% @as(u32, @intCast(i & (~i +% 1)));
            return true;
        }

        /// Rows were added or taken away at the end; the others keep theirs.
        pub fn resize(h: *Self, n: usize) bool {
            if (n > max) return false;
            const e = units(h.rows.estimate);
            var i = h.rows.n + 1;
            while (i <= n) : (i += 1) {
                // A new node covers the row itself and the nodes below it.
                var sum = e;
                const low = i & (~i +% 1);
                var j = i - 1;
                while (j > i - low) : (j -= j & (~j +% 1)) sum +%= h.sums[j];
                h.sums[i] = sum;
            }
            h.rows.n = n;
            return true;
        }

        pub fn ref(h: *Self) Heights {
            return .{ .sums = &h.sums, .rows = &h.rows };
        }
    };
}

const Rows = struct { n: usize = 0, estimate: f32 = 32, version: u32 = 0 };

fn units(h: f32) u32 {
    return @intFromFloat(std.math.clamp(@round(h * 16), 1, 1e8));
}

/// The rows of a RowHeights, whatever its size. (A Fenwick tree in
/// sixteenths of a pixel.)
pub const Heights = struct {
    sums: []u32,
    rows: *Rows,

    /// Where row `i` starts (`i` = the number of rows: where the last ends).
    pub fn top(h: Heights, i: usize) f64 {
        var sum: u64 = 0;
        var j = i;
        while (j > 0) : (j -= j & (~j +% 1)) sum += h.sums[j];
        return @as(f64, @floatFromInt(sum)) / 16;
    }

    pub fn height(h: Heights, i: usize) f32 {
        return @floatCast(h.top(i + 1) - h.top(i));
    }

    pub fn set(h: Heights, i: usize, to: f32) void {
        const was: u32 = @intFromFloat(@round(h.height(i) * 16));
        const now = units(to);
        if (was == now) return;
        var j = i + 1;
        while (j <= h.rows.n) : (j += j & (~j +% 1)) h.sums[j] = h.sums[j] -% was +% now;
    }

    /// The row at distance `y` from the top.
    pub fn at(h: Heights, y: f64) usize {
        if (h.rows.n == 0) return 0;
        var left: u64 = @intFromFloat(@max(0, y) * 16);
        var i: usize = 0;
        var step = std.math.floorPowerOfTwo(usize, h.rows.n);
        while (step > 0) : (step /= 2) {
            if (i + step <= h.rows.n and h.sums[i + step] <= left) {
                i += step;
                left -= h.sums[i];
            }
        }
        return @min(i, h.rows.n - 1);
    }
};

pub const ListOptions = struct {
    /// Rows, all `row` high, unless `heights` is given.
    count: usize = 0,
    row: f32 = 0,
    /// Rows of different heights: report each with `measured`.
    heights: ?Heights = null,
    state: ?*ScrollState = null,
    follow: bool = false,
    pad: f32 = 0,
    gap: f32 = 0,
    name: []const u8 = "",
    /// With this the list is one tab stop, and the arrow keys, PgUp, PgDn,
    /// Home and End move the current row.
    current: ?*usize = null,
    disabled: ?[]const u8 = null,
    /// A click leaves the keyboard where it is, and so does Tab.
    keep_focus: bool = false,
    /// Rows this wide, scrolled from side to side (0: as wide as the list).
    content_w: f32 = 0,
};

pub const Row = struct {
    index: usize,
    rect: Rect,
    /// The keyboard is on this row: draw it so (ui.selectable's `selected`,
    /// or List.mark).
    current: bool,
};

pub const List = struct {
    ui: *Ui,
    area: Area,
    o: ListOptions,
    count: usize,
    at: usize,
    y: f64,
    /// The list itself: focused, clicked and so on.
    inter: ?ui_mod.Inter,
    /// Enter was pressed on the current row, or it was double clicked.
    activated: ?usize = null,
    /// The current row changed this frame.
    moved: bool = false,
    shift: f64 = 0,

    fn topOf(l: *const List, i: usize) f64 {
        if (l.o.heights) |h| return h.top(i) + l.o.gap * @as(f64, @floatFromInt(i));
        return (@as(f64, l.o.row) + l.o.gap) * @as(f64, @floatFromInt(i));
    }

    fn heightOf(l: *const List, i: usize) f32 {
        return if (l.o.heights) |h| h.height(i) else l.o.row;
    }

    fn total(l: *const List) f64 {
        return if (l.count == 0) 0 else l.topOf(l.count) - l.o.gap;
    }

    fn rowAt(l: *const List, y: f64) usize {
        if (l.count == 0) return 0;
        const h = l.o.heights orelse return @intFromFloat(std.math.clamp(@floor(y / (@as(f64, l.o.row) + l.o.gap)), 0, @as(f64, @floatFromInt(l.count - 1))));
        if (l.o.gap == 0) return h.at(y);
        var lo: usize = 0;
        var hi = l.count;
        while (hi - lo > 1) {
            const mid = lo + (hi - lo) / 2;
            if (l.topOf(mid) <= y) lo = mid else hi = mid;
        }
        return lo;
    }

    /// The next row that shows; draw it inside `rect`.
    pub fn next(l: *List) ?Row {
        const s = l.area.state;
        if (l.at >= l.count) return null;
        const top = l.topOf(l.at);
        if (top > s.y + l.area.view.h) return null;
        const i = l.at;
        l.at += 1;
        // (from the scrolled top, so that large offsets keep their precision)
        const k: f64 = l.ui.list.scale;
        const y: f32 = @floatCast(top + l.o.pad - @round(s.y * k) / k);
        return .{
            .index = i,
            .rect = Rect.init(l.area.content.x, l.area.view.y + y, l.area.content.w, l.heightOf(i)),
            .current = if (l.o.current) |c| c.* == i else false,
        };
    }

    /// Row `i` turned out to be `h` high. What shows stays in place when a
    /// row above it grows.
    pub fn measured(l: *List, i: usize, h: f32) void {
        const all = l.o.heights orelse return;
        const was = all.height(i);
        if (@abs(was - h) < 0.05) return;
        if (l.topOf(i) + was <= l.area.state.y) l.shift += h - was;
        all.set(i, h);
        l.ui.again();
    }

    /// Scroll so that row `i` shows.
    pub fn show(l: *List, i: usize) void {
        if (i >= l.count) return;
        const s = l.area.state;
        const top = l.topOf(i);
        const bottom = top + l.heightOf(i) + 2 * l.o.pad;
        if (top < s.to_y) s.to_y = top;
        if (bottom > s.to_y + l.area.view.h) s.to_y = bottom - l.area.view.h;
        // From far away: jump near, then glide.
        const far = l.area.view.h * 2;
        if (s.y < s.to_y - far) s.y = s.to_y - far;
        if (s.y > s.to_y + far) s.y = s.to_y + far;
        l.ui.again();
    }

    pub fn end(l: *List) void {
        const s = l.area.state;
        if (l.shift != 0) {
            s.y += l.shift;
            s.to_y += l.shift;
        }
        l.area.enabled_keys = l.o.current == null;
        l.area.endTall(l.total());
        l.ui.pop();
    }
};

/// A list that draws only the rows that show:
///     var l = ui.virtualList(rect, "models", .{ .count = n, .row = 32 });
///     while (l.next()) |row| { ... }
///     l.end();
/// Keys pushed for a row are inside the list's.
pub fn virtualList(ui: *Ui, rect: Rect, key: []const u8, o: ListOptions) List {
    ui.push(key);
    const count = if (o.heights) |h| h.rows.n else o.count;
    var inter: ?ui_mod.Inter = null;
    if (o.current) |c| {
        const i = ui.interact(rect, "list", .{ .role = .list, .label = o.name, .value = ui.print("{d} of {d}", .{ @min(c.* + 1, count), count }), .activate = false, .cursor = .arrow, .disabled = o.disabled, .focus = if (o.keep_focus) .keep else .tab });
        if (i.ring) ui.ok(ui.theme.focusRing(ui.list, rect.inset(2), 7));
        inter = i;
    } else ui.describe(rect, "list", .{ .role = .list, .label = o.name, .value = ui.print("{d}", .{count}) });
    // No bar, no room for one.
    const fits = o.heights == null and @as(f32, @floatFromInt(count)) * (o.row + o.gap) - o.gap + 2 * o.pad <= rect.h;
    const area = scroll(ui, rect, "scroll", .{ .state = o.state, .follow = o.follow, .pad = o.pad, .content_w = o.content_w, .gutter = if (fits) 0 else 10 });
    var l = List{ .ui = ui, .area = area, .o = o, .count = count, .at = 0, .y = 0, .inter = inter };
    // The size may have changed since the last frame.
    const s = area.state;
    const was_end = s.atEnd();
    s.content_h = @max(s.content_h, l.total() + 2 * o.pad);
    if (o.follow and was_end) s.to_y = s.maxY();
    if (o.current) |c| {
        const was = c.*;
        const i = inter.?;
        if (i.focused and count > 0) {
            const page: usize = @max(1, @as(usize, @intFromFloat(rect.h / @max(1, l.heightOf(@min(c.*, count - 1)) + o.gap))) -| 1);
            while (ui.press(i.id, .down)) c.* = @min(count - 1, c.* + 1);
            while (ui.press(i.id, .up)) c.* -|= 1;
            while (ui.press(i.id, .page_down)) c.* = @min(count - 1, c.* + page);
            while (ui.press(i.id, .page_up)) c.* -|= page;
            if (ui.press(i.id, .home)) c.* = 0;
            if (ui.press(i.id, .end)) c.* = count - 1;
            if (ui.press(i.id, .enter)) l.activated = c.*;
        }
        if (c.* != was) {
            l.moved = true;
            l.show(c.*);
        }
        if (i.pressed and count > 0) {
            const y = ui.mouse.y - rect.y - o.pad + s.y;
            if (y >= 0 and y < l.total()) {
                const r = l.rowAt(y);
                l.moved = l.moved or r != c.*;
                c.* = r;
                if (i.clicks == 2) l.activated = r;
            }
        }
    }
    l.at = if (count == 0) 0 else l.rowAt(@max(0, s.y - o.pad));
    return l;
}

// ── Panes ───────────────────────────────────────────────────────────────────

pub const SplitOptions = struct {
    axis: layout.Axis = .x,
    /// Smallest sizes of the first and the second pane.
    min_first: f32 = 120,
    min_second: f32 = 120,
    /// What a double click goes back to.
    usual: f32 = 260,
    name: []const u8 = "Resize",
};

/// Two panes with a divider to drag; `size.*` is the first one's width (or
/// height), in logical pixels. The keyboard moves it with the arrow keys.
pub fn split(ui: *Ui, rect: Rect, key: []const u8, size: *f32, o: SplitOptions) [2]Rect {
    const grip: f32 = 9;
    const long = if (o.axis == .x) rect.w else rect.h;
    const most = @max(0, long - grip - o.min_second);
    const least = @min(o.min_first, most);
    var shown = std.math.clamp(size.*, least, most);
    const at = struct {
        fn at(r: Rect, a: layout.Axis, s: f32) Rect {
            return if (a == .x) Rect.init(r.x + s, r.y, grip, r.h) else Rect.init(r.x, r.y + s, r.w, grip);
        }
    }.at;
    const i = ui.interact(at(rect, o.axis, shown), key, .{ .role = .splitter, .label = o.name, .value = ui.print("{d:.0}", .{shown}), .activate = false, .cursor = if (o.axis == .x) .resize_h else .resize_v });
    const p = if (o.axis == .x) ui.mouse.x - rect.x else ui.mouse.y - rect.y;
    const grab = ui.keep(i.id, "grab", f32, 0);
    if (i.pressed) grab.* = p - shown;
    var to = shown;
    if (i.held and !i.pressed) to = p - grab.*;
    if (i.pressed and i.clicks == 2) to = o.usual;
    while (ui.press(i.id, if (o.axis == .x) .left else .up)) to -= 16;
    while (ui.press(i.id, if (o.axis == .x) .right else .down)) to += 16;
    if (ui.press(i.id, .home)) to = least;
    if (ui.press(i.id, .end)) to = most;
    if (to != shown) {
        shown = std.math.clamp(to, least, most);
        size.* = shown;
        ui.again();
    }
    const g = at(rect, o.axis, shown);
    const t = ui.theme;
    const k = ui.ease(i.id, "lit", if (i.hover or i.held or i.ring) 1 else 0, 120);
    const line = if (o.axis == .x) Rect.init(g.x + 4, g.y, 1, g.h) else Rect.init(g.x, g.y + 4, g.w, 1);
    ui.ok(ui.list.rect(line, t.edge(t.accent, 0.2 + 0.6 * k)));
    if (k > 0) ui.ok(ui.list.roundRect(if (o.axis == .x) Rect.init(g.x + 3, g.y, 3, g.h) else Rect.init(g.x, g.y + 3, g.w, 3), 1.5, alpha(if (i.ring) t.focus else t.accent, 0.8 * k)));
    const second = shown + grip;
    return if (o.axis == .x) .{ Rect.init(rect.x, rect.y, shown, rect.h), Rect.init(rect.x + second, rect.y, @max(0, rect.w - second), rect.h) } else .{ Rect.init(rect.x, rect.y, rect.w, shown), Rect.init(rect.x, rect.y + second, rect.w, @max(0, rect.h - second)) };
}

const testing = std.testing;

test "row heights: 100,000 rows, found and changed" {
    const S = struct {
        var h: RowHeights(100_000) = .{};
    };
    try testing.expect(!S.h.reset(100_001, 30));
    try testing.expect(S.h.reset(1000, 30));
    try testing.expect(S.h.resize(100_000));
    const h = S.h.ref();
    try testing.expectEqual(@as(f64, 3_000_000), h.top(100_000));
    var rng = std.Random.DefaultPrng.init(1);
    const r = rng.random();
    var total: f64 = 3_000_000;
    for (0..5000) |_| {
        const i = r.uintLessThan(usize, 100_000);
        const to: f32 = @floatFromInt(r.uintLessThan(u32, 400) + 1);
        total += to - h.height(i);
        h.set(i, to);
        try testing.expectEqual(to, h.height(i));
    }
    try testing.expectEqual(total, h.top(100_000));
    for (0..5000) |_| {
        const i = r.uintLessThan(usize, 100_000);
        try testing.expectEqual(i, h.at(h.top(i)));
        try testing.expectEqual(i, h.at(h.top(i + 1) - 0.1));
    }
    try testing.expectEqual(@as(usize, 99_999), h.at(1e12));
    try testing.expect(S.h.resize(10));
    try testing.expectEqual(@as(usize, 9), h.at(1e12));
    // Growing again builds the same sums.
    try testing.expect(S.h.reset(77, 10));
    try testing.expect(S.h.resize(999));
    try testing.expectEqual(@as(f64, 9990), h.top(999));
    try testing.expectEqual(@as(f64, 5120), h.top(512));
}
