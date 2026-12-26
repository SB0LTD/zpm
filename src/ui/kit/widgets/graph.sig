//! A canvas of nodes joined by lines. The screen owns the nodes and lines
//! and passes them each frame; the widget moves and selects nodes in place
//! and returns one event a frame for everything else.
//!
//! Mouse: drag a node (with all that are selected), drag from a port to
//! join, drag empty space to pan, Shift-drag for a box, wheel to zoom,
//! double click to open. Keyboard: arrows go from node to node, Ctrl-arrows
//! move, Space selects, Enter opens, C joins, E goes through a node's lines,
//! Delete removes, + - 0 F zoom.

const std = @import("std");
const canvas = @import("../canvas.sig");
const text = @import("../text.sig");
const ui_mod = @import("ui.sig");
const layout = @import("layout.sig");
const basic = @import("basic.sig");
const icons = @import("icons.sig");

const Ui = ui_mod.Ui;
const Rect = canvas.Rect;
const Vec2 = canvas.Vec2;
const Color = canvas.Color;
const alpha = canvas.withAlpha;

pub const MAX_NODES = 1024;
pub const MIN_ZOOM: f32 = 0.03;
pub const MAX_ZOOM: f32 = 3;
pub const NODE_WIDTH: f32 = 260;
pub const MIN_WIDTH: f32 = 180;
pub const MAX_WIDTH: f32 = 900;
const HEAD: f32 = 44;
const PORT_ROW: f32 = 22;
const LINE_ROW: f32 = 20;
const FOOT: f32 = 10;
/// Positions fall on this grid.
pub const GRID: f32 = 10;

pub const GraphPort = struct {
    name: []const u8,
    /// Ports of the same kind look the same; 0 is round, others are square.
    kind: u8 = 0,
};
pub const GraphLine = struct { name: []const u8, value: []const u8 };
pub const GraphNode = struct {
    /// Not 0, and the same for as long as the node is there.
    id: u32,
    x: f32,
    y: f32,
    /// 0: the usual size.
    w: f32 = 0,
    /// Notes only; other nodes are as high as what they hold.
    h: f32 = 0,
    title: []const u8,
    detail: []const u8 = "",
    lines: []const GraphLine = &.{},
    icon: icons.Icon = .cube,
    /// Which of the theme's 8 series colours.
    color: u3 = 0,
    inputs: []const GraphPort = &.{},
    outputs: []const GraphPort = &.{},
    state: enum { idle, running, done, failed } = .idle,
    /// While running: 0 to 1.
    part: ?f32 = null,
    faults: u16 = 0,
    warnings: u16 = 0,
    selected: bool = false,
    /// Text on the canvas instead of a card. `detail` is the text: lines
    /// that begin with "# " are headings, with "- " list items.
    note: bool = false,
    /// Notes: 5 to 100.
    opacity: u8 = 35,

    pub fn width(n: *const GraphNode) f32 {
        return if (n.w > 0) std.math.clamp(n.w, if (n.note) 80 else MIN_WIDTH, MAX_WIDTH) else NODE_WIDTH;
    }
};
/// Ends are places in the list of nodes and of their ports.
pub const GraphLink = struct {
    from: u16,
    out: u8 = 0,
    to: u16,
    in: u8 = 0,
    /// Something runs along it.
    active: bool = false,
    selected: bool = false,
};

/// Keep one in your state for each graph.
pub const GraphState = struct {
    /// Screen pixels per unit; 0: show everything at the next frame.
    zoom: f32 = 0,
    /// The point in the middle of the view.
    x: f32 = 0,
    y: f32 = 0,
    /// The node the keyboard is at.
    at: u32 = 0,
    map: bool = true,
    /// Nodes fall into line with others and the grid (Alt: not now).
    snap: bool = true,

    mode: enum { none, press, move, box, link, size } = .none,
    grab: Vec2 = .{ .x = 0, .y = 0 },
    /// Where the grabbed node was.
    home: Vec2 = .{ .x = 0, .y = 0 },
    grabbed: u32 = 0,
    port: u8 = 0,
    port_out: bool = true,
    /// Joining by keyboard: from the output `port` of this node.
    joining: u32 = 0,
    guide_x: ?f32 = null,
    guide_y: ?f32 = null,
    /// From the grabbed node's corner to the pointer.
    hold: Vec2 = .{ .x = 0, .y = 0 },

    pub fn fit(s: *GraphState) void {
        s.zoom = 0;
    }
    /// Bring a node into the middle.
    pub fn show(s: *GraphState, nodes: []GraphNode, id: u32, vertical: bool) void {
        const n = &nodes[indexOf(nodes, id) orelse return];
        s.at = id;
        s.x = n.x + n.width() / 2;
        s.y = n.y + graphHeight(n, vertical) / 2;
        s.zoom = std.math.clamp(s.zoom, 0.7, 1.5);
    }
};

pub const GraphOptions = struct {
    /// How narrow a drag of its edge makes a node, and how wide and high a
    /// note.
    min_width: f32 = MIN_WIDTH,
    max_note: f32 = MAX_WIDTH,
    name: []const u8 = "Graph",
    /// Lines run from top to bottom.
    vertical: bool = false,
    /// Look, but change nothing. The reason is shown when somebody tries.
    locked: ?[]const u8 = null,
    toolbar: bool = true,
    /// Why two ports cannot be joined; null: they can. Without it all can.
    ctx: ?*anyopaque = null,
    refuse: ?*const fn (ctx: ?*anyopaque, from: u16, out: u8, to: u16, in: u8) ?[]const u8 = null,
};

pub const GraphEvent = union(enum) {
    none,
    /// The selection or the place of the keyboard changed.
    selected,
    /// A drag or keys moved nodes; done now.
    moved,
    /// One node has another width (or height, of a note); done now.
    sized: u16,
    /// Double click or Enter.
    open: u16,
    connect: struct { from: u16, out: u8, to: u16, in: u8 },
    /// It was tried, and this is why it cannot be.
    refused: []const u8,
    /// A line was let go over empty space, at this point: offer steps.
    loose: struct { node: u16, port: u8, out: bool, x: f32, y: f32 },
    /// Delete, with these selected.
    remove,
    disconnect: u16,
    duplicate,
    /// The button for a tidy layout: call `arrange`.
    arrange,
    /// Right click; `node` null: on the canvas at x, y.
    menu: struct { node: ?u16, x: f32, y: f32 },
};

pub fn graphHeight(n: *const GraphNode, vertical: bool) f32 {
    if (n.note) return std.math.clamp(if (n.h > 0) n.h else 120, 40, 2000);
    const ports: f32 = if (vertical) 0 else @floatFromInt(@max(n.inputs.len, n.outputs.len));
    const lines: f32 = @floatFromInt(n.lines.len);
    return HEAD + ports * PORT_ROW + lines * LINE_ROW + if (ports + lines > 0) FOOT else 0;
}
fn boxOf(n: *const GraphNode, vertical: bool) Rect {
    return Rect.init(n.x, n.y, n.width(), graphHeight(n, vertical));
}
fn portAt(n: *const GraphNode, k: usize, out: bool, vertical: bool) Vec2 {
    const b = boxOf(n, vertical);
    const i: f32 = @floatFromInt(k);
    if (vertical) {
        const count: f32 = @floatFromInt(if (out) n.outputs.len else n.inputs.len);
        return .{ .x = b.x + b.w * (i + 1) / (count + 1), .y = if (out) b.bottom() else b.y };
    }
    return .{ .x = if (out) b.right() else b.x, .y = b.y + HEAD + PORT_ROW * (i + 0.5) };
}
fn indexOf(nodes: []const GraphNode, id: u32) ?usize {
    if (id == 0) return null;
    for (nodes, 0..) |*n, i| if (n.id == id) return i;
    return null;
}

const View = struct {
    ui: *Ui,
    rect: Rect,
    s: *GraphState,
    nodes: []GraphNode,
    links: []GraphLink,
    o: GraphOptions,
    /// Many nodes show: each is drawn simply, however near.
    plain: bool = false,

    fn sx(v: *const View, x: f32) f32 {
        return v.rect.x + v.rect.w / 2 + (x - v.s.x) * v.s.zoom;
    }
    fn sy(v: *const View, y: f32) f32 {
        return v.rect.y + v.rect.h / 2 + (y - v.s.y) * v.s.zoom;
    }
    fn point(v: *const View, p: Vec2) Vec2 {
        return .{ .x = v.sx(p.x), .y = v.sy(p.y) };
    }
    fn screen(v: *const View, r: Rect) Rect {
        const x = v.sx(r.x);
        const y = v.sy(r.y);
        return Rect.init(x, y, r.w * v.s.zoom, r.h * v.s.zoom);
    }
    fn world(v: *const View, p: Vec2) Vec2 {
        return .{ .x = (p.x - v.rect.x - v.rect.w / 2) / v.s.zoom + v.s.x, .y = (p.y - v.rect.y - v.rect.h / 2) / v.s.zoom + v.s.y };
    }
    fn box(v: *const View, i: usize) Rect {
        return boxOf(&v.nodes[i], v.o.vertical);
    }
    /// The node on top at a point of the graph.
    fn nodeAt(v: *const View, p: Vec2) ?usize {
        var best: ?usize = null;
        for (v.nodes, 0..) |*n, i| if (v.box(i).inset(-8).contains(p.x, p.y)) {
            if (best == null or n.selected or !v.nodes[best.?].selected) best = i;
        };
        return best;
    }
    fn count(v: *const View) usize {
        var n: usize = 0;
        for (v.nodes) |*x| n += @intFromBool(x.selected);
        return n;
    }
    fn only(v: *View, i: ?usize) void {
        for (v.nodes, 0..) |*n, k| n.selected = i == k;
        for (v.links) |*l| l.selected = false;
    }
    fn refuse(v: *const View, from: usize, out: u8, to: usize, in: u8) ?[]const u8 {
        if (from == to) return "A node cannot be joined to itself.";
        const f = v.o.refuse orelse return null;
        return f(v.o.ctx, @intCast(from), out, @intCast(to), in);
    }

    const End = struct { node: usize, port: u8 };
    const Aim = struct { end: ?End = null, why: ?[]const u8 = null };
    /// Where a line that is being pulled would go.
    fn aim(v: *const View, from: usize, port: u8, out: bool, p: Vec2) Aim {
        const i = v.nodeAt(p) orelse return .{};
        const n = &v.nodes[i];
        const ports = if (out) n.inputs else n.outputs;
        if (i == from) return .{ .why = "A node cannot be joined to itself." };
        if (ports.len == 0) return .{ .why = if (out) "Nothing can go into this." else "Nothing comes out of this." };
        // The nearest port first; else any that fits.
        var order: [32]u8 = undefined;
        const count_ = @min(ports.len, order.len);
        for (0..count_) |k| order[k] = @intCast(k);
        for (1..count_) |k| {
            var j = k;
            while (j > 0 and v.far(i, order[j], !out, p) < v.far(i, order[j - 1], !out, p)) : (j -= 1) std.mem.swap(u8, &order[j], &order[j - 1]);
        }
        var why: ?[]const u8 = null;
        for (order[0..count_]) |k| {
            const no = if (out) v.refuse(from, port, i, k) else v.refuse(i, k, from, port);
            if (no == null) return .{ .end = .{ .node = i, .port = k } };
            why = why orelse no;
        }
        return .{ .why = why };
    }
    fn far(v: *const View, i: usize, k: u8, out: bool, p: Vec2) f32 {
        const q = portAt(&v.nodes[i], k, out, v.o.vertical);
        return @abs(q.x - p.x) + @abs(q.y - p.y);
    }

    /// Points of a line, in screen pixels.
    fn curve(v: *const View, a: Vec2, b: Vec2, out: []Vec2) []Vec2 {
        const p = v.point(a);
        const q = v.point(b);
        const dx = q.x - p.x;
        const dy = q.y - p.y;
        const along = if (v.o.vertical) dy else dx;
        const z = v.s.zoom;
        const bend = std.math.clamp(@abs(along) * 0.5, @min(36 * z, (@abs(dx) + @abs(dy)) * 0.5), 220 * z) * @as(f32, if (along < 0) 1.4 else 1);
        const c = if (v.o.vertical) Vec2{ .x = p.x, .y = p.y + bend } else Vec2{ .x = p.x + bend, .y = p.y };
        const d = if (v.o.vertical) Vec2{ .x = q.x, .y = q.y - bend } else Vec2{ .x = q.x - bend, .y = q.y };
        const n: usize = @intFromFloat(std.math.clamp((@abs(dx) + @abs(dy)) / 14, 4, @as(f32, @floatFromInt(out.len - 1))));
        for (out[0 .. n + 1], 0..) |*r, i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            const u = 1 - t;
            const k = [4]f32{ u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t };
            r.* = .{ .x = k[0] * p.x + k[1] * c.x + k[2] * d.x + k[3] * q.x, .y = k[0] * p.y + k[1] * c.y + k[2] * d.y + k[3] * q.y };
        }
        return out[0 .. n + 1];
    }
    fn ends(v: *const View, l: *const GraphLink) ?[2]Vec2 {
        if (l.from >= v.nodes.len or l.to >= v.nodes.len) return null;
        const a = &v.nodes[l.from];
        const b = &v.nodes[l.to];
        if (l.out >= a.outputs.len or l.in >= b.inputs.len) return null;
        return .{ portAt(a, l.out, true, v.o.vertical), portAt(b, l.in, false, v.o.vertical) };
    }
    fn linkAt(v: *const View, p: Vec2) ?usize {
        var best: f32 = 8;
        var found: ?usize = null;
        var pts: [33]Vec2 = undefined;
        for (v.links, 0..) |*l, i| {
            const e = v.ends(l) orelse continue;
            const c = v.curve(e[0], e[1], &pts);
            for (c[0 .. c.len - 1], c[1..]) |a, b| {
                const dx = b.x - a.x;
                const dy = b.y - a.y;
                const t = std.math.clamp(((p.x - a.x) * dx + (p.y - a.y) * dy) / @max(0.001, dx * dx + dy * dy), 0, 1);
                const d = std.math.hypot(a.x + dx * t - p.x, a.y + dy * t - p.y);
                if (d < best) {
                    best = d;
                    found = i;
                }
            }
        }
        return found;
    }
    fn bounds(v: *const View) ?Rect {
        if (v.nodes.len == 0) return null;
        var r = v.box(0);
        for (1..v.nodes.len) |i| {
            const b = v.box(i);
            const x = @min(r.x, b.x);
            const y = @min(r.y, b.y);
            r = Rect.init(x, y, @max(r.right(), b.right()) - x, @max(r.bottom(), b.bottom()) - y);
        }
        return r;
    }
    fn fitAll(v: *View) void {
        const b = v.bounds() orelse Rect.init(-100, -100, 200, 200);
        // Below there is room for the overview and the buttons.
        const foot: f32 = if (v.rect.h > 400) 145 else 55;
        v.s.zoom = std.math.clamp(@min((v.rect.w - 80) / @max(1, b.w), (v.rect.h - 45 - foot) / @max(1, b.h)), MIN_ZOOM, 1);
        v.s.x = b.x + b.w / 2;
        v.s.y = b.y + b.h / 2 + (foot - 45) / 2 / v.s.zoom;
    }
    /// The view follows the keyboard.
    fn reveal(v: *View, i: usize) void {
        const b = v.box(i);
        const half_w = v.rect.w / 2 / v.s.zoom - 30 / v.s.zoom;
        const half_h = v.rect.h / 2 / v.s.zoom - 50 / v.s.zoom;
        v.s.x = if (b.w > 2 * half_w) b.x + b.w / 2 else std.math.clamp(v.s.x, b.right() - half_w, b.x + half_w);
        v.s.y = if (b.h > 2 * half_h) b.y + b.h / 2 else std.math.clamp(v.s.y, b.bottom() - half_h, b.y + half_h);
    }
    /// The next node in a direction: near, and rather straight ahead.
    fn toward(v: *const View, from: usize, dx: f32, dy: f32) ?usize {
        const a = v.box(from);
        const ax = a.x + a.w / 2;
        const ay = a.y + a.h / 2;
        var best: f32 = std.math.inf(f32);
        var found: ?usize = null;
        for (0..v.nodes.len) |i| {
            if (i == from) continue;
            const b = v.box(i);
            const x = b.x + b.w / 2 - ax;
            const y = b.y + b.h / 2 - ay;
            const ahead = x * dx + y * dy;
            const aside = @abs(x * dy) + @abs(y * dx);
            if (ahead <= 0 or aside > ahead * 3) continue;
            const d = ahead + aside * 2;
            if (d < best) {
                best = d;
                found = i;
            }
        }
        return found;
    }
    fn shift(v: *View, dx: f32, dy: f32) void {
        for (v.nodes) |*n| if (n.selected) {
            n.x += dx;
            n.y += dy;
        };
    }
    /// Move `p` into line with other nodes, else to the grid.
    fn snapped(v: *View, i: usize, p: Vec2) Vec2 {
        v.s.guide_x = null;
        v.s.guide_y = null;
        if (!v.s.snap or v.ui.mods.alt) return p;
        const b = v.box(i);
        var out = Vec2{ .x = @round(p.x / GRID) * GRID, .y = @round(p.y / GRID) * GRID };
        var near_x: f32 = 7 / v.s.zoom;
        var near_y = near_x;
        const seen = v.screenWorld();
        for (v.nodes, 0..) |*n, k| {
            if (n.selected or k == i) continue;
            const c = v.box(k);
            if (c.right() < seen.x or c.x > seen.right() or c.bottom() < seen.y or c.y > seen.bottom()) continue;
            for ([_]f32{ 0, 0.5, 1 }) |t| {
                const x = c.x + c.w * t;
                const d = @abs(p.x + b.w * t - x);
                if (d < near_x) {
                    near_x = d;
                    out.x = x - b.w * t;
                    v.s.guide_x = x;
                }
                const y = c.y + c.h * t;
                const e = @abs(p.y + b.h * t - y);
                if (e < near_y) {
                    near_y = e;
                    out.y = y - b.h * t;
                    v.s.guide_y = y;
                }
            }
        }
        return out;
    }
    fn screenWorld(v: *const View) Rect {
        const w = v.rect.w / v.s.zoom;
        const h = v.rect.h / v.s.zoom;
        return Rect.init(v.s.x - w / 2, v.s.y - h / 2, w, h);
    }
};

pub fn graph(ui: *Ui, rect: Rect, key: []const u8, s: *GraphState, nodes: []GraphNode, links: []GraphLink, o: GraphOptions) GraphEvent {
    // (it reads from left to right in every language)
    const own = ui.island(rect);
    defer ui.mainland(own);
    ui.push(key);
    defer ui.pop();
    var v: View = .{ .ui = ui, .rect = rect, .s = s, .nodes = nodes, .links = links, .o = o };
    var event: GraphEvent = .none;
    if (s.zoom <= 0 and rect.w > 100 and rect.h > 100) v.fitAll();
    if (s.zoom <= 0) s.zoom = 1;
    s.zoom = std.math.clamp(s.zoom, MIN_ZOOM, MAX_ZOOM);
    var at = indexOf(nodes, s.at);
    if (at == null) s.at = 0;
    if (indexOf(nodes, s.joining) == null) s.joining = 0;
    if (s.mode != .none and s.grabbed != 0 and indexOf(nodes, s.grabbed) == null) s.mode = .none;
    if (nodes.len > MAX_NODES) {
        ui.fail(error.ElementsFull);
        return .none;
    }

    const i = ui.interact(rect, "view", .{
        .role = .chart,
        .label = o.name,
        .value = if (at) |k| spoken(&v, k) else ui.print("{d} nodes, {d} lines", .{ nodes.len, links.len }),
        .note = o.locked orelse "",
        .activate = false,
        .cursor = if (s.mode == .press) .move else .arrow,
    });
    ui.takeWheel(rect, i.id, @splat(true));

    // ── Zoom and pan ──
    const wheel = ui.wheelOf(i.id);
    if (wheel.y != 0) zoomAt(&v, ui.mouse, std.math.pow(f32, 1.18, wheel.y));
    if (wheel.x != 0) s.x -= wheel.x * 60 / s.zoom;
    if (i.pressed) {
        s.grab = ui.mouse;
        s.grabbed = 0;
        s.mode = if (ui.mods.shift) .box else .press;
        // A box keeps its corner in the graph when the view moves.
        s.home = if (s.mode == .box) v.world(ui.mouse) else .{ .x = s.x, .y = s.y };
    }
    if (s.mode == .press and i.held) {
        s.x = s.home.x - (ui.mouse.x - s.grab.x) / s.zoom;
        s.y = s.home.y - (ui.mouse.y - s.grab.y) / s.zoom;
    }
    if (i.clicked and !i.by_key and s.mode == .press and far(ui.mouse, s.grab) < 4) {
        v.only(null);
        if (v.linkAt(ui.mouse)) |l| links[l].selected = true;
        event = .selected;
    }
    if (i.right_clicked) {
        const p = v.world(ui.mouse);
        event = .{ .menu = .{ .node = null, .x = p.x, .y = p.y } };
    }

    // ── Keys ──
    if (i.focused) {
        const e = keys(&v, i.id, &at);
        if (e != .none) event = e;
    }

    ui.ok(ui.list.pushRoundClip(rect, ui.theme.radius));
    backdrop(&v);
    drawLinks(&v);
    // Selected nodes lie on top (as the selection was before this frame).
    var on_top: [MAX_NODES]bool = undefined;
    var shown: usize = 0;
    for (nodes, 0..) |*n, k| {
        on_top[k] = n.selected;
        shown += @intFromBool(ui.list.visible(v.screen(v.box(k))));
    }
    v.plain = shown > 150;
    for (0..2) |pass| for (0..nodes.len) |k| if (on_top[k] == (pass == 1)) {
        const e = node(&v, k, i);
        if (e != .none) event = e;
    };

    // ── What is being dragged ──
    const e = drag(&v, i);
    if (e != .none) event = e;
    if (o.toolbar) {
        const f = tools(&v);
        if (f != .none) event = f;
    }
    if (s.map and nodes.len > 1 and rect.w > 420 and rect.h > 300) miniMap(&v);
    ui.ok(ui.list.popClip());
    ui.ok(ui.list.outline(rect, ui.theme.radius, 1, ui.theme.edge(ui.theme.accent, 0.2)));
    if (i.ring) ui.ok(ui.theme.focusRing(ui.list, rect, ui.theme.radius));
    if (o.locked != null) switch (event) {
        .none, .selected, .open, .menu, .refused => {},
        else => event = .{ .refused = o.locked.? },
    };
    if (event != .none) ui.again();
    return event;
}

fn far(a: Vec2, b: Vec2) f32 {
    return @max(@abs(a.x - b.x), @abs(a.y - b.y));
}
fn zoomAt(v: *View, p: Vec2, by: f32) void {
    const before = v.world(p);
    v.s.zoom = std.math.clamp(v.s.zoom * by, MIN_ZOOM, MAX_ZOOM);
    const after = v.world(p);
    v.s.x += before.x - after.x;
    v.s.y += before.y - after.y;
    v.ui.again();
}

/// What a screen reader says at a node.
fn spoken(v: *const View, k: usize) []const u8 {
    const n = &v.nodes[k];
    const ui = v.ui;
    const what = if (n.note) "note" else n.detail;
    return ui.print("{s}, {s}{s}{s}{s}{s}", .{
        n.title,
        what,
        if (n.selected) ", selected" else "",
        switch (n.state) {
            .idle => "",
            .running => ", running",
            .done => ", done",
            .failed => ", failed",
        },
        if (n.faults > 0) ui.print(", {d} faults", .{n.faults}) else if (n.warnings > 0) ui.print(", {d} warnings", .{n.warnings}) else "",
        if (v.s.joining != 0) ", choose where the line goes" else "",
    });
}

fn keys(v: *View, id: ui_mod.Id, at: *?usize) GraphEvent {
    const ui = v.ui;
    const s = v.s;
    var event: GraphEvent = .none;
    const Dir = struct { k: ui_mod.Key, x: f32, y: f32 };
    for ([_]Dir{ .{ .k = .left, .x = -1, .y = 0 }, .{ .k = .right, .x = 1, .y = 0 }, .{ .k = .up, .x = 0, .y = -1 }, .{ .k = .down, .x = 0, .y = 1 } }) |d| {
        while (ui.press(id, d.k)) event = go(v, at, if (at.*) |k| v.toward(k, d.x, d.y) else first(v), false);
        while (ui.pressWith(id, .{ .shift = true }, d.k)) event = go(v, at, if (at.*) |k| v.toward(k, d.x, d.y) else first(v), true);
        while (ui.pressWith(id, .{ .ctrl = true }, d.k)) {
            if (v.count() == 0) if (at.*) |k| {
                v.nodes[k].selected = true;
            };
            if (v.count() == 0) continue;
            if (v.o.locked == null) v.shift(d.x * GRID, d.y * GRID);
            if (at.*) |k| v.reveal(k);
            event = .moved;
        }
    }
    if (ui.press(id, .home)) event = go(v, at, first(v), false);
    if (ui.press(id, .end) and v.nodes.len > 0) event = go(v, at, v.nodes.len - 1, false);
    if (ui.press(id, .space)) {
        ui.eat_space = true;
        if (at.*) |k| {
            v.nodes[k].selected = !v.nodes[k].selected;
            event = .selected;
        }
    }
    if (ui.pressWith(id, .{ .ctrl = true }, .a)) {
        for (v.nodes) |*n| n.selected = true;
        event = .selected;
    }
    if (ui.press(id, .enter)) if (at.*) |k| {
        if (indexOf(v.nodes, s.joining)) |from| {
            const c = v.box(k);
            const a = v.aim(from, s.port, true, .{ .x = c.x + 1, .y = c.y + 1 });
            s.joining = 0;
            event = if (a.end) |x| .{ .connect = .{ .from = @intCast(from), .out = s.port, .to = @intCast(x.node), .in = x.port } } else .{ .refused = a.why orelse "These cannot be joined." };
        } else event = .{ .open = @intCast(k) };
    };
    if (ui.press(id, .c)) if (at.*) |k| {
        const n = &v.nodes[k];
        if (n.outputs.len == 0) event = .{ .refused = "Nothing comes out of this." } else if (s.joining == n.id) {
            s.port = @intCast((s.port + 1) % n.outputs.len);
        } else {
            s.joining = n.id;
            s.port = 0;
        }
    };
    if (ui.press(id, .e)) if (at.*) |k| {
        // The lines of this node, one after the other.
        var from: usize = 0;
        for (v.links, 0..) |*l, x| if (l.selected) {
            from = x + 1;
        };
        v.only(null);
        for (0..v.links.len) |x| {
            const l = &v.links[(from + x) % v.links.len];
            if (l.from != k and l.to != k) continue;
            l.selected = true;
            break;
        }
        event = .selected;
    };
    if (s.joining != 0 or v.count() > 0 or s.mode == .move or s.mode == .link) if (ui.press(id, .escape)) {
        if (s.mode == .move) if (indexOf(v.nodes, s.grabbed)) |g| v.shift(s.home.x - v.nodes[g].x, s.home.y - v.nodes[g].y);
        if (s.joining == 0 and s.mode == .none) v.only(null);
        s.mode = .none;
        s.joining = 0;
        event = .selected;
    };
    if (ui.press(id, .delete) or ui.press(id, .backspace)) {
        for (v.links, 0..) |*l, x| if (l.selected) return .{ .disconnect = @intCast(x) };
        if (v.count() == 0) if (at.*) |k| {
            v.nodes[k].selected = true;
        };
        if (v.count() > 0) event = .remove;
    }
    if (ui.pressWith(id, .{ .ctrl = true }, .d) and v.count() > 0) event = .duplicate;
    const mid = Vec2{ .x = v.rect.x + v.rect.w / 2, .y = v.rect.y + v.rect.h / 2 };
    while (ui.press(id, .equal) or ui.press(id, .pad_add) or ui.pressWith(id, .{ .shift = true }, .equal)) zoomAt(v, mid, 1.25);
    while (ui.press(id, .minus) or ui.press(id, .pad_subtract)) zoomAt(v, mid, 0.8);
    if (ui.press(id, .@"0")) zoomAt(v, mid, 1 / s.zoom);
    if (ui.press(id, .f)) v.fitAll();
    if (ui.press(id, .m)) s.map = !s.map;
    return event;
}
fn first(v: *const View) ?usize {
    // The one nearest the middle of the view.
    var best: f32 = std.math.inf(f32);
    var found: ?usize = null;
    for (0..v.nodes.len) |i| {
        const b = v.box(i);
        const d = std.math.hypot(b.x + b.w / 2 - v.s.x, b.y + b.h / 2 - v.s.y);
        if (d < best) {
            best = d;
            found = i;
        }
    }
    return found;
}
fn go(v: *View, at: *?usize, to: ?usize, more: bool) GraphEvent {
    const k = to orelse return .none;
    if (v.s.joining == 0) {
        if (!more) v.only(null);
        v.nodes[k].selected = true;
    }
    at.* = k;
    v.s.at = v.nodes[k].id;
    v.reveal(k);
    return .selected;
}

fn drag(v: *View, i: ui_mod.Inter) GraphEvent {
    const ui = v.ui;
    const s = v.s;
    const t = ui.theme;
    if (s.mode == .none) return .none;
    const over_ = ui.active == 0;
    const cancelled = ui.cancelled != 0;
    const m = v.world(ui.mouse);
    if (!over_ and (s.mode == .move or s.mode == .link or s.mode == .box)) {
        // Near an edge the view moves along.
        const speed = ui.dt * 0.6 / s.zoom;
        const p = ui.mouse;
        const x: f32 = if (p.x < v.rect.x + 24) -1 else if (p.x > v.rect.right() - 24) 1 else 0;
        const y: f32 = if (p.y < v.rect.y + 24) -1 else if (p.y > v.rect.bottom() - 24) 1 else 0;
        if ((x != 0 or y != 0) and far(p, s.grab) > 4) {
            s.x += x * speed;
            s.y += y * speed;
            ui.again();
        }
    }
    switch (s.mode) {
        .press => if (over_) {
            s.mode = .none;
        },
        .box => {
            const a = s.home;
            const r = Rect.init(@min(a.x, m.x), @min(a.y, m.y), @abs(a.x - m.x), @abs(a.y - m.y));
            if (over_) {
                s.mode = .none;
                if (cancelled) return .none;
                if (!ui.mods.ctrl) v.only(null);
                for (v.nodes, 0..) |*n, k| {
                    const x = v.box(k).intersect(r);
                    if (x.w > 0 and x.h > 0) n.selected = true;
                }
                return .selected;
            }
            const b = v.screen(r);
            ui.ok(ui.list.rect(b, t.selection));
            ui.ok(ui.list.outline(b, 0, 1, t.accent));
        },
        .move, .size => {
            const k = indexOf(v.nodes, s.grabbed).?;
            const n = &v.nodes[k];
            const moved = far(ui.mouse, s.grab) >= 4;
            if (over_) {
                const how = s.mode;
                s.mode = .none;
                s.guide_x = null;
                s.guide_y = null;
                if (how == .size) return if (n.width() != s.home.x or graphHeight(n, v.o.vertical) != s.home.y) .{ .sized = @intCast(k) } else .none;
                if (cancelled) {
                    v.shift(s.home.x - n.x, s.home.y - n.y);
                    return .none;
                }
                return if (n.x != s.home.x or n.y != s.home.y) .moved else .none;
            }
            const still = if (s.mode == .move) n.x == s.home.x and n.y == s.home.y else n.width() == s.home.x and graphHeight(n, v.o.vertical) == s.home.y;
            if (!moved and still) return .none;
            if (v.o.locked) |why| {
                hint(v, why);
                return .none;
            }
            const g = s.grab;
            if (s.mode == .size) {
                n.w = std.math.clamp(@round((s.home.x + (ui.mouse.x - g.x) / s.zoom) / GRID) * GRID, if (n.note) 80 else v.o.min_width, if (n.note) v.o.max_note else MAX_WIDTH);
                if (n.note) n.h = std.math.clamp(@round((s.home.y + (ui.mouse.y - g.y) / s.zoom) / GRID) * GRID, 40, if (v.o.max_note < MAX_WIDTH) v.o.max_note else 2000);
                return .none;
            }
            const to = v.snapped(k, .{ .x = m.x - s.hold.x, .y = m.y - s.hold.y });
            v.shift(to.x - n.x, to.y - n.y);
            if (s.guide_x) |x| ui.ok(ui.list.line(v.sx(x), v.rect.y, v.sx(x), v.rect.bottom(), 1, alpha(t.accent, 0.7)));
            if (s.guide_y) |y| ui.ok(ui.list.line(v.rect.x, v.sy(y), v.rect.right(), v.sy(y), 1, alpha(t.accent, 0.7)));
        },
        .link => {
            const k = indexOf(v.nodes, s.grabbed).?;
            const a = v.aim(k, s.port, s.port_out, m);
            if (over_) {
                s.mode = .none;
                if (cancelled or far(ui.mouse, s.grab) < 4) return .none;
                if (a.end) |e| return .{ .connect = if (s.port_out) .{ .from = @intCast(k), .out = s.port, .to = @intCast(e.node), .in = e.port } else .{ .from = @intCast(e.node), .out = e.port, .to = @intCast(k), .in = s.port } };
                if (a.why) |why| return .{ .refused = why };
                if (!v.rect.contains(ui.mouse.x, ui.mouse.y)) return .none;
                return .{ .loose = .{ .node = @intCast(k), .port = s.port, .out = s.port_out, .x = m.x, .y = m.y } };
            }
            const from = portAt(&v.nodes[k], s.port, s.port_out, v.o.vertical);
            const to = if (a.end) |e| portAt(&v.nodes[e.node], e.port, !s.port_out, v.o.vertical) else m;
            var pts: [33]Vec2 = undefined;
            const c = if (a.why != null) t.tone(.bad).ink else t.accent;
            const line = if (s.port_out) v.curve(from, to, &pts) else v.curve(to, from, &pts);
            ui.ok(ui.list.polyline(line, 2.5, c));
            const q = v.point(to);
            ui.ok(ui.list.circle(q.x, q.y, 5, c));
            if (a.why) |why| hint(v, why);
        },
        .none => {},
    }
    if (!over_ and i.id != 0) ui.out.cursor = switch (s.mode) {
        .size => .resize_h,
        .link => .cross,
        .box => .cross,
        else => .move,
    };
    return .none;
}

/// A few words beside the pointer.
fn hint(v: *View, why: []const u8) void {
    const ui = v.ui;
    const t = ui.theme;
    const w = @min(320, basic.textWidth(ui, why, .small) + 20);
    const x = std.math.clamp(ui.mouse.x + 14, v.rect.x + 4, @max(v.rect.x + 4, v.rect.right() - w - 4));
    const y = std.math.clamp(ui.mouse.y + 18, v.rect.y + 4, @max(v.rect.y + 4, v.rect.bottom() - 32));
    const r = Rect.init(x, y, w, 28);
    ui.ok(t.sheet(ui.list, r, 7, t.popup, 4));
    ui.ok(ui.sys.label(ui.list, r.inset(4), why, t.style(.small), t.tone(.bad).ink, .center));
    ui.describe(r, "hint", .{ .role = .tooltip, .label = why });
}

fn backdrop(v: *View) void {
    const ui = v.ui;
    const t = ui.theme;
    ui.ok(ui.list.rect(v.rect, alpha(t.well, if (t.options.mode == .contrast) 1 else 0.5)));
    // Dots to see the canvas move; not too many.
    var step: f32 = 40;
    while (step * v.s.zoom < 52) step *= 2;
    const seen = v.screenWorld();
    const size: f32 = if (t.options.mode == .contrast) 2 else 1.5;
    var y = @floor(seen.y / step) * step;
    while (y < seen.bottom()) : (y += step) {
        var x = @floor(seen.x / step) * step;
        while (x < seen.right()) : (x += step) ui.ok(ui.list.rect(Rect.init(@round(v.sx(x)), @round(v.sy(y)), size, size), alpha(t.muted, 0.35)));
    }
}

fn drawLinks(v: *View) void {
    const ui = v.ui;
    const t = ui.theme;
    const z = v.s.zoom;
    // With many lines each gets fewer points: all of them have to fit.
    var room: [33]Vec2 = undefined;
    const pts = room[0..std.math.clamp(24000 / @max(1, v.links.len), 9, room.len)];
    for (0..2) |pass| for (v.links, 0..) |*l, k| {
        if (l.selected != (pass == 1)) continue;
        const e = v.ends(l) orelse continue;
        const c = v.curve(e[0], e[1], pts);
        var r = Rect.init(@min(c[0].x, c[c.len - 1].x), @min(c[0].y, c[c.len - 1].y), @abs(c[0].x - c[c.len - 1].x), @abs(c[0].y - c[c.len - 1].y));
        r = r.inset(-60 * z);
        if (v.links.len <= 1500) {
            ui.pushIndex(k);
            ui.describe(r, "line", .{ .role = .link, .label = ui.print("{s} to {s}", .{ v.nodes[l.from].title, v.nodes[l.to].title }), .value = v.nodes[l.to].inputs[l.in].name, .selected = l.selected });
            ui.pop();
        }
        if (!ui.list.visible(r)) continue;
        const kind = v.nodes[l.from].outputs[l.out].kind;
        const near = v.nodes[l.from].selected or v.nodes[l.to].selected;
        const color = if (l.selected) t.focus else if (l.active) t.tone(.info).ink else if (near) t.accent else alpha(portColor(v, kind), if (t.options.mode == .contrast) 1 else 0.65);
        const w = std.math.clamp(2 * z, 1, 3) + @as(f32, if (l.selected or l.active) 1 else 0);
        // A selected line has a halo: its colour alone may look like another's.
        if (l.selected) ui.ok(ui.list.polyline(c, w + 7, alpha(t.focus, 0.3)));
        if (kind == 0 or z < 0.35 or v.links.len > 300) ui.ok(ui.list.polyline(c, w, color)) else {
            // The second kind of line is broken.
            var j: usize = 0;
            while (j + 1 < c.len) : (j += 2) ui.ok(ui.list.polyline(c[j .. j + 2], w, color));
        }
        if (l.active and t.motion and z > 0.2) {
            const p = @as(f32, @floatFromInt(ui.now % 1200)) / 1200;
            for (0..3) |d| {
                const f = @mod(p + @as(f32, @floatFromInt(d)) / 3, 1) * @as(f32, @floatFromInt(c.len - 1));
                const j: usize = @min(c.len - 2, @as(usize, @intFromFloat(f)));
                const u = f - @as(f32, @floatFromInt(j));
                ui.ok(ui.list.circle(c[j].x + (c[j + 1].x - c[j].x) * u, c[j].y + (c[j + 1].y - c[j].y) * u, 2 + 2 * @min(1, z), color));
            }
            ui.wakeAt(ui.now + 30);
        }
    };
}
fn portColor(v: *const View, kind: u8) Color {
    const t = v.ui.theme;
    return if (t.options.mode == .contrast) t.text else if (kind == 0) t.muted else t.series[(kind * 3) % 8];
}

fn words(v: *const View, r: Rect, str: []const u8, size: f32, weight: text.Weight, c: Color, how: text.Align) void {
    if (str.len == 0 or r.w < 6) return;
    // Half steps, so that a zoom does not fill the glyph store.
    const s = @round(size * v.s.zoom * 2) / 2;
    v.ui.ok(v.ui.sys.label(v.ui.list, r, str, .{ .size = s, .weight = weight }, c, how));
}

fn node(v: *View, k: usize, all: ui_mod.Inter) GraphEvent {
    const ui = v.ui;
    const t = ui.theme;
    const s = v.s;
    const n = &v.nodes[k];
    const z = s.zoom;
    const r = v.screen(v.box(k));
    var event: GraphEvent = .none;
    ui.pushIndex(n.id);
    defer ui.pop();
    const i = ui.interact(r, "node", .{
        .role = .card,
        .label = n.title,
        .value = if (n.note) n.detail else ui.print("{s}{s}", .{ n.detail, switch (n.state) {
            .idle => "",
            .running => ", running",
            .done => ", done",
            .failed => ", failed",
        } }),
        .note = if (n.faults + n.warnings > 0) ui.print("{d} faults, {d} warnings", .{ n.faults, n.warnings }) else "",
        .focus = .keep,
        .selected = n.selected,
        .activate = false,
        .cursor = .move,
    });
    if (i.pressed or i.right_clicked) {
        if (!all.focused) ui.setFocus(all.id);
        s.at = n.id;
    }
    if (i.pressed) {
        s.mode = .move;
        s.grabbed = n.id;
        s.grab = ui.mouse;
        s.home = .{ .x = n.x, .y = n.y };
        const m = v.world(ui.mouse);
        s.hold = .{ .x = m.x - n.x, .y = m.y - n.y };
        if (ui.mods.ctrl or ui.mods.shift) {
            n.selected = !n.selected;
            // (one that was just let go is not dragged)
            if (!n.selected) s.mode = .none;
        } else if (!n.selected) v.only(k);
        event = .selected;
    }
    if (i.clicked and !ui.mods.ctrl and !ui.mods.shift and far(ui.mouse, s.grab) < 4) {
        if (v.count() > 1) v.only(k);
        event = if (i.clicks == 2) .{ .open = @intCast(k) } else .selected;
    }
    if (i.right_clicked) {
        if (!n.selected) v.only(k);
        const m = v.world(ui.mouse);
        event = .{ .menu = .{ .node = @intCast(k), .x = m.x, .y = m.y } };
    }
    if (!i.visible) return event;

    const color = t.series[n.color];
    const radius = @min(t.radius, 10) * @min(1, z);
    const strong = t.options.mode == .contrast;
    if (n.note) {
        const a = @as(f32, @floatFromInt(std.math.clamp(n.opacity, 5, 100))) / 100;
        ui.ok(ui.list.roundRect(r, radius, if (strong) t.surface else alpha(color, a)));
        ui.ok(ui.list.outline(r, radius, 1, if (strong) t.stroke else alpha(color, @min(1, a + 0.2))));
        // (on a strong colour the text needs the colour that shows on it)
        const under = canvas.mix(alpha(t.page_bottom, 1), alpha(color, 1), if (strong) 0 else a);
        const black = Color{ 0.05, 0.05, 0.08, 1 };
        const ink = if (canvas.contrast(t.text, under) >= canvas.contrast(black, under)) t.text else black;
        noteText(v, n, r, ink);
    } else if (z < 0.42 or v.plain) {
        // From far away: a block, a stripe, and marks for what matters.
        ui.ok(ui.list.roundRect(r, radius, alpha(if (i.hover) canvas.mix(t.raised, t.accent, 0.2) else t.raised, 1)));
        ui.ok(ui.list.outline(r, radius, 1, if (strong) t.stroke else alpha(color, 0.7)));
        ui.ok(ui.list.rect(Rect.init(r.x + 1, r.y + 1, @max(2, 6 * z), r.h - 2), color));
        if (z >= 0.24) words(v, Rect.init(r.x + 14 * z, r.y, r.w - 24 * z, HEAD * z), n.title, 22, .medium, t.text, .start) else ui.ok(ui.list.rect(Rect.init(r.x + 16 * z, r.y + 18 * z, r.w * 0.6, @max(1, 8 * z)), alpha(t.text, 0.55)));
        mark(v, n, Rect.init(r.right() - 34 * z, r.y + 6 * z, 28 * z, 28 * z));
    } else {
        if (n.state == .running and t.glow > 0) ui.ok(ui.list.glow(r, radius, 18, alpha(t.tone(.info).ink, 0.35)));
        ui.ok(t.sheet(ui.list, r, radius, alpha(canvas.mix(t.raised, t.surface, 0.3), 1), if (n.selected) 6 else 3));
        if (i.hover) ui.ok(ui.list.roundRect(r, radius, t.hover));
        const head = Rect.init(r.x, r.y, r.w, HEAD * z);
        const pic = Rect.init(r.x + 10 * z, r.y + 9 * z, 26 * z, 26 * z);
        ui.ok(ui.list.roundRect(pic, 7 * z, alpha(color, if (strong) 0 else 0.22)));
        ui.ok(ui.list.outline(pic, 7 * z, 1, if (strong) t.text else alpha(color, 0.7)));
        basic.icon(ui, pic, n.icon, 16 * z, if (strong or t.options.mode == .light) t.text else color);
        const name = Rect.init(pic.right() + 9 * z, head.y + 6 * z, r.right() - pic.right() - 44 * z, 18 * z);
        words(v, name, n.title, 14, .medium, t.text, .start);
        words(v, Rect.init(name.x, name.bottom() - 1 * z, name.w, 14 * z), n.detail, 11, .regular, t.muted, .start);
        mark(v, n, Rect.init(r.right() - 30 * z, r.y + 12 * z, 20 * z, 20 * z));
        var y = r.y + HEAD * z;
        if (!v.o.vertical) {
            for (n.inputs, 0..) |p, x| words(v, Rect.init(r.x + 14 * z, y + PORT_ROW * z * @as(f32, @floatFromInt(x)), r.w * 0.5 - 16 * z, PORT_ROW * z), p.name, 11.5, .regular, t.muted, .left);
            for (n.outputs, 0..) |p, x| words(v, Rect.init(r.x + r.w * 0.5, y + PORT_ROW * z * @as(f32, @floatFromInt(x)), r.w * 0.5 - 14 * z, PORT_ROW * z), p.name, 11.5, .regular, t.muted, .right);
            y += PORT_ROW * z * @as(f32, @floatFromInt(@max(n.inputs.len, n.outputs.len)));
        }
        if (n.lines.len > 0) ui.ok(ui.list.rect(Rect.init(r.x + 10 * z, y, r.w - 20 * z, 1), alpha(t.stroke, t.stroke[3] * 0.6)));
        for (n.lines) |l| {
            const row = Rect.init(r.x + 12 * z, y + 3 * z, r.w - 24 * z, LINE_ROW * z);
            const left = row.w * 0.36;
            words(v, Rect.init(row.x, row.y, left - 6 * z, row.h), l.name, 12, .regular, t.muted, .left);
            words(v, Rect.init(row.x + left, row.y, row.w - left, row.h), l.value, 12, .regular, t.text, .start);
            y += LINE_ROW * z;
        }
    }
    if (n.part) |p| if (n.state == .running) {
        const b = Rect.init(r.x + 4 * z, r.bottom() - 4 * z, r.w - 8 * z, @max(2, 3 * z));
        ui.ok(ui.list.roundRect(b, b.h / 2, t.well));
        ui.ok(ui.list.roundRect(Rect.init(b.x, b.y, b.w * std.math.clamp(p, 0, 1), b.h), b.h / 2, t.tone(.info).ink));
    };
    if (n.selected) ui.ok(ui.list.outline(r.inset(-1), radius + 1, if (strong) 3 else 2, t.accent));
    if (s.at == n.id and all.ring) ui.ok(ui.list.outline(r.inset(-5), radius + 5, if (strong) 3 else 1.5, t.focus));
    if (s.joining == n.id) ui.ok(ui.list.outline(r.inset(-4), radius + 4, 2, t.tone(.good).ink));

    // ── Ports and the handle for the size ──
    if (z >= 0.42 and !v.plain) {
        const handle = if (n.note) Rect.init(r.right() - 14, r.bottom() - 14, 14, 14) else Rect.init(r.right() - 4, r.y + 8, 8, HEAD * z - 12);
        const h = ui.interact(handle, "size", .{ .role = .splitter, .label = "Width", .value = ui.print("{d:.0}", .{n.width()}), .focus = .keep, .activate = false, .cursor = if (n.note) .resize_nwse else .resize_h });
        if (h.pressed) {
            s.mode = .size;
            s.grabbed = n.id;
            s.grab = ui.mouse;
            s.home = .{ .x = n.width(), .y = graphHeight(n, v.o.vertical) };
        }
        if (n.note and (h.hover or i.hover)) for ([_]f32{ 4, 8 }) |d| ui.ok(ui.list.line(r.right() - 3, r.bottom() - 3 - d, r.right() - 3 - d, r.bottom() - 3, 1, t.muted));
    }
    if (z >= 0.3) for ([_]bool{ false, true }) |out| for (if (out) n.outputs else n.inputs, 0..) |p, x| {
        const c = v.point(portAt(n, x, out, v.o.vertical));
        const q = 5.5 * @max(0.7, @min(1.3, z));
        ui.push(if (out) "out" else "in");
        defer ui.pop();
        ui.pushIndex(x);
        defer ui.pop();
        const j = ui.interact(Rect.init(c.x - q - 5, c.y - q - 5, 2 * q + 10, 2 * q + 10), "port", .{
            .role = .button,
            .label = ui.print("{s}, {s} of {s}", .{ p.name, if (out) "output" else "input", n.title }),
            .tip = p.name,
            .focus = .keep,
            .activate = false,
            .cursor = .cross,
        });
        if (j.pressed) {
            s.mode = .link;
            s.grabbed = n.id;
            s.port = @intCast(x);
            s.port_out = out;
            s.grab = ui.mouse;
        }
        // While a line is pulled, ports that take it light up.
        const from = if (s.joining != 0) indexOf(v.nodes, s.joining) else if (s.mode == .link) indexOf(v.nodes, s.grabbed) else null;
        const pulls_out = s.joining != 0 or s.port_out;
        const takes = if (from) |f| pulls_out != out and f != k and (if (pulls_out) v.refuse(f, s.port, k, @intCast(x)) else v.refuse(k, @intCast(x), f, s.port)) == null else false;
        const c0 = portColor(v, p.kind);
        const fill = if (takes) t.tone(.good).ink else if (j.hover) t.accent else c0;
        const big = q + @as(f32, if (j.hover or takes) 1.5 else 0);
        const edge = alpha(t.page_bottom, 1);
        if (takes and t.glow > 0) ui.ok(ui.list.glow(Rect.init(c.x - big, c.y - big, 2 * big, 2 * big), big, 8, alpha(fill, 0.6)));
        if (p.kind == 0) {
            ui.ok(ui.list.circle(c.x, c.y, big + 1.5, edge));
            ui.ok(ui.list.circle(c.x, c.y, big, fill));
        } else {
            const b = Rect.init(c.x - big + 0.5, c.y - big + 0.5, 2 * big - 1, 2 * big - 1);
            ui.ok(ui.list.roundRect(b.inset(-1.5), 3, edge));
            ui.ok(ui.list.roundRect(b, 2, fill));
        }
    };
    return event;
}

/// Running, done, failed, or what is wrong: a sign, not only a colour.
fn mark(v: *View, n: *const GraphNode, r: Rect) void {
    const t = v.ui.theme;
    const it: struct { icons.Icon, Color } = switch (n.state) {
        .running => .{ .hourglass, t.tone(.info).ink },
        .done => .{ .success, t.tone(.good).ink },
        .failed => .{ .@"error", t.tone(.bad).ink },
        .idle => if (n.faults > 0) .{ .@"error", t.tone(.bad).ink } else if (n.warnings > 0) .{ .warning, t.tone(.warn).ink } else return,
    };
    if (r.w >= 7) basic.icon(v.ui, r, it[0], r.w * 0.9, it[1]) else v.ui.ok(v.ui.list.rect(r, it[1]));
}

fn noteText(v: *View, n: *const GraphNode, r: Rect, ink: Color) void {
    const ui = v.ui;
    const z = v.s.zoom;
    if (z < 0.24) return;
    ui.ok(ui.list.pushClip(r.inset(2)));
    var y = r.y + 10 * z;
    var it = std.mem.splitScalar(u8, n.detail, '\n');
    while (it.next()) |raw| {
        var s = std.mem.trimEnd(u8, raw, "\r ");
        var size: f32 = 13;
        var weight: text.Weight = .regular;
        var x: f32 = 12 * z;
        const marks = std.mem.findNone(u8, s, "#") orelse 0;
        if (marks > 0 and marks <= 6 and s.len > marks and s[marks] == ' ') {
            size = if (marks == 1) 17 else 15;
            weight = .bold;
            s = s[marks + 1 ..];
        } else if (std.mem.startsWith(u8, s, "- ") or std.mem.startsWith(u8, s, "* ")) {
            ui.ok(ui.list.circle(r.x + 16 * z, y + size * 0.75 * z, 2 * z, ink));
            x = 26 * z;
            s = s[2..];
        }
        const style: text.Style = .{ .size = @round(size * z * 2) / 2, .weight = weight };
        const high = size * 1.45 * z;
        var lines: [40]text.Line = undefined;
        const c = ui.sys.wrap(s, style, @max(10, r.w - x - 12 * z), &lines) catch lines.len;
        ui.ok(ui.sys.drawLines(ui.list, r.x + x, r.w - x - 12 * z, y + size * 1.1 * z, high, s, lines[0..c], style, ink, .start));
        y += high * @as(f32, @floatFromInt(@max(1, c)));
        if (y > r.bottom()) {
            // What does not fit is not hidden silently.
            ui.ok(ui.list.rect(Rect.init(r.right() - 26 * z, r.bottom() - 6 * z, 18 * z, 2 * z), ink));
            break;
        }
    }
    ui.ok(ui.list.popClip());
}

fn tools(v: *View) GraphEvent {
    const ui = v.ui;
    const t = ui.theme;
    const s = v.s;
    var event: GraphEvent = .none;
    const c = t.control;
    const label_w = basic.textWidth(ui, "300%", .small) + 12;
    const w = 4 * c + label_w + 4;
    if (v.rect.w > w + 20) {
        const bar = Rect.init(v.rect.right() - w - 12, v.rect.bottom() - c - 16, w, c + 4);
        ui.ok(t.sheet(ui.list, bar, t.radius, t.popup, 5));
        blocked(ui, bar, "bar");
        var row = layout.row(bar.inset(2), .{ .gap = 0 });
        const mid = Vec2{ .x = v.rect.x + v.rect.w / 2, .y = v.rect.y + v.rect.h / 2 };
        if (basic.iconButton(ui, row.next(c), "out", .zoom_out, "Zoom out", .{ .keep_focus = true })) zoomAt(v, mid, 0.8);
        ui.ok(ui.sys.label(ui.list, row.next(label_w), ui.print("{d:.0}%", .{s.zoom * 100}), t.style(.small), t.text, .center));
        if (basic.iconButton(ui, row.next(c), "in", .zoom_in, "Zoom in", .{ .keep_focus = true })) zoomAt(v, mid, 1.25);
        if (basic.iconButton(ui, row.next(c), "fit", .fit, "Show everything", .{ .keep_focus = true })) v.fitAll();
        if (basic.iconButton(ui, row.next(c), "tidy", .nodes, "Tidy up", .{ .keep_focus = true, .disabled = v.o.locked })) event = .arrange;
    }
    // With several selected: into line.
    const n = v.count();
    if (n < 2 or v.o.locked != null or s.mode != .none) return event;
    const all = std.enums.values(Align);
    const wide = @as(f32, @floatFromInt(all.len)) * c + 4;
    if (v.rect.w < wide + 20) return event;
    const bar = Rect.init(v.rect.x + (v.rect.w - wide) / 2, v.rect.y + 12, wide, c + 4);
    ui.ok(t.sheet(ui.list, bar, t.radius, t.popup, 5));
    blocked(ui, bar, "align");
    var row = layout.row(bar.inset(2), .{ .gap = 0 });
    for (all) |a| {
        const r = row.next(c);
        const name = switch (a) {
            .left => "Left edges in line",
            .center => "Centres in line",
            .right => "Right edges in line",
            .top => "Top edges in line",
            .middle => "Middles in line",
            .bottom => "Bottom edges in line",
            .across => "Equal gaps across",
            .down => "Equal gaps down",
        };
        const off: ?[]const u8 = if (n < 3 and (a == .across or a == .down)) "Select three or more." else null;
        const j = ui.interact(r, @tagName(a), .{ .label = name, .tip = name, .disabled = off, .focus = .stop });
        if (j.hover or j.held) ui.ok(ui.list.roundRect(r.inset(2), 6, if (j.held) t.press else t.hover));
        sign(ui, r, a, if (off == null) t.text else t.faint);
        if (j.ring) ui.ok(t.focusRing(ui.list, r.inset(3), 6));
        if (j.clicked) {
            alignNodes(v.nodes, a, v.o.vertical);
            event = .moved;
        }
    }
    return event;
}
/// Clicks on a bar do not reach the canvas below it.
fn blocked(ui: *Ui, r: Rect, key: []const u8) void {
    ui.push(key);
    defer ui.pop();
    _ = ui.interact(r, "face", .{ .role = .group, .label = "Tools", .focus = .keep, .activate = false, .cursor = .arrow });
}
fn sign(ui: *Ui, r: Rect, a: Align, c: Color) void {
    const m = Vec2{ .x = @round(r.x + r.w / 2), .y = @round(r.y + r.h / 2) };
    const put = struct {
        fn f(u: *Ui, x: f32, y: f32, w: f32, h: f32, col: Color) void {
            u.ok(u.list.roundRect(Rect.init(x, y, w, h), 1, col));
        }
    }.f;
    switch (a) {
        .left, .center, .right => {
            const k: f32 = if (a == .left) 0 else if (a == .center) 0.5 else 1;
            put(ui, m.x - 7 + 13 * k, m.y - 8, 1.5, 16, c);
            put(ui, m.x - 7 + (14 - 12) * k, m.y - 5, 12, 4, alpha(c, c[3] * 0.7));
            put(ui, m.x - 7 + (14 - 7) * k, m.y + 1, 7, 4, alpha(c, c[3] * 0.7));
        },
        .top, .middle, .bottom => {
            const k: f32 = if (a == .top) 0 else if (a == .middle) 0.5 else 1;
            put(ui, m.x - 8, m.y - 7 + 13 * k, 16, 1.5, c);
            put(ui, m.x - 5, m.y - 7 + (14 - 12) * k, 4, 12, alpha(c, c[3] * 0.7));
            put(ui, m.x + 1, m.y - 7 + (14 - 7) * k, 4, 7, alpha(c, c[3] * 0.7));
        },
        .across => for ([_]f32{ -8, -2, 4 }) |x| put(ui, m.x + x, m.y - 6, 4, 12, c),
        .down => for ([_]f32{ -8, -2, 4 }) |y| put(ui, m.x - 6, m.y + y, 12, 4, c),
    }
}

fn miniMap(v: *View) void {
    const ui = v.ui;
    const t = ui.theme;
    const r = Rect.init(v.rect.x + 12, v.rect.bottom() - 132, 176, 120);
    ui.ok(t.sheet(ui.list, r, t.radius, t.popup, 4));
    const all = v.bounds() orelse return;
    const seen = v.screenWorld();
    const x0 = @min(all.x, seen.x);
    const y0 = @min(all.y, seen.y);
    const w = @max(all.right(), seen.right()) - x0;
    const h = @max(all.bottom(), seen.bottom()) - y0;
    const in = r.inset(8);
    const k = @min(in.w / w, in.h / h);
    const ox = in.x + (in.w - w * k) / 2 - x0 * k;
    const oy = in.y + (in.h - h * k) / 2 - y0 * k;
    ui.ok(ui.list.pushClip(r.inset(3)));
    for (v.nodes, 0..) |*n, i| {
        const b = v.box(i);
        const c = if (n.selected) t.accent else if (n.faults > 0 or n.state == .failed) t.tone(.bad).ink else if (n.state == .running) t.tone(.info).ink else alpha(t.series[n.color], if (n.note) 0.35 else 0.8);
        ui.ok(ui.list.rect(Rect.init(ox + b.x * k, oy + b.y * k, @max(2, b.w * k), @max(1.5, b.h * k)), c));
    }
    const eye = Rect.init(ox + seen.x * k, oy + seen.y * k, seen.w * k, seen.h * k);
    ui.ok(ui.list.rect(eye, alpha(t.text, 0.08)));
    ui.ok(ui.list.outline(eye, 2, 1.5, t.text));
    ui.ok(ui.list.popClip());
    const i = ui.interact(r, "map", .{ .role = .image, .label = "Overview", .value = "Click or drag to move the view", .focus = .keep, .activate = false, .cursor = .move });
    if (i.held or i.pressed) {
        v.s.x = (ui.mouse.x - ox) / k;
        v.s.y = (ui.mouse.y - oy) / k;
        ui.again();
    }
}

// ── Into line, and tidy ─────────────────────────────────────────────────────

pub const Align = enum { left, center, right, top, middle, bottom, across, down };

/// Bring the selected nodes into line. `across` and `down` make the gaps
/// between them equal; the outermost stay.
pub fn alignNodes(nodes: []GraphNode, how: Align, vertical: bool) void {
    var list: [MAX_NODES]u16 = undefined;
    var n: usize = 0;
    var lo = Vec2{ .x = std.math.inf(f32), .y = std.math.inf(f32) };
    var hi = Vec2{ .x = -std.math.inf(f32), .y = -std.math.inf(f32) };
    var sum = Vec2{ .x = 0, .y = 0 };
    for (nodes, 0..) |*x, i| if (x.selected and n < list.len) {
        const b = boxOf(x, vertical);
        lo = .{ .x = @min(lo.x, b.x), .y = @min(lo.y, b.y) };
        hi = .{ .x = @max(hi.x, b.right()), .y = @max(hi.y, b.bottom()) };
        sum = .{ .x = sum.x + b.w, .y = sum.y + b.h };
        list[n] = @intCast(i);
        n += 1;
    };
    if (n < 2) return;
    const Order = struct {
        nodes: []const GraphNode,
        across: bool,
        fn less(c: @This(), a: u16, b: u16) bool {
            return if (c.across) c.nodes[a].x < c.nodes[b].x else c.nodes[a].y < c.nodes[b].y;
        }
    };
    std.mem.sort(u16, list[0..n], Order{ .nodes = nodes, .across = how == .across }, Order.less);
    const gaps: f32 = @floatFromInt(n - 1);
    var at = lo;
    for (list[0..n]) |i| {
        const x = &nodes[i];
        const b = boxOf(x, vertical);
        switch (how) {
            .left => x.x = lo.x,
            .center => x.x = @round((lo.x + hi.x - b.w) / 2),
            .right => x.x = hi.x - b.w,
            .top => x.y = lo.y,
            .middle => x.y = @round((lo.y + hi.y - b.h) / 2),
            .bottom => x.y = hi.y - b.h,
            .across => {
                x.x = @round(at.x);
                at.x += b.w + (hi.x - lo.x - sum.x) / gaps;
            },
            .down => {
                x.y = @round(at.y);
                at.y += b.h + (hi.y - lo.y - sum.y) / gaps;
            },
        }
    }
}

/// Lay everything out in ranks along the lines, with few crossings and no
/// overlaps. Notes and nodes without lines go below.
pub fn arrange(nodes: []GraphNode, links: []const GraphLink, vertical: bool) void {
    const n = @min(nodes.len, MAX_NODES);
    if (n == 0) return;
    var rank: [MAX_NODES]u16 = @splat(0);
    var joined: [MAX_NODES]bool = @splat(false);
    for (links) |l| if (l.from < n and l.to < n and l.from != l.to) {
        joined[l.from] = true;
        joined[l.to] = true;
    };
    // The longest way to each; circles end at the bound.
    for (0..n) |_| {
        var more = false;
        for (links) |l| if (l.from < n and l.to < n and l.from != l.to and rank[l.to] < rank[l.from] + 1 and rank[l.from] + 1 < n) {
            rank[l.to] = rank[l.from] + 1;
            more = true;
        };
        if (!more) break;
    }
    // A node with no way in stands right before what it goes to.
    for (0..n) |i| {
        var into = false;
        var least: u16 = std.math.maxInt(u16);
        for (links) |l| {
            if (l.to == i) into = true;
            if (l.from == i and l.to < n) least = @min(least, rank[l.to]);
        }
        if (!into and least != std.math.maxInt(u16) and least > 0) rank[i] = least - 1;
    }
    var ranks: usize = 0;
    var order: [MAX_NODES]u16 = undefined;
    var place: [MAX_NODES]f32 = undefined;
    for (0..n) |i| {
        order[i] = @intCast(i);
        place[i] = @floatFromInt(i);
        if (joined[i]) ranks = @max(ranks, rank[i] + 1);
    }
    const By = struct {
        rank: []const u16,
        key: []const f32,
        joined: []const bool,
        fn less(c: @This(), a: u16, b: u16) bool {
            if (c.joined[a] != c.joined[b]) return c.joined[a];
            if (c.rank[a] != c.rank[b]) return c.rank[a] < c.rank[b];
            return c.key[a] < c.key[b];
        }
    };
    // Each node goes to the middle of its neighbours, back and forth.
    var key: [MAX_NODES]f32 = undefined;
    for (0..8) |round| {
        for (0..n) |i| {
            var sum: f32 = 0;
            var count: f32 = 0;
            for (links) |l| {
                if (l.from >= n or l.to >= n) continue;
                if (round % 2 == 0 and l.to == i) {
                    sum += place[l.from];
                    count += 1;
                }
                if (round % 2 == 1 and l.from == i) {
                    sum += place[l.to];
                    count += 1;
                }
            }
            key[i] = if (count > 0) sum / count else place[i];
        }
        std.mem.sort(u16, order[0..n], By{ .rank = &rank, .key = &key, .joined = &joined }, By.less);
        var last: ?u16 = null;
        var k: f32 = 0;
        for (order[0..n]) |i| {
            if (last != rank[i]) k = 0;
            last = rank[i];
            place[i] = k;
            k += 1;
        }
    }
    const gap: f32 = 40;
    const between: f32 = 90;
    var at: f32 = 0;
    var widest: f32 = 0;
    for (0..ranks) |k| {
        var deep: f32 = 0;
        var long: f32 = -gap;
        for (order[0..n]) |i| if (joined[i] and rank[i] == k) {
            const b = boxOf(&nodes[i], vertical);
            deep = @max(deep, if (vertical) b.h else b.w);
            long += (if (vertical) b.w else b.h) + gap;
        };
        if (deep == 0) continue;
        var side = @round(-long / 2 / GRID) * GRID;
        for (order[0..n]) |i| if (joined[i] and rank[i] == k) {
            const x = &nodes[i];
            const b = boxOf(x, vertical);
            x.x = if (vertical) side else at;
            x.y = if (vertical) at else side;
            side += @ceil(((if (vertical) b.w else b.h) + gap) / GRID) * GRID;
        };
        widest = @max(widest, side);
        at += @ceil((deep + between) / GRID) * GRID;
    }
    // The rest in rows below.
    var lowest: f32 = 0;
    var left: f32 = 0;
    var right: f32 = 1200;
    for (nodes[0..n], 0..) |*x, i| if (joined[i]) {
        const b = boxOf(x, vertical);
        lowest = @max(lowest, b.bottom() + between);
        left = @min(left, b.x);
        right = @max(right, b.right());
    };
    var p = Vec2{ .x = left, .y = lowest };
    var high: f32 = 0;
    for (nodes[0..n], 0..) |*x, i| if (!joined[i]) {
        const b = boxOf(x, vertical);
        if (p.x > left and p.x + b.w > right) {
            p = .{ .x = left, .y = p.y + high + gap };
            high = 0;
        }
        x.x = p.x;
        x.y = p.y;
        p.x += @ceil((b.w + gap) / GRID) * GRID;
        high = @max(high, @ceil(b.h / GRID) * GRID);
    };
}

// ── Tests ───────────────────────────────────────────────────────────────────

test {
    _ = tests;
}

const tests = struct {
    const w = @import("widgets.sig");
    const testing = std.testing;
    const expect = testing.expect;
    const equal = testing.expectEqual;
    const Mods = ui_mod.Mods;
    const Event = ui_mod.Event;

    const Rig = struct {
        var ui: Ui = undefined;
        var sys: text.System = undefined;
        var ready = false;
        var st: canvas.Storage(.{}) = .{};
        var theme: w.Theme = undefined;
        var now: u64 = 1000;
        var out: ui_mod.Output = .{};
        var s: GraphState = .{};
        var nodes: [600]GraphNode = undefined;
        var n: usize = 0;
        var links: [900]GraphLink = undefined;
        var n_links: usize = 0;
        var o: GraphOptions = .{};
        var last: GraphEvent = .none;
        var cmds: usize = 0;
    };
    const one = [_]GraphPort{.{ .name = "Rows" }};
    const two = [_]GraphPort{ .{ .name = "Rows" }, .{ .name = "Model", .kind = 1 } };
    const model = [_]GraphPort{.{ .name = "Model", .kind = 1 }};

    /// Only ports of the same kind go together.
    fn sameKind(_: ?*anyopaque, from: u16, out: u8, to: u16, in: u8) ?[]const u8 {
        return if (Rig.nodes[from].outputs[out].kind == Rig.nodes[to].inputs[in].kind) null else "These carry different things.";
    }
    fn start() !void {
        if (!Rig.ready) {
            try Rig.sys.init();
            Rig.sys.useSystemFonts(false);
            Rig.ready = true;
        }
        Rig.ui.init();
        Rig.theme = w.theme.make(.{});
        Rig.nodes[0] = .{ .id = 11, .x = 0, .y = 0, .title = "Topic", .detail = "Category", .outputs = &one };
        Rig.nodes[1] = .{ .id = 12, .x = 400, .y = 0, .title = "Question", .detail = "AI text", .inputs = &two, .outputs = &one };
        Rig.nodes[2] = .{ .id = 13, .x = 0, .y = 200, .title = "Writer", .detail = "Model", .outputs = &model };
        Rig.nodes[3] = .{ .id = 14, .x = 400, .y = 200, .title = "Remark", .detail = "# Read me\n- first\n- second", .note = true, .w = 200 };
        Rig.n = 4;
        Rig.n_links = 0;
        Rig.s = .{ .zoom = 1, .x = 330, .y = 150, .snap = false };
        Rig.o = .{ .refuse = sameKind };
        Rig.last = .none;
        try send(&.{});
    }
    fn frame(events: []const Event) !void {
        var rest = events;
        while (true) {
            var l = Rig.st.list();
            Rig.sys.beginFrame();
            try l.begin(1000, 600, 1);
            rest = Rig.ui.begin(&l, &Rig.sys, rest, Rig.now, &Rig.theme);
            const e = graph(&Rig.ui, Rect.init(0, 0, 1000, 600), "g", &Rig.s, Rig.nodes[0..Rig.n], Rig.links[0..Rig.n_links], Rig.o);
            if (e != .none) Rig.last = e;
            Rig.out = try Rig.ui.end();
            Rig.cmds = l.n_cmds;
            if (Rig.ui.duplicate) |d| {
                std.debug.print("used twice: {s}\n", .{d});
                return error.DuplicateId;
            }
            Rig.now += 1;
            if (rest.len == 0) return;
        }
    }
    fn send(events: []const Event) !void {
        try frame(events);
        for (0..50) |_| {
            const next = Rig.out.next_ms orelse return;
            if (next > Rig.now + 20) return;
            Rig.now += 20;
            try frame(&.{});
        }
    }
    fn key(mods: Mods, k: ui_mod.Key) !void {
        Rig.last = .none;
        try send(&.{ .{ .key_down = .{ .key = k, .mods = mods } }, .{ .key_up = .{ .key = k, .mods = .{} } } });
    }
    fn down(p: Vec2, mods: Mods, clicks: u8) !void {
        Rig.last = .none;
        try send(&.{.{ .mouse_move = .{ .x = p.x, .y = p.y, .mods = mods } }});
        try send(&.{.{ .mouse_down = .{ .x = p.x, .y = p.y, .mods = mods, .clicks = clicks } }});
    }
    fn move(p: Vec2) !void {
        try send(&.{.{ .mouse_move = .{ .x = p.x, .y = p.y } }});
    }
    fn up(p: Vec2, mods: Mods, clicks: u8) !void {
        try send(&.{.{ .mouse_up = .{ .x = p.x, .y = p.y, .mods = mods, .clicks = clicks } }});
    }
    fn pull(a: Vec2, b: Vec2) !void {
        try down(a, .{}, 1);
        try move(.{ .x = (a.x + b.x) / 2, .y = (a.y + b.y) / 2 });
        try move(b);
        try up(b, .{}, 1);
    }
    fn at(path: []const u8) !Vec2 {
        const e = Rig.ui.find(path) orelse {
            std.debug.print("not there: {s}\n", .{path});
            return error.NotFound;
        };
        return .{ .x = e.rect.x + e.rect.w / 2, .y = e.rect.y + e.rect.h / 2 };
    }
    fn chosen() usize {
        var c: usize = 0;
        for (Rig.nodes[0..Rig.n]) |x| c += @intFromBool(x.selected);
        return c;
    }

    test "graph: a node is selected, dragged with the others, and opened" {
        try start();
        const a = try at("g/11/node");
        try down(a, .{}, 1);
        try up(a, .{}, 1);
        try expect(Rig.nodes[0].selected and chosen() == 1 and Rig.last == .selected);
        try expect(Rig.nodes[0].x == 0 and Rig.ui.find("g/view").?.focused);
        const b = try at("g/12/node");
        try down(b, .{ .ctrl = true }, 1);
        try up(b, .{ .ctrl = true }, 1);
        try equal(2, chosen());
        try pull(a, .{ .x = a.x + 50, .y = a.y + 30 });
        try expect(Rig.last == .moved);
        try equal(50, Rig.nodes[0].x);
        try equal(30, Rig.nodes[1].y);
        try equal(450, Rig.nodes[1].x);
        const c = try at("g/13/node");
        try down(c, .{}, 2);
        try up(c, .{}, 2);
        try equal(2, Rig.last.open);
        // Escape puts a dragged node back.
        try down(c, .{}, 1);
        try move(.{ .x = c.x + 70, .y = c.y });
        try expect(Rig.nodes[2].x == 70);
        try key(.{}, .escape);
        try equal(0, Rig.nodes[2].x);
        try up(c, .{}, 1);
    }

    test "graph: ports are joined by the mouse, and refused with a reason" {
        try start();
        try pull(try at("g/11/out/0/port"), try at("g/12/in/0/port"));
        try equal(GraphEvent{ .connect = .{ .from = 0, .out = 0, .to = 1, .in = 0 } }, Rig.last);
        // Backwards, and onto the card instead of the port: the one that fits.
        try pull(try at("g/12/in/1/port"), try at("g/13/node"));
        try equal(GraphEvent{ .connect = .{ .from = 2, .out = 0, .to = 1, .in = 1 } }, Rig.last);
        Rig.nodes[1].inputs = &one;
        try pull(try at("g/13/out/0/port"), try at("g/12/node"));
        try testing.expectEqualStrings("These carry different things.", Rig.last.refused);
        try pull(try at("g/11/out/0/port"), .{ .x = 480, .y = 30 });
        try expect(Rig.last == .loose and Rig.last.loose.out and Rig.last.loose.node == 0);
        Rig.o.locked = "It is running.";
        try pull(try at("g/11/out/0/port"), try at("g/12/in/0/port"));
        try testing.expectEqualStrings("It is running.", Rig.last.refused);
        const a = try at("g/11/node");
        try pull(a, .{ .x = a.x + 90, .y = a.y });
        try equal(0, Rig.nodes[0].x);
    }

    test "graph: everything by keyboard" {
        try start();
        try key(.{}, .tab);
        try expect(Rig.ui.find("g/view").?.focused);
        Rig.s.at = 11;
        try key(.{}, .c);
        try equal(11, Rig.s.joining);
        try key(.{}, .right);
        try equal(12, Rig.s.at);
        try key(.{}, .enter);
        try equal(GraphEvent{ .connect = .{ .from = 0, .out = 0, .to = 1, .in = 0 } }, Rig.last);
        Rig.links[0] = .{ .from = 0, .to = 1 };
        Rig.n_links = 1;
        try key(.{}, .down);
        try equal(14, Rig.s.at);
        try key(.{}, .left);
        try equal(13, Rig.s.at);
        try expect(std.mem.find(u8, Rig.ui.find("g/view").?.value, "Writer") != null);
        try key(.{ .ctrl = true }, .right);
        try equal(10, Rig.nodes[2].x);
        try expect(Rig.last == .moved);
        try key(.{ .shift = true }, .up);
        try equal(2, chosen());
        try key(.{}, .delete);
        try expect(Rig.last == .remove);
        try key(.{}, .e);
        try expect(Rig.links[0].selected);
        try key(.{}, .delete);
        try equal(0, Rig.last.disconnect);
        try key(.{}, .enter);
        try equal(0, Rig.last.open);
        try key(.{ .ctrl = true }, .a);
        try equal(4, chosen());
        try key(.{}, .escape);
        try equal(0, chosen());
    }

    test "graph: zoom stays at the pointer, pan, box, map, sizes" {
        try start();
        const a = try at("g/11/node");
        const corner = Rig.ui.find("g/11/node").?.rect;
        try send(&.{.{ .wheel = .{ .x = corner.x, .y = corner.y, .dx = 0, .dy = 2 } }});
        try expect(Rig.s.zoom > 1.3);
        const now = Rig.ui.find("g/11/node").?.rect;
        try testing.expectApproxEqAbs(corner.x, now.x, 0.1);
        try testing.expectApproxEqAbs(corner.y, now.y, 0.1);
        for (0..40) |_| try send(&.{.{ .wheel = .{ .x = 300, .y = 300, .dx = 0, .dy = -2 } }});
        try equal(MIN_ZOOM, Rig.s.zoom);
        Rig.s.zoom = 1;
        Rig.s.x = 330;
        Rig.s.y = 150;
        try send(&.{});
        try pull(.{ .x = 480, .y = 30 }, .{ .x = 440, .y = 10 });
        try equal(370, Rig.s.x);
        try equal(170, Rig.s.y);
        try down(.{ .x = 60, .y = 60 }, .{ .shift = true }, 1);
        try move(.{ .x = a.x, .y = 420 });
        try up(.{ .x = a.x, .y = 420 }, .{}, 1);
        try expect(Rig.nodes[0].selected and Rig.nodes[2].selected and chosen() == 2);
        const before = Rig.s.x;
        const m = Rig.ui.find("g/map").?.rect;
        try down(.{ .x = m.x + 14, .y = m.y + 40 }, .{}, 1);
        try up(.{ .x = m.x + 14, .y = m.y + 40 }, .{}, 1);
        try expect(Rig.s.x < before);
        try key(.{}, .f);
        const h = try at("g/12/size");
        const z = Rig.s.zoom;
        try pull(h, .{ .x = h.x + 100 * z, .y = h.y });
        try equal(1, Rig.last.sized);
        try equal(360, Rig.nodes[1].w);
    }

    test "graph: nodes fall into line, and are brought into line" {
        try start();
        Rig.s.snap = true;
        Rig.nodes[2].y = 203;
        try send(&.{});
        const c = try at("g/13/node");
        try pull(c, .{ .x = c.x + 396, .y = c.y + 96 });
        try equal(400, Rig.nodes[2].x);
        try start();
        Rig.nodes[0].selected = true;
        Rig.nodes[1].selected = true;
        Rig.nodes[2].selected = true;
        Rig.nodes[2].x = 37;
        try send(&.{});
        const b = try at("g/left");
        try down(b, .{}, 1);
        try up(b, .{}, 1);
        try expect(Rig.last == .moved);
        for (Rig.nodes[0..3]) |x| try equal(0, x.x);
        Rig.nodes[0].y = 0;
        Rig.nodes[1].y = 90;
        Rig.nodes[2].y = 500;
        alignNodes(Rig.nodes[0..3], .down, false);
        const g1 = Rig.nodes[1].y - graphHeight(&Rig.nodes[0], false);
        const g2 = 500 - Rig.nodes[1].y - graphHeight(&Rig.nodes[1], false);
        try expect(@abs(g1 - g2) <= 1);
    }

    fn many(count: usize) void {
        for (0..count) |i| Rig.nodes[i] = .{
            .id = @intCast(i + 1),
            .x = 0,
            .y = 0,
            .title = "A step with a name",
            .detail = "AI text",
            .icon = .sparkle,
            .color = @intCast(i % 8),
            .inputs = &two,
            .outputs = &one,
            .lines = &.{ .{ .name = "Model", .value = "Writer" }, .{ .name = "Prompt", .value = "Write a question about the topic" } },
        };
        Rig.n = count;
        Rig.n_links = 0;
        var x: u64 = 7;
        for (1..count) |i| for (0..if (i % 3 == 0) 2 else 1) |_| {
            x = x *% 6364136223846793005 +% 1442695040888963407;
            const back = 1 + (x >> 33) % @min(i, 12);
            Rig.links[Rig.n_links] = .{ .from = @intCast(i - back), .to = @intCast(i) };
            Rig.n_links += 1;
        };
    }

    test "graph: the tidy layout has no overlaps and runs forward" {
        try start();
        for ([_]bool{ false, true }) |vertical| {
            many(500);
            Rig.nodes[499].note = true;
            arrange(Rig.nodes[0..500], Rig.links[0..Rig.n_links], vertical);
            for (Rig.links[0..Rig.n_links]) |l| {
                const a = &Rig.nodes[l.from];
                const b = &Rig.nodes[l.to];
                try expect(if (vertical) a.y < b.y else a.x < b.x);
            }
            for (0..500) |i| for (i + 1..500) |j| {
                const r = boxOf(&Rig.nodes[i], vertical).intersect(boxOf(&Rig.nodes[j], vertical));
                try expect(r.w <= 0 or r.h <= 0);
            };
        }
        // A circle ends too.
        Rig.links[0] = .{ .from = 0, .to = 1 };
        Rig.links[1] = .{ .from = 1, .to = 0 };
        arrange(Rig.nodes[0..3], Rig.links[0..2], false);
    }

    test "graph: 500 nodes fit into a frame at every zoom" {
        try start();
        many(500);
        arrange(Rig.nodes[0..500], Rig.links[0..Rig.n_links], false);
        for (Rig.links[0..Rig.n_links]) |*l| l.active = true;
        Rig.s = .{};
        try send(&.{});
        try expect(Rig.ui.elements().len > 1000);
        for ([_]f32{ 0.08, 0.2, 0.3, 0.45, 0.7, 1, 3 }) |z| {
            Rig.s.zoom = z;
            try frame(&.{});
            try expect(Rig.cmds < 12000);
        }
    }
};
