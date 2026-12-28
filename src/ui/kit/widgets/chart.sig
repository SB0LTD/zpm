//! Line and bar charts: one value axis, a legend that switches series off,
//! values under the pointer (or the arrow keys), and zoom along x.

const std = @import("std");
const canvas = @import("../canvas.sig");
const ui_mod = @import("ui.sig");
const layout = @import("layout.sig");
const basic = @import("basic.sig");
const themes = @import("theme.sig");

const Ui = ui_mod.Ui;
const Rect = canvas.Rect;
const Vec2 = canvas.Vec2;
const alpha = canvas.withAlpha;

pub const MAX_SERIES = 8;

pub const Series = struct {
    name: []const u8,
    /// One value for each place on the x axis; NaN: none (a gap).
    values: []const f32,
    /// Which of the theme's 8 series colours; null: by its position. Give it
    /// when series come and go, so that each keeps its colour.
    color: ?u3 = null,
};

/// Keep one in your state for each chart.
pub const ChartState = struct {
    /// The part of the x axis shown, in positions; `to` 0: everything.
    from: f64 = 0,
    to: f64 = 0,
    hidden: [MAX_SERIES]bool = @splat(false),
    /// The position read out by the keyboard.
    at: ?usize = null,
    drag: ?f64 = null,

    pub fn zoomed(s: *const ChartState) bool {
        return s.to > 0;
    }
    pub fn reset(s: *ChartState) void {
        s.from = 0;
        s.to = 0;
    }
};

pub const ChartOptions = struct {
    kind: enum { line, bar } = .line,
    /// A name for each position (bars: always give them). Empty: numbers.
    labels: []const []const u8 = &.{},
    /// Without labels, position i is `x_first + i * x_step`.
    x_first: f64 = 0,
    x_step: f64 = 1,
    x_name: []const u8 = "",
    y_name: []const u8 = "",
    /// Behind values: "%", " tok/s".
    suffix: []const u8 = "",
    decimals: ?u8 = null,
    /// Values on a logarithmic axis (losses); values of 0 or less are gaps.
    log: bool = false,
    /// Start the axis at 0 (bars always do).
    zero: bool = false,
    empty: []const u8 = "No data yet",
};

/// Drag over the chart to look closer, Ctrl+wheel zooms at the pointer, a
/// double click shows everything. Any number of points: at most two per
/// pixel are drawn, and extremes always show.
pub fn chart(ui: *Ui, rect: Rect, key: []const u8, name: []const u8, st: *ChartState, series: []const Series, o: ChartOptions) void {
    // (it reads from left to right in every language)
    const own = ui.island(rect);
    defer ui.mainland(own);
    std.debug.assert(series.len <= MAX_SERIES);
    ui.push(key);
    defer ui.pop();
    const t = ui.theme;
    var n: usize = 0;
    for (series) |s| n = @max(n, s.values.len);
    var col = layout.column(rect, .{ .gap = @round(t.gap * 0.8) });
    if (series.len > 1) legend(ui, &col, st, series);
    if (n == 0) {
        ui.describe(rect, "plot", .{ .role = .chart, .label = name, .value = o.empty });
        return basic.label(ui, col.rest(), o.empty, .{ .muted = true, .alignment = .center });
    }
    const all: f64 = @floatFromInt(if (o.kind == .bar) n else @max(1, n - 1));
    if (st.to > all or st.to - st.from < 0.5) st.reset();
    const from: f64 = if (st.zoomed()) st.from else 0;
    const to: f64 = if (st.zoomed()) st.to else all;

    // The values that show decide the axis.
    var lo: f64 = std.math.floatMax(f64);
    var hi: f64 = -lo;
    const first: usize = @intFromFloat(@floor(from));
    const last: usize = @min(n, @as(usize, @intFromFloat(@ceil(to))) + 1);
    for (series, 0..) |s, k| {
        if (st.hidden[k]) continue;
        for (s.values[@min(first, s.values.len)..@min(last, s.values.len)]) |v| {
            if (!good(v, o)) continue;
            lo = @min(lo, v);
            hi = @max(hi, v);
        }
    }
    if (lo > hi) {
        lo = if (o.log) 0.1 else 0;
        hi = 1;
    }
    const axis = Axis.of(lo, hi, o, rect.h);
    const tick = t.leading(.tiny);
    var room: f32 = 0;
    for (0..axis.n) |k| room = @max(room, basic.textWidth(ui, number(ui, axis.tick(k), axis.decimalsAt(k), o.suffix), .tiny));
    const top_name: f32 = if (o.y_name.len > 0) tick else 0;
    const foot = tick + 4 + if (o.x_name.len > 0) tick else 0;
    const area = col.rest();
    const plot = layout.padded(area, room + 8, top_name + 6, 10, foot);
    if (o.y_name.len > 0) ui.ok(ui.sys.label(ui.list, Rect.init(area.x, area.y, area.w, tick), o.y_name, t.style(.tiny), t.muted, .left));
    if (o.x_name.len > 0) ui.ok(ui.sys.label(ui.list, Rect.init(plot.x, area.bottom() - tick, plot.w, tick), o.x_name, t.style(.tiny), t.muted, .center));

    const i = ui.interact(plot, "plot", .{ .role = .chart, .label = name, .value = summary(ui, series, st, o, axis), .activate = false, .cursor = .cross });
    const map = Map{ .plot = plot, .from = from, .to = to, .axis = axis };
    moves(ui, i, st, map, all, n, o);
    if (!i.visible) return;

    // Quiet lines first.
    const grid = alpha(t.stroke, t.stroke[3] * 0.45);
    for (0..axis.n) |k| {
        const y = map.y(axis.tick(k));
        if (y < plot.y - 1 or y > plot.bottom() + 1) continue;
        ui.ok(ui.list.rect(Rect.init(plot.x, @round(y), plot.w, 1), grid));
        ui.ok(ui.sys.label(ui.list, Rect.init(area.x, y - tick / 2, room, tick), number(ui, axis.tick(k), axis.decimalsAt(k), o.suffix), t.style(.tiny), t.muted, .right));
    }
    names(ui, map, n, o, tick);

    // The position under the pointer, or of the keyboard.
    var read: ?usize = null;
    if (st.drag == null and ui.over(plot)) read = map.nearest(ui.mouse.x, n, o) else if (i.focused and ui.keyboard) read = st.at;
    if (read) |r| if (o.kind == .bar) {
        const x0 = map.x(@floatFromInt(r));
        const x1 = map.x(@floatFromInt(r + 1));
        ui.ok(ui.list.rect(Rect.init(x0, plot.y, x1 - x0, plot.h).intersect(plot), t.hover));
    };

    ui.ok(ui.list.pushClip(Rect.init(plot.x - 5, plot.y - 5, plot.w + 10, plot.h + 10)));
    var shown: f32 = 0;
    for (0..series.len) |k| shown += if (st.hidden[k]) 0 else 1;
    var turn: f32 = 0;
    for (series, 0..) |s, k| {
        if (st.hidden[k]) continue;
        const c = colorOf(ui, s, k);
        if (o.kind == .bar) bars(ui, map, s, c, turn, shown, first, last, o) else lines(ui, map, s, c, first, last, o);
        turn += 1;
    }
    ui.ok(ui.list.popClip());
    if (st.drag) |d| {
        const a = std.math.clamp(map.x(d), plot.x, plot.right());
        const b = std.math.clamp(ui.mouse.x, plot.x, plot.right());
        ui.ok(ui.list.rect(Rect.init(@min(a, b), plot.y, @abs(b - a), plot.h), t.selection));
    }
    if (i.ring) ui.ok(t.focusRing(ui.list, plot.inset(-2), 6));
    if (read) |r| if (r < n) readout(ui, map, st, series, r, o);
    if (st.zoomed()) {
        const w = basic.buttonWidth(ui, "Show all", true);
        if (basic.button(ui, Rect.init(plot.right() - w - 4, plot.y + 4, w, t.control * 0.85), "all", "Show all", .{ .icon = .zoom_out, .keep_focus = true })) {
            st.reset();
            ui.again();
        }
    }
}

fn colorOf(ui: *const Ui, s: Series, k: usize) canvas.Color {
    return ui.theme.series[s.color orelse @as(u3, @intCast(k))];
}

fn good(v: f32, o: ChartOptions) bool {
    return std.math.isFinite(v) and (!o.log or v > 0);
}

const Axis = struct {
    lo: f64,
    hi: f64,
    step: f64,
    n: usize,
    decimals: u8,
    log: bool,

    /// Clean numbers around [lo, hi].
    fn of(lo_: f64, hi_: f64, o: ChartOptions, h: f32) Axis {
        var lo = lo_;
        var hi = hi_;
        if (o.log) {
            const a = @floor(@log10(lo) + 1e-9);
            const b = @max(a + 1, @ceil(@log10(hi) - 1e-9));
            const step = @max(1, @ceil((b - a) / 6));
            const count: usize = @intFromFloat(@min(12, @floor((b - a) / step) + 1));
            return .{ .lo = a, .hi = b, .step = step, .n = count, .decimals = o.decimals orelse if (a < 0) @intFromFloat(@min(6, -a)) else 0, .log = true };
        }
        if (o.zero or o.kind == .bar) {
            lo = @min(lo, 0);
            hi = @max(hi, 0);
        }
        if (hi - lo < 1e-12 * @max(1, @abs(hi))) {
            hi += if (hi == 0) 1 else @abs(hi) * 0.1;
            lo -= if (o.kind == .bar or lo == 0) 0 else @abs(lo) * 0.1;
        }
        const want: f64 = std.math.clamp(h / 55, 2, 7);
        const raw = (hi - lo) / want;
        const mag = std.math.pow(f64, 10, @floor(@log10(raw)));
        const f = raw / mag;
        const step = mag * @as(f64, if (f <= 1) 1 else if (f <= 2) 2 else if (f <= 5) 5 else 10);
        const a = @floor(lo / step + 1e-9) * step;
        const b = @ceil(hi / step - 1e-9) * step;
        const digits = -@floor(@log10(step) + 1e-9);
        return .{ .lo = a, .hi = b, .step = step, .n = @intFromFloat(@round((b - a) / step) + 1), .decimals = o.decimals orelse @intFromFloat(std.math.clamp(digits, 0, 6)), .log = false };
    }

    fn tick(a: Axis, k: usize) f64 {
        const v = a.lo + a.step * @as(f64, @floatFromInt(k));
        return if (a.log) std.math.pow(f64, 10, v) else if (@abs(v) < a.step * 1e-6) 0 else v;
    }

    /// 0.01, 0.1, 1, 10: as many decimals as each needs.
    fn decimalsAt(a: Axis, k: usize) u8 {
        if (!a.log) return a.decimals;
        return @intFromFloat(std.math.clamp(-(a.lo + a.step * @as(f64, @floatFromInt(k))), 0, 6));
    }

    fn place(a: Axis, v: f64) f64 {
        const x = if (a.log) @log10(v) else v;
        return (x - a.lo) / (a.hi - a.lo);
    }
};

const Map = struct {
    plot: Rect,
    from: f64,
    to: f64,
    axis: Axis,

    fn x(m: Map, p: f64) f32 {
        return m.plot.x + @as(f32, @floatCast((p - m.from) / (m.to - m.from))) * m.plot.w;
    }
    fn y(m: Map, v: f64) f32 {
        return m.plot.bottom() - @as(f32, @floatCast(m.axis.place(v))) * m.plot.h;
    }
    fn position(m: Map, px: f32) f64 {
        return m.from + @as(f64, (px - m.plot.x) / @max(1, m.plot.w)) * (m.to - m.from);
    }
    fn nearest(m: Map, px: f32, n: usize, o: ChartOptions) usize {
        const p = m.position(px);
        const k = if (o.kind == .bar) @floor(p) else @round(p);
        return @intFromFloat(std.math.clamp(k, 0, @as(f64, @floatFromInt(n - 1))));
    }
};

fn moves(ui: *Ui, i: ui_mod.Inter, st: *ChartState, map: Map, all: f64, n: usize, o: ChartOptions) void {
    // The plain wheel belongs to the page.
    if (ui.mods.ctrl) ui.takeWheel(map.plot, i.id, .{ true, true, false, false });
    const w = ui.wheelOf(i.id).y;
    var by: f64 = if (w != 0) std.math.pow(f64, 1.25, -w) else 1;
    var about = if (w != 0) map.position(ui.mouse.x) else (map.from + map.to) / 2;
    if (i.focused) {
        const at = st.at orelse @as(usize, @intFromFloat(@round(map.from)));
        const old = st.at;
        while (ui.press(i.id, .right)) st.at = @min(n - 1, if (old == null) at else (st.at orelse at) + 1);
        while (ui.press(i.id, .left)) st.at = (st.at orelse at) -| 1;
        if (ui.press(i.id, .home)) st.at = 0;
        if (ui.press(i.id, .end)) st.at = n - 1;
        if (st.at != old) ui.again();
        while (ui.press(i.id, .equal) or ui.pressWith(i.id, .{ .shift = true }, .equal) or ui.press(i.id, .pad_add)) by *= 0.8;
        while (ui.press(i.id, .minus) or ui.press(i.id, .pad_subtract)) by *= 1.25;
        if (st.at) |a| about = @floatFromInt(a);
        if (ui.press(i.id, .@"0")) st.reset();
    }
    if (by != 1) {
        const least: f64 = @min(all, 4);
        const width = @max(least, (map.to - map.from) * by);
        if (width >= all) st.reset() else {
            const k = std.math.clamp((about - map.from) / (map.to - map.from), 0, 1);
            st.from = std.math.clamp(about - width * k, 0, all - width);
            st.to = st.from + width;
        }
        ui.again();
    }
    if (i.pressed) {
        if (i.clicks == 2) {
            st.reset();
            st.drag = null;
        } else st.drag = map.position(ui.mouse.x);
    } else if (!i.held) if (st.drag) |d| {
        st.drag = null;
        const e = std.math.clamp(map.position(ui.mouse.x), 0, all);
        var a = @min(d, e);
        var b = @max(d, e);
        if (o.kind == .bar) {
            a = @floor(a);
            b = @ceil(b);
        }
        if (ui.cancelled != i.id and @abs(map.x(d) - ui.mouse.x) > 6 and b - a >= 1) {
            st.from = a;
            st.to = b;
        }
        ui.again();
    };
}

fn legend(ui: *Ui, col: *layout.Stack, st: *ChartState, series: []const Series) void {
    const t = ui.theme;
    const h = @round(t.row * 0.8);
    var flow = layout.wrap(col.area, h, 4);
    var on: usize = 0;
    for (0..series.len) |k| on += @intFromBool(!st.hidden[k]);
    for (series, 0..) |s, k| {
        const r = flow.next(basic.textWidth(ui, s.name, .small) + h + 10);
        const i = ui.interact(r, ui.print("series-{d}", .{k}), .{ .role = .checkbox, .label = s.name, .checked = !st.hidden[k], .disabled = if (on == 1 and !st.hidden[k]) "One series has to stay" else null });
        if (i.clicked) {
            st.hidden[k] = !st.hidden[k];
            ui.again();
        }
        if (!i.visible) continue;
        if (i.hover and i.enabled) ui.ok(ui.list.roundRect(r, 6, t.hover));
        if (i.ring) ui.ok(ui.list.outline(r, 6, 1.5, t.focus));
        const c = colorOf(ui, s, k);
        const d = Rect.init(r.x + 6, r.y + h / 2 - 4.5, 9, 9);
        if (st.hidden[k]) ui.ok(ui.list.outline(d, 3, 1.5, t.muted)) else ui.ok(ui.list.roundRect(d, 3, c));
        ui.ok(ui.sys.label(ui.list, Rect.init(r.x + 20, r.y, r.w - 22, h), s.name, t.style(.small), if (st.hidden[k]) t.faint else t.text, .left));
    }
    _ = col.next(flow.height());
}

/// Names along the x axis, as many as fit side by side.
fn names(ui: *Ui, map: Map, n: usize, o: ChartOptions, tick: f32) void {
    const t = ui.theme;
    const plot = map.plot;
    const y = plot.bottom() + 4;
    if (o.labels.len > 0) {
        var widest: f32 = 20;
        const a: usize = @intFromFloat(@floor(map.from));
        const b = @min(n, @as(usize, @intFromFloat(@ceil(map.to))) + @intFromBool(o.kind == .line));
        for (o.labels[@min(a, o.labels.len)..@min(b, o.labels.len)]) |s| widest = @max(widest, basic.textWidth(ui, s, .tiny));
        const pitch = plot.w / @as(f32, @floatCast(map.to - map.from));
        widest = @min(widest, @max(60, pitch));
        const every: usize = @intFromFloat(@max(1, @ceil((widest + 10) / pitch)));
        var k = a - a % every;
        while (k < @min(b, o.labels.len)) : (k += every) {
            const x = map.x(@as(f64, @floatFromInt(k)) + @as(f64, if (o.kind == .bar) 0.5 else 0));
            if (x < plot.x - 1 or x > plot.right() + 1) continue;
            const w = @min(widest + 4, pitch * @as(f32, @floatFromInt(every)));
            ui.ok(ui.sys.label(ui.list, Rect.init(x - w / 2, y, w, tick), o.labels[k], t.style(.tiny), t.muted, .center));
        }
        return;
    }
    const lo = o.x_first + map.from * o.x_step;
    const hi = o.x_first + map.to * o.x_step;
    const a = Axis.of(@min(lo, hi), @max(lo, hi), .{}, plot.w * 0.6);
    for (0..a.n) |k| {
        const v = a.tick(k);
        const x = map.x((v - o.x_first) / o.x_step);
        if (x < plot.x - 1 or x > plot.right() + 1) continue;
        ui.ok(ui.sys.label(ui.list, Rect.init(x - 40, y, 80, tick), number(ui, v, a.decimals, ""), t.style(.tiny), t.muted, .center));
    }
}

fn lines(ui: *Ui, map: Map, s: Series, c: canvas.Color, first: usize, last_: usize, o: ChartOptions) void {
    const last = @min(last_, s.values.len);
    var pts: [512]Vec2 = undefined;
    var n: usize = 0;
    const many = @as(f32, @floatFromInt(last -| first)) > map.plot.w * 2;
    var end: ?Vec2 = null;
    var k = first;
    while (k < last) {
        var step: usize = 1;
        if (many) {
            // Everything in this pixel column: its lowest and highest, in order.
            const x = @floor(map.x(@floatFromInt(k)));
            var lo = k;
            var hi = k;
            var any = false;
            var j = k;
            while (j < last and @floor(map.x(@floatFromInt(j))) == x) : (j += 1) {
                if (!good(s.values[j], o)) continue;
                if (!any or s.values[j] < s.values[lo]) lo = j;
                if (!any or s.values[j] > s.values[hi]) hi = j;
                any = true;
            }
            step = @max(1, j - k);
            if (any) for ([2]usize{ @min(lo, hi), @max(lo, hi) }) |q| push(ui, &pts, &n, .{ .x = map.x(@floatFromInt(q)), .y = map.y(s.values[q]) }, c);
        } else if (good(s.values[k], o)) {
            push(ui, &pts, &n, .{ .x = map.x(@floatFromInt(k)), .y = map.y(s.values[k]) }, c);
        } else {
            flush(ui, &pts, n, c);
            n = 0;
        }
        if (n > 0) end = pts[n - 1];
        k += step;
    }
    flush(ui, &pts, n, c);
    // Where it is now.
    if (end) |e| mark(ui, e, c);
}

fn push(ui: *Ui, pts: *[512]Vec2, n: *usize, p: Vec2, c: canvas.Color) void {
    if (n.* == pts.len) {
        ui.ok(ui.list.polyline(pts, 2, c));
        pts[0] = pts[pts.len - 1];
        n.* = 1;
    }
    pts[n.*] = p;
    n.* += 1;
}

fn flush(ui: *Ui, pts: *const [512]Vec2, n: usize, c: canvas.Color) void {
    if (n == 1) ui.ok(ui.list.circle(pts[0].x, pts[0].y, 2, c));
    if (n > 1) ui.ok(ui.list.polyline(pts[0..n], 2, c));
}

fn mark(ui: *Ui, p: Vec2, c: canvas.Color) void {
    ui.ok(ui.list.circle(p.x, p.y, 6, alpha(ui.theme.popup, 1)));
    ui.ok(ui.list.circle(p.x, p.y, 4, c));
}

fn bars(ui: *Ui, map: Map, s: Series, c: canvas.Color, turn: f32, shown: f32, first: usize, last: usize, o: ChartOptions) void {
    const pitch = map.plot.w / @as(f32, @floatCast(map.to - map.from));
    const gap: f32 = 2;
    const w = std.math.clamp((pitch * 0.72 - gap * (shown - 1)) / shown, 1, 24);
    const all = w * shown + gap * (shown - 1);
    const base = map.y(if (o.log) std.math.pow(f64, 10, map.axis.lo) else 0);
    for (first..@min(last, s.values.len)) |k| {
        const v = s.values[k];
        if (!good(v, o) or v == 0) continue;
        const x = map.x(@as(f64, @floatFromInt(k)) + 0.5) - all / 2 + (w + gap) * turn;
        const y = map.y(v);
        const r = @min(4, w / 2);
        const box = if (y < base) Rect.init(x, y, w, base - y) else Rect.init(x, base, w, y - base);
        // Round where the value is, square on the line it stands on.
        ui.ok(ui.list.roundRectEx(box, if (y < base) .{ r, r, 0, 0 } else .{ 0, 0, r, r }, c));
    }
    ui.ok(ui.list.rect(Rect.init(map.plot.x, @round(base), map.plot.w, 1), ui.theme.stroke));
}

fn nameOf(ui: *Ui, k: usize, o: ChartOptions) []const u8 {
    if (k < o.labels.len) return o.labels[k];
    const v = o.x_first + o.x_step * @as(f64, @floatFromInt(k));
    const whole = @floor(o.x_step) == o.x_step and @floor(o.x_first) == o.x_first;
    const s = number(ui, v, if (whole) 0 else 2, "");
    return if (o.x_name.len > 0) ui.print("{s} {s}", .{ o.x_name, s }) else s;
}

/// The values at position `k`, in a small sheet beside the line.
fn readout(ui: *Ui, map: Map, st: *const ChartState, series: []const Series, k: usize, o: ChartOptions) void {
    const t = ui.theme;
    const x = map.x(@as(f64, @floatFromInt(k)) + @as(f64, if (o.kind == .bar) 0.5 else 0));
    if (x < map.plot.x - 1 or x > map.plot.right() + 1) return;
    if (o.kind == .line) ui.ok(ui.list.rect(Rect.init(@round(x), map.plot.y, 1, map.plot.h), alpha(t.muted, 0.6)));
    const lead = t.leading(.small);
    const digits = o.decimals orelse @min(6, map.axis.decimals + 2);
    const head = nameOf(ui, k, o);
    var w = basic.textWidth(ui, head, .small);
    var rows: f32 = 0;
    var texts: [MAX_SERIES][]const u8 = @splat("");
    for (series, 0..) |s, j| {
        if (st.hidden[j]) continue;
        const v = if (k < s.values.len) s.values[k] else std.math.nan(f32);
        texts[j] = if (std.math.isFinite(v)) number(ui, v, digits, o.suffix) else "no value";
        w = @max(w, basic.textWidth(ui, s.name, .small) + basic.textWidth(ui, texts[j], .small) + 36);
        rows += 1;
        if (o.kind == .line and good(v, o)) mark(ui, .{ .x = x, .y = map.y(v) }, colorOf(ui, s, j));
    }
    const h = lead * (rows + 1) + 14;
    var r = Rect.init(x + 14, map.plot.y + 6, w + 22, h);
    if (r.right() > map.plot.right()) r.x = x - 14 - r.w;
    if (r.x < 4) r.x = 4;
    if (!ui.beginTop()) return;
    defer ui.endOverlay();
    ui.ok(t.sheet(ui.list, r, 7, alpha(t.popup, 0.97), 6));
    var col = layout.column(layout.padded(r, 11, 7, 11, 7), .{});
    ui.ok(ui.sys.label(ui.list, col.next(lead), head, t.style(.small), t.muted, .left));
    for (series, 0..) |s, j| {
        if (st.hidden[j]) continue;
        const line = col.next(lead);
        ui.ok(ui.list.roundRect(Rect.init(line.x, line.y + lead / 2 - 4, 8, 8), 2.5, colorOf(ui, s, j)));
        ui.ok(ui.sys.label(ui.list, layout.padded(line, 15, 0, 0, 0), s.name, t.style(.small), t.text, .left));
        ui.ok(ui.sys.label(ui.list, line, texts[j], t.style(.small), t.text, .right));
    }
}

fn summary(ui: *Ui, series: []const Series, st: *const ChartState, o: ChartOptions, axis: Axis) []const u8 {
    // For screen readers and tests: the position read out, or the last values.
    const digits = o.decimals orelse @min(6, axis.decimals + 2);
    const head = if (st.at) |k| nameOf(ui, k, o) else "";
    var parts: [MAX_SERIES][]const u8 = @splat("");
    for (series, 0..) |s, j| {
        if (st.hidden[j] or s.values.len == 0) continue;
        parts[j] = number(ui, s.values[@min(st.at orelse (s.values.len - 1), s.values.len - 1)], digits, o.suffix);
    }
    // (each print goes right behind the last: together they are one string)
    const begin = ui.n_chars;
    if (head.len > 0) _ = ui.print("{s}: ", .{head});
    for (series, parts[0..series.len]) |s, v| {
        if (v.len > 0) _ = ui.print("{s} {s}; ", .{ s.name, v });
    }
    return ui.chars[begin..ui.n_chars];
}

/// 1,234.5; from a million on 1.2M.
fn number(ui: *Ui, v: f64, decimals: u8, suffix: []const u8) []const u8 {
    if (!std.math.isFinite(v)) return "no value";
    const a = @abs(v);
    if (a >= 1e15) return ui.print("{e:.2}{s}", .{ v, suffix });
    if (a >= 1e9) return ui.print("{d:.2}B{s}", .{ v / 1e9, suffix });
    if (a >= 1e6) return ui.print("{d:.2}M{s}", .{ v / 1e6, suffix });
    var buf: [40]u8 = undefined;
    const k = std.math.pow(f64, 10, @floatFromInt(decimals));
    const scaled: u64 = @intFromFloat(@round(a * k));
    const whole = scaled / @as(u64, @intFromFloat(k));
    const part = scaled % @as(u64, @intFromFloat(k));
    const s = std.fmt.bufPrint(&buf, "{d}", .{whole}) catch unreachable;
    var out: [64]u8 = undefined;
    var n: usize = 0;
    if (v < 0 and scaled > 0) {
        out[0] = '-';
        n = 1;
    }
    for (s, 0..) |c, i| {
        if (i > 0 and (s.len - i) % 3 == 0) {
            out[n] = ',';
            n += 1;
        }
        out[n] = c;
        n += 1;
    }
    if (decimals > 0) {
        out[n] = '.';
        n += 1;
        var div: u64 = @intFromFloat(k / 10);
        for (0..decimals) |_| {
            out[n] = '0' + @as(u8, @intCast((part / div) % 10));
            n += 1;
            div = @max(1, div / 10);
        }
    }
    return ui.print("{s}{s}", .{ out[0..n], suffix });
}

test "axes end on clean numbers around the values" {
    const a = Axis.of(3.2, 97, .{}, 300);
    try std.testing.expectEqual(@as(f64, 0), a.lo);
    try std.testing.expectEqual(@as(f64, 100), a.hi);
    const b = Axis.of(0.0012, 0.0019, .{}, 300);
    try std.testing.expect(b.lo <= 0.0012 + 1e-12 and b.hi >= 0.0019 - 1e-12 and b.decimals >= 4 and b.n >= 3);
    const c = Axis.of(5, 5, .{}, 300);
    try std.testing.expect(c.lo < 5 and c.hi > 5);
    const d = Axis.of(0.02, 40, .{ .log = true }, 300);
    try std.testing.expectEqual(@as(f64, -2), d.lo);
    try std.testing.expectEqual(@as(f64, 2), d.hi);
    try std.testing.expectApproxEqRel(@as(f64, 0.01), d.tick(0), 1e-9);
}
