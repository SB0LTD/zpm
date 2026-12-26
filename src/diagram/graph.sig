//! Nodes, edges and groups of a flowchart, a class diagram or a state
//! diagram, however they were written: laid out with `layered.sig` and drawn
//! into a `Scene`.
const std = @import("std");
const layered = @import("layered.sig");
const sc = @import("scene.sig");
const Point = sc.Point;

pub const NONE = layered.NONE;
pub const Error = error{TooLarge};
pub const Dir = layered.Dir;

pub const Form = enum(u8) {
    box, round, stadium, subroutine, cylinder, circle, double_circle, flag, diamond, hexagon,
    lean_right, lean_left, trapezoid, trapezoid_down, document, documents, note, card, delay, pipe,
    disk, display, divided, triangle, triangle_down, bar, window, dot, ring, lined, pentagon, slope,
    stack, tape, bow, crossed, tagged, bolt, brace_left, brace_right, braces, hourglass, text,
    lined_document, tagged_document,
    /// Three parts below each other.
    class,
};

pub const Style = struct {
    fill: ?u24 = null,
    line: ?u24 = null,
    text: ?u24 = null,
    thick: ?f32 = null,
    dashed: ?bool = null,

    pub fn over(top: Style, base: Style) Style {
        return .{
            .fill = top.fill orelse base.fill,
            .line = top.line orelse base.line,
            .text = top.text orelse base.text,
            .thick = top.thick orelse base.thick,
            .dashed = top.dashed orelse base.dashed,
        };
    }
};

pub const Node = struct {
    id: []const u8 = "",
    form: Form = .box,
    label: sc.Label = .{},
    /// Of a class: its fields and its functions.
    parts: [2]sc.Label = .{ .{}, .{} },
    group: u32 = NONE,
    /// It is the name of a group, and is not drawn itself.
    is: u32 = NONE,
    style: Style = .{},
    named: bool = false,
    w: f32 = 0,
    h: f32 = 0,
    x: f32 = 0,
    y: f32 = 0,
};

pub const Group = struct {
    title: sc.Label = .{},
    parent: u32 = NONE,
    dir: ?Dir = null,
    style: Style = .{},
    dashed: bool = false,
    /// Has a layout of its own inside.
    solid: bool = false,
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
};

pub const Head = enum(u8) { none, arrow, open, cross, circle, triangle, diamond, diamond_open };
pub const Stroke = enum(u8) { solid, dotted, thick, hidden };

pub const Edge = struct {
    a: u32,
    b: u32,
    stroke: Stroke = .solid,
    head_a: Head = .none,
    head_b: Head = .arrow,
    label: sc.Label = .{},
    end_a: sc.Label = .{},
    end_b: sc.Label = .{},
    len: u16 = 1,
    style: Style = .{},
    first: u32 = 0,
    count: u32 = 0,
    x: f32 = 0,
    y: f32 = 0,
    dir: Dir = .down,
    /// Its place among the edges from a node to itself.
    loop: u16 = 0,
    /// The solid group it was laid out in.
    home: u32 = NONE,
    drawn: bool = false,
};

pub const Graph = struct {
    nodes: [layered.max_nodes]Node,
    n_nodes: usize,
    groups: [layered.max_groups]Group,
    n_groups: usize,
    edges: [layered.max_edges]Edge,
    n_edges: usize,
    names: [1024]u32,
    dir: Dir,
    labels: sc.Labels,
    m: sc.Measure,

    lay: layered.Work,
    l_nodes: [layered.max_nodes]layered.Node,
    l_groups: [layered.max_groups]layered.Group,
    l_edges: [layered.max_edges]layered.Edge,
    /// The local number of a node, a group (as group) and a solid group (as node).
    of_node: [layered.max_nodes]u32,
    of_group: [layered.max_groups]u32,
    of_solid: [layered.max_groups]u32,
    of_edge: [layered.max_edges]u32,
    points: [24 * 1024]Point,
    n_points: usize,
    path: [8192]Point,

    pub fn reset(g: *Graph, m: sc.Measure) void {
        g.n_nodes = 0;
        g.n_groups = 0;
        g.n_edges = 0;
        g.n_points = 0;
        @memset(&g.names, NONE);
        g.dir = .down;
        g.labels.reset();
        g.m = m;
    }

    pub fn find(g: *const Graph, id: []const u8) ?u32 {
        var at = std.hash.Wyhash.hash(0, id) % g.names.len;
        while (g.names[at] != NONE) : (at = (at + 1) % g.names.len) if (std.mem.eql(u8, g.nodes[g.names[at]].id, id)) return g.names[at];
        return null;
    }
    /// The node of that name; a new one in `group` if there is none.
    pub fn node(g: *Graph, id: []const u8, group: u32) Error!u32 {
        if (g.find(id)) |i| {
            if (g.nodes[i].group == NONE and g.nodes[i].is == NONE) g.nodes[i].group = group;
            return i;
        }
        const i = try g.nameless(group);
        g.nodes[i].id = id;
        var at = std.hash.Wyhash.hash(0, id) % g.names.len;
        while (g.names[at] != NONE) at = (at + 1) % g.names.len;
        g.names[at] = i;
        return i;
    }
    pub fn nameless(g: *Graph, group: u32) Error!u32 {
        if (g.n_nodes == g.nodes.len) return error.TooLarge;
        g.nodes[g.n_nodes] = .{ .group = group };
        g.n_nodes += 1;
        return @intCast(g.n_nodes - 1);
    }
    pub fn addGroup(g: *Graph, x: Group) Error!u32 {
        if (g.n_groups == g.groups.len) return error.TooLarge;
        g.groups[g.n_groups] = x;
        g.n_groups += 1;
        return @intCast(g.n_groups - 1);
    }
    pub fn edge(g: *Graph, e: Edge) Error!u32 {
        if (g.n_edges == g.edges.len) return error.TooLarge;
        g.edges[g.n_edges] = e;
        g.n_edges += 1;
        return @intCast(g.n_edges - 1);
    }
    pub fn text(g: *Graph, raw: []const u8, size: f32, room: f32) Error!sc.Label {
        return g.labels.make(g.m, raw, size, false, room);
    }

    fn within(g: *const Graph, inner: u32, outer: u32) bool {
        var x = inner;
        while (x != NONE) : (x = g.groups[x].parent) if (x == outer) return true;
        return outer == NONE;
    }
    fn container(g: *const Graph, group: u32) u32 {
        var x = group;
        while (x != NONE and !g.groups[x].solid) x = g.groups[x].parent;
        return x;
    }

    // ── Layout ──────────────────────────────────────────────────────────────

    pub fn draw(g: *Graph, c: *sc.Scene) Error!void {
        // A group without nodes is drawn as a node.
        for (0..g.n_nodes) |i| {
            const n = &g.nodes[i];
            if (n.is == NONE) continue;
            for (g.nodes[0..g.n_nodes]) |x| {
                if (x.is == NONE and g.within(x.group, n.is)) break;
            } else {
                n.group = g.groups[n.is].parent;
                n.label = g.groups[n.is].title;
                n.is = NONE;
            }
        }
        for (g.nodes[0..g.n_nodes]) |*n| if (n.is == NONE) sizeOf(n);
        var loops: [layered.max_nodes]u16 = undefined;
        @memset(loops[0..g.n_nodes], 0);
        for (g.edges[0..g.n_edges]) |*e| if (e.a == e.b) {
            e.loop = loops[e.a];
            loops[e.a] += 1;
        };
        for (g.groups[0..g.n_groups], 0..) |*x, i| {
            x.solid = false;
            const around = blk: {
                var p = x.parent;
                while (p != NONE) : (p = g.groups[p].parent) if (g.groups[p].dir) |d| break :blk d;
                break :blk g.dir;
            };
            const own = x.dir orelse continue;
            if (own == around) continue;
            x.solid = for (g.edges[0..g.n_edges]) |e| {
                if (g.inside(e.a, @intCast(i)) != g.inside(e.b, @intCast(i))) break false;
            } else true;
        }
        var i = g.n_groups;
        while (i > 0) {
            i -= 1;
            if (g.groups[i].solid) try g.part(@intCast(i));
        }
        try g.part(NONE);

        // From places within a solid group to places in the whole.
        for (g.groups[0..g.n_groups]) |*x| {
            const o = g.origin(x.parent);
            x.x += o.x;
            x.y += o.y;
        }
        for (g.nodes[0..g.n_nodes]) |*n| {
            const o = g.origin(n.group);
            n.x += o.x;
            n.y += o.y;
        }
        for (g.edges[0..g.n_edges]) |*e| if (e.count > 0) {
            const o = g.origin(e.home);
            for (g.points[e.first..][0..e.count]) |*p| {
                p.x += o.x;
                p.y += o.y;
            }
            e.x += o.x;
            e.y += o.y;
        };
        try g.emit(c);
        c.close(g.m, 12);
    }

    /// Whether an end of an edge lies in a group (and is not the group itself).
    fn inside(g: *const Graph, n: u32, group: u32) bool {
        const x = &g.nodes[n];
        if (x.is != NONE) return x.is != group and g.within(x.is, group);
        return g.within(x.group, group);
    }

    fn origin(g: *const Graph, group: u32) Point {
        const s = g.container(group);
        if (s == NONE) return .{ .x = 0, .y = 0 };
        const x = &g.groups[s];
        return .{ .x = x.x + pad, .y = x.y + pad + x.title.h + 6 };
    }

    const pad = 16;

    /// Lays out what lies in one solid group (or in none), with the solid
    /// groups in it as nodes.
    fn part(g: *Graph, s: u32) Error!void {
        var n: usize = 0;
        for (g.nodes[0..g.n_nodes], 0..) |*x, i| {
            g.of_node[i] = NONE;
            if (x.is != NONE or g.container(x.group) != s) continue;
            var loop: f32 = 0;
            const dir0 = if (s == NONE) g.dir else g.groups[s].dir.?;
            const flat0 = dir0 == .left or dir0 == .right;
            for (g.edges[0..g.n_edges]) |e| if (e.a == i and e.b == i) {
                loop = @max(loop, reach(e.loop) + if (e.label.count == 0) 0 else 6 + if (flat0) e.label.h else e.label.w);
            };
            g.l_nodes[n] = .{ .w = x.w, .h = x.h, .port = if (portable(x.form)) (if (flat0) x.h else x.w) / 2 - 10 else 0, .loop = loop };
            g.of_node[i] = @intCast(n);
            n += 1;
        }
        var m: usize = 0;
        for (g.groups[0..g.n_groups], 0..) |*x, i| {
            g.of_group[i] = NONE;
            g.of_solid[i] = NONE;
            if (i == s or g.container(x.parent) != s) continue;
            if (x.solid) {
                if (n == g.l_nodes.len) return error.TooLarge;
                g.l_nodes[n] = .{ .w = x.w, .h = x.h, .port = x.w / 4 };
                g.of_solid[i] = @intCast(n);
                n += 1;
            } else {
                g.l_groups[m] = .{ .title_w = x.title.w, .title_h = x.title.h + 6 };
                g.of_group[i] = @intCast(m);
                m += 1;
            }
        }
        for (g.nodes[0..g.n_nodes], 0..) |*x, i| if (g.of_node[i] != NONE) {
            g.l_nodes[g.of_node[i]].group = g.local(x.group, s);
        };
        for (g.groups[0..g.n_groups], 0..) |*x, i| {
            if (g.of_solid[i] != NONE) g.l_nodes[g.of_solid[i]].group = g.local(x.parent, s);
            if (g.of_group[i] != NONE) g.l_groups[g.of_group[i]].parent = g.local(x.parent, s);
        }
        var k: usize = 0;
        for (g.edges[0..g.n_edges], 0..) |*e, i| {
            if (e.a == e.b) continue;
            const a = g.end(e.a, s, false) orelse continue;
            const b = g.end(e.b, s, true) orelse continue;
            if (a == b) continue;
            g.l_edges[k] = .{ .a = a, .b = b, .label_w = if (e.label.count > 0) e.label.w + 8 else 0, .label_h = if (e.label.count > 0) e.label.h + 2 else 0, .len = e.len };
            g.of_edge[k] = @intCast(i);
            k += 1;
        }
        const dir = if (s == NONE) g.dir else g.groups[s].dir.?;
        // Room for what stands at the ends of an edge.
        var ends = false;
        for (g.edges[0..g.n_edges]) |e| ends = ends or e.end_a.count > 0 or e.end_b.count > 0;
        const size = try layered.run(&g.lay, g.l_nodes[0..n], g.l_groups[0..m], g.l_edges[0..k], .{ .dir = dir, .pad = pad, .rank_gap = if (ends) 72 else 50 });
        for (g.nodes[0..g.n_nodes], 0..) |*x, i| if (g.of_node[i] != NONE) {
            x.x = g.l_nodes[g.of_node[i]].x;
            x.y = g.l_nodes[g.of_node[i]].y;
        };
        for (g.groups[0..g.n_groups], 0..) |*x, i| {
            if (g.of_solid[i] != NONE) {
                const l = g.l_nodes[g.of_solid[i]];
                x.x = l.x - l.w / 2;
                x.y = l.y - l.h / 2;
            } else if (g.of_group[i] != NONE) {
                const l = g.l_groups[g.of_group[i]];
                x.x = l.x;
                x.y = l.y;
                x.w = l.w;
                x.h = l.h;
            }
        }
        for (g.l_edges[0..k], g.of_edge[0..k]) |l, i| {
            const e = &g.edges[i];
            e.x = l.x;
            e.y = l.y;
            e.dir = dir;
            e.first = @intCast(g.n_points);
            e.count = l.count;
            e.home = s;
            if (g.n_points + l.count > g.points.len) return error.TooLarge;
            for (g.lay.points[l.first..][0..l.count], g.points[g.n_points..][0..l.count]) |p, *q| q.* = .{ .x = p.x, .y = p.y };
            g.n_points += l.count;
        }
        if (s != NONE) {
            const x = &g.groups[s];
            x.w = @max(size.w, x.title.w) + 2 * pad;
            x.h = size.h + 2 * pad + x.title.h + 6;
        }
    }
    fn local(g: *const Graph, group: u32, s: u32) u32 {
        return if (group == s or group == NONE) NONE else g.of_group[group];
    }
    /// The local node an edge ends at.
    fn end(g: *const Graph, n: u32, s: u32, target: bool) ?u32 {
        const x = &g.nodes[n];
        if (g.of_node[n] != NONE) return g.of_node[n];
        if (x.is != NONE and g.of_solid[x.is] == NONE and g.of_group[x.is] != NONE) {
            // One node stands for a group: the first for an edge into it,
            // the last for one out of it.
            var found: ?u32 = null;
            for (g.nodes[0..g.n_nodes], 0..) |*y, i| if (y.is == NONE and g.of_node[i] != NONE and g.within(y.group, x.is)) {
                found = g.of_node[i];
                if (target) return found;
            };
            if (found) |f| return f;
            for (g.groups[0..g.n_groups], 0..) |_, i| if (g.of_solid[i] != NONE and g.within(@intCast(i), x.is)) return g.of_solid[i];
            return null;
        }
        // In a solid group: that group.
        var p = if (x.is != NONE) x.is else x.group;
        while (p != NONE and p != s) : (p = g.groups[p].parent) if (g.of_solid[p] != NONE) return g.of_solid[p];
        return null;
    }

    fn portable(f: Form) bool {
        return switch (f) {
            .box, .round, .stadium, .subroutine, .lean_left, .lean_right, .trapezoid, .trapezoid_down, .hexagon, .class, .bar, .lined, .divided, .window, .stack => true,
            else => false,
        };
    }

    fn reach(i: usize) f32 {
        return 28 + 16 * @as(f32, @floatFromInt(i));
    }

    fn sizeOf(n: *Node) void {
        const w = n.label.w;
        const h = @max(n.label.h, 16);
        const pw = @max(40, w + 30);
        const ph = @max(36, h + 20);
        const s: [2]f32 = switch (n.form) {
            .box, .round, .divided, .card, .lined, .stack, .tagged => .{ pw + if (n.form == .lined or n.form == .divided) @as(f32, 10) else 0, ph },
            .stadium, .delay => .{ pw + ph * 0.35, ph },
            .subroutine, .window => .{ pw + 18, ph + if (n.form == .window) @as(f32, 8) else 0 },
            .cylinder => .{ pw, ph + 22 },
            .disk => .{ pw, ph + 28 },
            .pipe => .{ pw + 30, ph },
            .circle, .double_circle => .{ @max(40, @sqrt(w * w + h * h) + 16) + if (n.form == .double_circle) @as(f32, 10) else 0, 0 },
            .crossed, .ring => .{ 26, 26 },
            .dot => .{ 16, 16 },
            .flag => .{ pw + 14, ph },
            .diamond => blk: {
                const dw = w * 1.35 + 36;
                break :blk .{ dw, @max(44, (h + 8) / (1 - (w + 4) / dw)) };
            },
            .hexagon, .pentagon, .display => .{ pw + 24, ph },
            .lean_right, .lean_left, .trapezoid, .trapezoid_down => .{ pw + ph * 0.6, ph },
            .document, .documents, .lined_document, .tagged_document, .tape => .{ pw + 8, ph + 18 },
            .note => .{ pw, ph },
            .triangle, .triangle_down => .{ w * 1.7 + 50, h * 2 + 28 },
            .bar => .{ 70, 8 },
            .slope => .{ pw, ph + 16 },
            .bow => .{ pw + 28, ph },
            .bolt, .hourglass => .{ 32, 38 },
            .brace_left, .brace_right => .{ pw + 6, ph },
            .braces => .{ pw + 16, ph },
            .text => .{ @max(20, w + 10), @max(20, h + 6) },
            .class => blk: {
                var cw = w;
                var ch = @max(n.label.h, 18) + 14;
                for (n.parts) |p| {
                    cw = @max(cw, p.w);
                    ch += if (p.count == 0) 10 else p.h + 12;
                }
                break :blk .{ @max(80, cw + 24), ch };
            },
        };
        n.w = s[0];
        n.h = if (s[1] == 0) s[0] else s[1];
    }

    // ── Drawing ─────────────────────────────────────────────────────────────

    fn colour(own: ?u24, ink: sc.Ink) sc.Color {
        return if (own) |c| sc.Color.own(c) else sc.ink(ink);
    }

    fn emit(g: *Graph, c: *sc.Scene) Error!void {
        for (g.groups[0..g.n_groups]) |*x| if (x.w > 0) {
            try c.add(.{ .kind = .box, .x = x.x, .y = x.y, .w = x.w, .h = x.h, .r = 6, .fill = colour(x.style.fill, .group), .line = colour(x.style.line, .group_line), .thick = x.style.thick orelse 1, .dash = if (x.style.dashed orelse x.dashed) .dashed else .solid });
            try g.labels.draw(c, x.title, x.x + x.w / 2, x.y + 8 + x.title.h / 2, .middle, textOn(x.style, .dim_text));
        };
        for (g.edges[0..g.n_edges]) |*e| if (e.stroke != .hidden) try g.drawEdge(c, e);
        for (g.nodes[0..g.n_nodes]) |*n| if (n.is == NONE) try g.drawNode(c, n);
        // Words last, over all lines.
        for (g.edges[0..g.n_edges]) |*e| if (e.drawn and e.label.count > 0) {
            try c.add(.{ .kind = .box, .x = e.x - e.label.w / 2 - 4, .y = e.y - e.label.h / 2, .w = e.label.w + 8, .h = e.label.h, .r = 3, .fill = sc.ink(.label) });
            try g.labels.draw(c, e.label, e.x, e.y, .middle, colour(e.style.text, .text));
        };
    }

    pub fn textOn(s: Style, ink: sc.Ink) sc.Color {
        if (s.text) |t| return .own(t);
        // On a colour of the writer's own, what can be read on it.
        if (s.fill) |f| return .own(if ((@import("color.sig").Rgba{ .rgb = f }).light()) 0x1B1E25 else 0xFFFFFF);
        return sc.ink(ink);
    }

    fn drawEdge(g: *Graph, c: *sc.Scene, e: *Edge) Error!void {
        var n: usize = 0;
        const a = &g.nodes[e.a];
        const b = &g.nodes[e.b];
        const flat = e.dir == .left or e.dir == .right;
        if (e.a == e.b) {
            if (a.is != NONE) return;
            const d = reach(e.loop);
            const level = g.flatNode(e.a);
            const wide = @min(16, (if (level) a.w else a.h) * 0.25);
            const p: [2]Point = if (level) .{ .{ .x = a.x - wide, .y = a.y + a.h / 2 }, .{ .x = a.x + wide, .y = a.y + a.h / 2 } } else .{ .{ .x = a.x + a.w / 2, .y = a.y - wide }, .{ .x = a.x + a.w / 2, .y = a.y + wide } };
            const from = hit(a, p[0], level);
            const to = hit(a, p[1], level);
            for (0..17) |i| {
                const t = @as(f32, @floatFromInt(i)) / 16;
                const u = 1 - t;
                const mid = 3 * u * t;
                const far = d * 1.33;
                g.path[n] = .{ .x = from.x * (u * u * u + mid * u) + to.x * (t * t * t + mid * t), .y = from.y * (u * u * u + mid * u) + to.y * (t * t * t + mid * t) };
                if (level) g.path[n].y += mid * far else g.path[n].x += mid * far;
                n += 1;
            }
            e.x = if (level) a.x else @max(from.x, to.x) + d + 4 + e.label.w / 2;
            e.y = if (level) @max(from.y, to.y) + d + 4 + e.label.h / 2 else a.y;
        } else {
            if (e.count < 2) return;
            const p = g.points[e.first..][0..e.count];
            if (a.is == NONE) {
                g.path[n] = hit(a, p[0], !flat);
                n += 1;
            }
            g.path[n] = p[0];
            n += 1;
            for (p[0 .. p.len - 1], p[1..]) |q, r| {
                var out: [12]layered.Point = undefined;
                for (layered.bend(.{ .x = q.x, .y = q.y }, .{ .x = r.x, .y = r.y }, e.dir, &out)) |x| {
                    if (n + 2 > g.path.len) return error.TooLarge;
                    g.path[n] = .{ .x = x.x, .y = x.y };
                    n += 1;
                }
            }
            if (b.is == NONE) {
                g.path[n] = hit(b, p[p.len - 1], !flat);
                n += 1;
            }
        }
        var path = g.path[0..n];
        if (a.is != NONE) path = cutAt(path, &g.groups[a.is], false);
        if (b.is != NONE) path = cutAt(path, &g.groups[b.is], true);
        if (path.len < 2) return;
        // Words of a line that ends at a group's edge belong on what shows of it.
        if (path.len < n and e.label.count > 0) {
            const m = along(path);
            e.x = m.x;
            e.y = m.y;
        }
        e.drawn = true;
        const thick: f32 = e.style.thick orelse if (e.stroke == .thick) 3 else 1.25;
        const line = colour(e.style.line, .line);
        const tail = try head(c, e.head_a, path, false, line, thick);
        const tip = try head(c, e.head_b, path, true, line, thick);
        path = trim(path, tail, false);
        path = trim(path, tip, true);
        const first = c.n_points;
        for (path) |q| try c.point(q.x, q.y);
        try c.since(first, .{ .kind = .line, .line = line, .thick = thick, .dash = if (e.stroke == .dotted or e.style.dashed == true) .dotted else .solid });
        if (e.end_a.count > 0) try g.endLabel(c, e.end_a, path[0], away(path, false), flat);
        if (e.end_b.count > 0) try g.endLabel(c, e.end_b, path[path.len - 1], away(path, true), flat);
    }
    /// The first point a little way from an end of the line.
    fn away(path: []const Point, last: bool) Point {
        const p = if (last) path[path.len - 1] else path[0];
        for (0..path.len) |i| {
            const q = if (last) path[path.len - 1 - i] else path[i];
            if (@abs(q.x - p.x) + @abs(q.y - p.y) > 3) return q;
        }
        return if (last) path[0] else path[path.len - 1];
    }
    /// The middle of a line, by its length.
    fn along(path: []const Point) Point {
        var sum: f32 = 0;
        for (path[0 .. path.len - 1], path[1..]) |p, q| sum += std.math.hypot(q.x - p.x, q.y - p.y);
        var left = sum / 2;
        for (path[0 .. path.len - 1], path[1..]) |p, q| {
            const d = std.math.hypot(q.x - p.x, q.y - p.y);
            if (d > 0 and left <= d) return .{ .x = p.x + (q.x - p.x) * left / d, .y = p.y + (q.y - p.y) * left / d };
            left -= d;
        }
        return path[path.len - 1];
    }
    fn endLabel(g: *Graph, c: *sc.Scene, l: sc.Label, p: Point, q: Point, flat: bool) Error!void {
        const d: Point = if (flat) .{ .x = std.math.sign(q.x - p.x) * (l.w / 2 + 8), .y = -l.h / 2 - 4 } else .{ .x = l.w / 2 + 8, .y = std.math.sign(q.y - p.y) * (l.h / 2 + 4) };
        try g.labels.draw(c, l, p.x + d.x, p.y + d.y, .middle, sc.ink(.dim_text));
    }

    fn flatNode(g: *const Graph, n: u32) bool {
        const s = g.container(g.nodes[n].group);
        const d = if (s == NONE) g.dir else g.groups[s].dir.?;
        return d == .left or d == .right;
    }

    fn drawNode(g: *Graph, c: *sc.Scene, n: *const Node) Error!void {
        const fill = colour(n.style.fill, if (n.form == .note) .note else .node);
        const line = colour(n.style.line, if (n.form == .note) .note_line else .node_line);
        const thick = n.style.thick orelse 1.25;
        var like: sc.Shape = .{ .kind = .box, .fill = fill, .line = line, .thick = thick, .dash = if (n.style.dashed orelse false) .dashed else .solid };
        const thin: sc.Shape = .{ .kind = .line, .line = line, .thick = thick };
        const x0 = n.x - n.w / 2;
        const y0 = n.y - n.h / 2;
        const x1 = x0 + n.w;
        const y1 = y0 + n.h;
        const mid: Point = .{ .x = n.x, .y = n.y };
        var dy: f32 = 0;
        var dx: f32 = 0;
        var buf: [80]Point = undefined;
        like.x = x0;
        like.y = y0;
        like.w = n.w;
        like.h = n.h;
        switch (n.form) {
            .text => {},
            .box, .subroutine, .window, .divided, .lined, .class => {
                like.r = 3;
                try c.add(like);
                switch (n.form) {
                    .subroutine => {
                        try c.segment(x0 + 8, y0, x0 + 8, y1, thin);
                        try c.segment(x1 - 8, y0, x1 - 8, y1, thin);
                    },
                    .window => {
                        try c.segment(x0 + 9, y0, x0 + 9, y1, thin);
                        try c.segment(x0, y0 + 9, x1, y0 + 9, thin);
                        dy = 4;
                        dx = 4;
                    },
                    .divided => {
                        try c.segment(x0, y0 + 9, x1, y0 + 9, thin);
                        dy = 3;
                    },
                    .lined => {
                        try c.segment(x0 + 9, y0, x0 + 9, y1, thin);
                        dx = 4;
                    },
                    .class => {
                        var y = y0 + @max(n.label.h, 18) + 14;
                        const words = textOn(n.style, .text);
                        try g.labels.draw(c, n.label, n.x, (y0 + y) / 2, .middle, words);
                        for (n.parts) |p| {
                            try c.segment(x0, y, x1, y, thin);
                            const h = if (p.count == 0) 10 else p.h + 12;
                            if (p.count > 0) try g.labels.draw(c, p, x0 + 12, y + h / 2, .start, words);
                            y += h;
                        }
                        return;
                    },
                    else => {},
                }
            },
            .round => {
                like.r = 10;
                try c.add(like);
            },
            .stadium => {
                like.r = n.h / 2;
                try c.add(like);
            },
            .bar => {
                like.fill = colour(n.style.fill, .line);
                like.line = sc.none;
                like.r = 2;
                try c.add(like);
                return;
            },
            .circle, .double_circle, .crossed, .dot, .ring => {
                like.kind = .oval;
                like.x = n.x;
                like.y = n.y;
                like.w = n.w / 2;
                like.h = n.h / 2;
                if (n.form == .dot) like.fill = colour(n.style.fill, .line);
                try c.add(like);
                if (n.form == .double_circle or n.form == .ring) {
                    like.w -= 4;
                    like.h -= 4;
                    if (n.form == .ring) like.fill = colour(n.style.fill, .line);
                    try c.add(like);
                }
                if (n.form == .crossed) {
                    const d = n.w / 2 * 0.707;
                    try c.segment(n.x - d, n.y - d, n.x + d, n.y + d, thin);
                    try c.segment(n.x - d, n.y + d, n.x + d, n.y - d, thin);
                }
                if (n.form == .dot or n.form == .ring or n.form == .crossed) return;
            },
            .stack => {
                var i: f32 = 2;
                while (i >= 0) : (i -= 1) {
                    var s = like;
                    s.x = x0 + i * 4;
                    s.y = y0 + (2 - i) * 4;
                    s.w = n.w - 8;
                    s.h = n.h - 8;
                    s.r = 2;
                    try c.add(s);
                }
                dx = -4;
                dy = 4;
            },
            .braces, .brace_left, .brace_right => {
                if (n.form != .brace_right) try brace(c, x0, y0, n.h, 1, thin);
                if (n.form != .brace_left) try brace(c, x1, y0, n.h, -1, thin);
            },
            else => {
                if (n.form == .documents) {
                    var i: f32 = 2;
                    while (i > 0) : (i -= 1) {
                        var m = n.*;
                        m.w -= 10;
                        m.h -= 10;
                        m.x += i * 5 - 5;
                        m.y += 5 - i * 5;
                        try c.area(outline(&m, &buf), .{ .x = m.x, .y = m.y }, like);
                    }
                    var m = n.*;
                    m.w -= 10;
                    m.h -= 10;
                    m.x -= 5;
                    m.y += 5;
                    try c.area(outline(&m, &buf), .{ .x = m.x, .y = m.y }, like);
                    dx = -5;
                } else try c.area(outline(n, &buf), if (n.form == .bolt) buf[1] else mid, like);
                switch (n.form) {
                    .cylinder, .disk => {
                        try ovalArc(c, n.x, y0 + 8, n.w / 2, 8, 0, std.math.pi, thin);
                        if (n.form == .disk) try ovalArc(c, n.x, y0 + 14, n.w / 2, 8, 0, std.math.pi, thin);
                        dy = if (n.form == .disk) 9 else 6;
                    },
                    .pipe => {
                        try ovalArc(c, x1 - 8, n.y, 8, n.h / 2, 0.5 * std.math.pi, 1.5 * std.math.pi, thin);
                        dx = -4;
                    },
                    .note => {
                        const first = c.n_points;
                        try c.point(x1 - 10, y0);
                        try c.point(x1 - 10, y0 + 10);
                        try c.point(x1, y0 + 10);
                        try c.since(first, thin);
                    },
                    .tagged => try c.segment(x1 - 12, y1, x1, y1 - 12, thin),
                    .tagged_document => try c.segment(x1 - 14, y1 - 6, x1, y1 - 20, thin),
                    .lined_document => {
                        try c.segment(x0 + 9, y0, x0 + 9, y1 - 6, thin);
                        dx = 4;
                    },
                    .flag => dx = 6,
                    .triangle => dy = n.h * 0.2,
                    .triangle_down => dy = -n.h * 0.2,
                    .slope => dy = 6,
                    .bow => dx = 2,
                    else => {},
                }
                if (n.form == .document or n.form == .documents or n.form == .lined_document or n.form == .tagged_document) dy = -5;
            },
        }
        try g.labels.draw(c, n.label, n.x + dx, n.y + dy, .middle, textOn(n.style, if (n.form == .note) .note_text else .text));
    }
};

fn brace(c: *sc.Scene, x: f32, y: f32, h: f32, side: f32, like: sc.Shape) Error!void {
    const first = c.n_points;
    for ([_][2]f32{ .{ 8, 0 }, .{ 5, 1 }, .{ 4, 5 }, .{ 4, h / 2 - 5 }, .{ 3, h / 2 - 1 }, .{ 0, h / 2 }, .{ 3, h / 2 + 1 }, .{ 4, h / 2 + 5 }, .{ 4, h - 5 }, .{ 5, h - 1 }, .{ 8, h } }) |p| try c.point(x + side * p[0], y + p[1]);
    try c.since(first, like);
}
fn ovalArc(c: *sc.Scene, x: f32, y: f32, rx: f32, ry: f32, a: f32, b: f32, like: sc.Shape) Error!void {
    const first = c.n_points;
    for (0..17) |i| {
        const t = a + (b - a) * @as(f32, @floatFromInt(i)) / 16;
        try c.point(x + rx * @cos(t), y + ry * @sin(t));
    }
    try c.since(first, like);
}

/// The outline of a node, for its filling and for where lines meet it. All
/// of it can be seen from the middle (or from its second point: the bolt).
fn outline(n: *const Node, buf: *[80]Point) []const Point {
    const w = n.w / 2;
    const h = n.h / 2;
    var k: usize = 0;
    const P = struct {
        b: *[80]Point,
        k: *usize,
        fn at(p: @This(), x: f32, y: f32) void {
            p.b[p.k.*] = .{ .x = x, .y = y };
            p.k.* += 1;
        }
        fn arc(p: @This(), x: f32, y: f32, rx: f32, ry: f32, a: f32, b: f32) void {
            for (0..13) |i| {
                const t = a + (b - a) * @as(f32, @floatFromInt(i)) / 12;
                p.at(x + rx * @cos(t), y + ry * @sin(t));
            }
        }
        /// A wave from right to left.
        fn wave(p: @This(), x: f32, y: f32, half: f32, amp: f32) void {
            for (0..17) |i| {
                const t = @as(f32, @floatFromInt(i)) / 16;
                p.at(x + half * (1 - 2 * t), y + amp * @sin(t * 2 * std.math.pi));
            }
        }
    };
    const p: P = .{ .b = buf, .k = &k };
    const pi = std.math.pi;
    const s = n.h * 0.3;
    switch (n.form) {
        .diamond => for ([_][2]f32{ .{ 0, -h }, .{ w, 0 }, .{ 0, h }, .{ -w, 0 } }) |q| p.at(q[0], q[1]),
        .hexagon => for ([_][2]f32{ .{ -w + 12, -h }, .{ w - 12, -h }, .{ w, 0 }, .{ w - 12, h }, .{ -w + 12, h }, .{ -w, 0 } }) |q| p.at(q[0], q[1]),
        .lean_right => for ([_][2]f32{ .{ -w + s, -h }, .{ w, -h }, .{ w - s, h }, .{ -w, h } }) |q| p.at(q[0], q[1]),
        .lean_left => for ([_][2]f32{ .{ -w, -h }, .{ w - s, -h }, .{ w, h }, .{ -w + s, h } }) |q| p.at(q[0], q[1]),
        .trapezoid => for ([_][2]f32{ .{ -w + s, -h }, .{ w - s, -h }, .{ w, h }, .{ -w, h } }) |q| p.at(q[0], q[1]),
        .trapezoid_down => for ([_][2]f32{ .{ -w, -h }, .{ w, -h }, .{ w - s, h }, .{ -w + s, h } }) |q| p.at(q[0], q[1]),
        .flag => for ([_][2]f32{ .{ -w, -h }, .{ w, -h }, .{ w, h }, .{ -w, h }, .{ -w + 12, 0 } }) |q| p.at(q[0], q[1]),
        .triangle => for ([_][2]f32{ .{ 0, -h }, .{ w, h }, .{ -w, h } }) |q| p.at(q[0], q[1]),
        .triangle_down => for ([_][2]f32{ .{ -w, -h }, .{ w, -h }, .{ 0, h } }) |q| p.at(q[0], q[1]),
        .card => for ([_][2]f32{ .{ -w + 10, -h }, .{ w, -h }, .{ w, h }, .{ -w, h }, .{ -w, -h + 10 } }) |q| p.at(q[0], q[1]),
        .note => for ([_][2]f32{ .{ -w, -h }, .{ w - 10, -h }, .{ w, -h + 10 }, .{ w, h }, .{ -w, h } }) |q| p.at(q[0], q[1]),
        .pentagon => for ([_][2]f32{ .{ -w + 10, -h }, .{ w - 10, -h }, .{ w, -h + 12 }, .{ w, h }, .{ -w, h }, .{ -w, -h + 12 } }) |q| p.at(q[0], q[1]),
        .slope => for ([_][2]f32{ .{ -w, -h + 14 }, .{ w, -h }, .{ w, h }, .{ -w, h } }) |q| p.at(q[0], q[1]),
        .bolt => for ([_][2]f32{ .{ 6, -h }, .{ -w, 4 }, .{ -1, 2 }, .{ -7, h }, .{ w, -5 }, .{ 2, -3 } }) |q| p.at(q[0], q[1]),
        .hourglass => for ([_][2]f32{ .{ -w, -h }, .{ w, -h }, .{ 1, 0 }, .{ w, h }, .{ -w, h }, .{ -1, 0 } }) |q| p.at(q[0], q[1]),
        .cylinder, .disk => {
            p.arc(0, -h + 8, w, 8, pi, 2 * pi);
            p.arc(0, h - 8, w, 8, 0, pi);
        },
        .pipe => {
            p.arc(w - 8, 0, 8, h, -pi / 2.0, pi / 2.0);
            p.arc(-w + 8, 0, 8, h, pi / 2.0, 1.5 * pi);
        },
        .delay => {
            p.at(-w, -h);
            p.arc(w - h, 0, h, h, -pi / 2.0, pi / 2.0);
            p.at(-w, h);
        },
        .display => {
            p.at(-w, 0);
            p.at(-w + 16, -h);
            p.arc(w - 12, 0, 12, h, -pi / 2.0, pi / 2.0);
            p.at(-w + 16, h);
        },
        .bow => {
            p.at(-w + 12, -h);
            p.at(w, -h);
            for (1..12) |i| {
                const t = -1 + @as(f32, @floatFromInt(i)) / 6;
                p.at(w - 10 * (1 - t * t), h * t);
            }
            p.at(w, h);
            p.at(-w + 12, h);
            p.arc(-w + 12, 0, 12, h, pi / 2.0, 1.5 * pi);
        },
        .document, .documents, .lined_document, .tagged_document => {
            p.at(-w, -h);
            p.at(w, -h);
            p.wave(0, h - 7, w, 6);
        },
        .tape => {
            for (0..17) |i| {
                const t = @as(f32, @floatFromInt(i)) / 16;
                p.at(-w + n.w * t, -h + 7 - 6 * @sin(t * 2 * pi));
            }
            p.wave(0, h - 7, w, 6);
        },
        .circle, .double_circle, .crossed, .dot, .ring => for (0..32) |i| {
            const t = @as(f32, @floatFromInt(i)) / 16 * pi;
            p.at(w * @cos(t), h * @sin(t));
        },
        .stadium => {
            p.arc(w - h, 0, h, h, -pi / 2.0, pi / 2.0);
            p.arc(-w + h, 0, h, h, pi / 2.0, 1.5 * pi);
        },
        else => for ([_][2]f32{ .{ -w, -h }, .{ w, -h }, .{ w, h }, .{ -w, h } }) |q| p.at(q[0], q[1]),
    }
    for (buf[0..k]) |*q| {
        q.x += n.x;
        q.y += n.y;
    }
    return buf[0..k];
}

/// Where a line that arrives at `p` on the node's frame, up or down (or
/// sideways), meets the node.
fn hit(n: *const Node, p: Point, upright: bool) Point {
    var buf: [80]Point = undefined;
    const o = outline(n, &buf);
    var best = p;
    var least: f32 = std.math.floatMax(f32);
    for (o, 0..) |a, i| {
        const b = o[(i + 1) % o.len];
        const u = if (upright) a.x else a.y;
        const v = if (upright) b.x else b.y;
        const at = if (upright) p.x else p.y;
        if (@min(u, v) > at or @max(u, v) < at) continue;
        const t = if (@abs(v - u) < 0.001) 0.5 else (at - u) / (v - u);
        const q: Point = if (upright) .{ .x = at, .y = a.y + (b.y - a.y) * t } else .{ .x = a.x + (b.x - a.x) * t, .y = at };
        const d = @abs(q.x - p.x) + @abs(q.y - p.y);
        if (d < least) {
            least = d;
            best = q;
        }
    }
    return best;
}

/// The part of a line outside a group it begins or ends at.
fn cutAt(path: []Point, g: *const Group, at_end: bool) []Point {
    if (at_end) std.mem.reverse(Point, path);
    var from: usize = 0;
    for (path, 0..) |p, i| if (p.x > g.x and p.x < g.x + g.w and p.y > g.y and p.y < g.y + g.h) {
        from = i;
    };
    var out = path[from..];
    if (out.len >= 2) {
        const a = out[0];
        const b = out[1];
        var t: f32 = 1;
        if (b.x > g.x + g.w) t = @min(t, (g.x + g.w - a.x) / (b.x - a.x));
        if (b.x < g.x) t = @min(t, (g.x - a.x) / (b.x - a.x));
        if (b.y > g.y + g.h) t = @min(t, (g.y + g.h - a.y) / (b.y - a.y));
        if (b.y < g.y) t = @min(t, (g.y - a.y) / (b.y - a.y));
        t = std.math.clamp(t, 0, 1);
        out[0] = .{ .x = a.x + (b.x - a.x) * t, .y = a.y + (b.y - a.y) * t };
    }
    if (at_end) std.mem.reverse(Point, out);
    return out;
}

/// Shortens a line at one end by `d`.
pub fn trim(path: []Point, d: f32, at_end: bool) []Point {
    var left = d;
    var p = path;
    while (left > 0 and p.len >= 2) {
        const a = if (at_end) p[p.len - 1] else p[0];
        const b = if (at_end) p[p.len - 2] else p[1];
        const l = @sqrt((b.x - a.x) * (b.x - a.x) + (b.y - a.y) * (b.y - a.y));
        if (l > left) {
            const q: Point = .{ .x = a.x + (b.x - a.x) * left / l, .y = a.y + (b.y - a.y) * left / l };
            if (at_end) p[p.len - 1] = q else p[0] = q;
            break;
        }
        if (p.len == 2) break;
        left -= l;
        p = if (at_end) p[0 .. p.len - 1] else p[1..];
    }
    return p;
}

/// Draws the head at an end of a line; what the line is to be shortened by.
pub fn head(c: *sc.Scene, h: Head, path: []const Point, at_end: bool, line: sc.Color, thick: f32) Error!f32 {
    if (h == .none or path.len < 2) return 0;
    const tip = if (at_end) path[path.len - 1] else path[0];
    // The direction over the length of the head, not of one short piece.
    var back = tip;
    var i: usize = 1;
    while (i < path.len) : (i += 1) {
        back = if (at_end) path[path.len - 1 - i] else path[i];
        if (@abs(back.x - tip.x) + @abs(back.y - tip.y) > 9) break;
    }
    const l = @max(0.001, @sqrt((tip.x - back.x) * (tip.x - back.x) + (tip.y - back.y) * (tip.y - back.y)));
    const u: Point = .{ .x = (tip.x - back.x) / l, .y = (tip.y - back.y) / l };
    const k: f32 = 1 + @max(0, thick - 1.25) * 0.25;
    const At = struct {
        tip: Point,
        u: Point,
        k: f32,
        fn at(t: @This(), along: f32, side: f32) Point {
            return .{ .x = t.tip.x - (t.u.x * along - t.u.y * side) * t.k, .y = t.tip.y - (t.u.y * along + t.u.x * side) * t.k };
        }
    };
    const t: At = .{ .tip = tip, .u = u, .k = k };
    const edge: sc.Shape = .{ .kind = .line, .line = line, .thick = 1.25 * k };
    switch (h) {
        .none => return 0,
        .arrow => {
            try c.area(&.{ t.at(0, 0), t.at(10, 4.5), t.at(10, -4.5) }, t.at(6, 0), .{ .kind = .area, .fill = line });
            return 8 * k;
        },
        .open => {
            const first = c.n_points;
            for ([_]Point{ t.at(9, 5), t.at(0, 0), t.at(9, -5) }) |p| try c.point(p.x, p.y);
            try c.since(first, edge);
            return 1;
        },
        .cross => {
            const a = t.at(3, 5);
            const b = t.at(13, -5);
            const d = t.at(3, -5);
            const e = t.at(13, 5);
            try c.segment(a.x, a.y, b.x, b.y, edge);
            try c.segment(d.x, d.y, e.x, e.y, edge);
            return 0;
        },
        .circle => {
            const m = t.at(5, 0);
            try c.add(.{ .kind = .oval, .x = m.x, .y = m.y, .w = 4.5 * k, .h = 4.5 * k, .fill = line });
            return 9 * k;
        },
        .triangle => {
            try c.area(&.{ t.at(0, 0), t.at(14, 7), t.at(14, -7) }, t.at(9, 0), .{ .kind = .area, .fill = sc.ink(.label), .line = line });
            return 14 * k;
        },
        .diamond, .diamond_open => {
            try c.area(&.{ t.at(0, 0), t.at(9, 5.5), t.at(18, 0), t.at(9, -5.5) }, t.at(9, 0), .{ .kind = .area, .fill = if (h == .diamond) line else sc.ink(.label), .line = line });
            return 18 * k;
        },
    }
}
