//! Layered layout of a graph: nodes stand in ranks along one axis, edges run
//! from rank to rank, and groups of nodes stay together in a box that no
//! other node enters.
//!
//! The work is done with the ranks from top to bottom; the other directions
//! are turned at the end. In short: cycles are broken, every node gets a
//! rank, a long edge gets a stand-in on each rank it passes (so that it is
//! led around nodes), the order in the ranks is sorted until few edges
//! cross, and then positions are drawn to their neighbours as far as the
//! distances allow.
//!
//! Everything is in a caller's `Work`, and its size bounds the work: a graph
//! that does not fit is an error, never a wait.
const std = @import("std");

pub const NONE: u32 = 0xFFFF_FFFF;
pub const Error = error{TooLarge};

pub const Dir = enum { down, up, right, left };

pub const Node = struct {
    w: f32,
    h: f32,
    group: u32 = NONE,
    /// Edges may start this far beside the middle.
    port: f32 = 0,
    /// Room beside it for edges that lead back to it.
    loop: f32 = 0,
    // Set by `run`: its middle.
    x: f32 = 0,
    y: f32 = 0,
};

pub const Group = struct {
    /// A parent stands before its children in the list.
    parent: u32 = NONE,
    /// The title, which stands at the top.
    title_w: f32 = 0,
    title_h: f32 = 0,
    // Set by `run`. Without a width: it has no nodes.
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
    /// Room after its last rank, for a title longer than the group.
    more: f32 = 0,
};

pub const Edge = struct {
    a: u32,
    b: u32,
    label_w: f32 = 0,
    label_h: f32 = 0,
    /// Ranks between the two at least.
    len: u16 = 1,
    // Set by `run`: `points[first..][0..count]` from a to b; between two of
    // them the edge leaves and arrives along the ranks' axis (see `bend`).
    first: u32 = 0,
    count: u32 = 0,
    /// The middle of the label.
    x: f32 = 0,
    y: f32 = 0,
};

pub const Point = struct { x: f32, y: f32 };

pub const Options = struct {
    dir: Dir = .down,
    node_gap: f32 = 36,
    rank_gap: f32 = 48,
    /// Between a group's edge and what is in it.
    pad: f32 = 16,
};

pub const Size = struct { w: f32, h: f32 };

pub const max_nodes = 400;
pub const max_groups = 80;
pub const max_edges = 800;
const max_items = 4096;
const max_ranks = 1024;
const max_segs = max_items + max_edges;
const max_vars = max_items + 2 * max_groups;
const max_ties = 4 * max_items;
const max_depth = 24;

const Item = struct {
    /// NONE: a stand-in of an edge, or what keeps a group's place in a rank.
    node: u32 = NONE,
    edge: u32 = NONE,
    group: u32,
    rank: u32,
    /// To both sides of its place, across the ranks.
    lo: f32 = 0,
    hi: f32 = 0,
    /// Along the ranks' axis.
    along: f32 = 0,
    key: f32 = 0,
    pos: f32 = 0,
    /// Where it is, and where it wants to be.
    c: f32 = 0,
    t: f32 = 0,
};
const Seg = struct { a: u32, b: u32 };
const Tie = struct { from: u32, to: u32, d: f32 };

pub const Work = struct {
    points: [2 * max_items + 4 * max_edges]Point,
    n_points: usize,

    items: [max_items]Item,
    n: usize,
    segs: [max_segs]Seg,
    n_segs: usize,
    /// The items of rank r: order[start[r]..start[r + 1]].
    order: [max_items]u32,
    best: [max_items]u32,
    start: [max_ranks + 1]u32,
    ranks: usize,
    seg_start: [max_ranks + 1]u32,
    rank_y: [max_ranks]f32,
    rank_h: [max_ranks]f32,
    before: [max_ranks]f32,
    after: [max_ranks]f32,

    rank: [max_nodes]u32,
    state: [max_nodes]u8,
    degree: [max_nodes]u32,
    stack: [max_nodes]u32,
    topo: [max_nodes]u32,
    turned: [max_edges]bool,
    lens: [max_edges]u32,
    first_item: [max_edges]u32,

    span_lo: [max_groups]u32,
    span_hi: [max_groups]u32,
    depth: [max_groups]u32,
    group_key: [max_groups]f32,
    group_n: [max_groups]f32,

    ties: [max_ties]Tie,
    n_ties: usize,
    out_start: [max_vars + 1]u32,
    in_start: [max_vars + 1]u32,
    outs: [max_ties]u32,
    ins: [max_ties]u32,
    vars: [max_vars]u32,
    val: [max_vars]f32,
    left: [max_vars]u32,
    n_vars: usize,

    sep: [max_items]f32,
    sum_w: [max_items]f32,
    sum_x: [max_items]f32,
    run_n: [max_items]u32,
    tree: [max_items + 1]u32,
    /// Neighbours of an item: up are segs into it, down segs out of it.
    up_start: [max_items + 1]u32,
    up: [max_segs]u32,
    down_start: [max_items + 1]u32,
    down: [max_segs]u32,
};

const Pads = struct { before: f32, after: f32, lo: f32, hi: f32 };

pub fn run(k: *Work, nodes: []Node, groups: []Group, edges: []Edge, o: Options) Error!Size {
    if (nodes.len > max_nodes or groups.len > max_groups or edges.len > max_edges) return error.TooLarge;
    k.n = 0;
    k.n_segs = 0;
    k.n_points = 0;
    k.n_ties = 0;
    if (nodes.len == 0) return .{ .w = 0, .h = 0 };
    const flat = o.dir == .right or o.dir == .left;
    for (groups, 0..) |*g, i| {
        var d: u32 = 0;
        var p = g.parent;
        while (p != NONE) : (p = groups[p].parent) {
            d += 1;
            if (d > max_depth or p >= groups.len) return error.TooLarge;
        }
        k.depth[i] = d;
        g.w = 0;
        g.h = 0;
        g.more = 0;
    }

    // Labels stand on a rank of their own, half way; so do edges that share
    // both ends, which could not be told apart otherwise.
    var halves = false;
    for (edges, 0..) |e, i| {
        if (e.a == e.b) continue;
        if (e.label_w > 0) halves = true;
        if (!halves) for (edges[0..i]) |x| if ((x.a == e.a and x.b == e.b) or (x.a == e.b and x.b == e.a)) {
            halves = true;
            break;
        };
    }
    const gap = if (halves) o.rank_gap * 0.5 else o.rank_gap;
    for (edges, 0..) |e, i| k.lens[i] = @as(u32, @max(1, e.len)) * @as(u32, if (halves) 2 else 1);

    acyclic(k, nodes, edges);
    try rankNodes(k, nodes, edges);
    try makeItems(k, nodes, groups, edges, flat);
    try arrange(k, groups);
    try place(k, groups, o, flat);

    // Along the axis.
    const pads = padsOf(o);
    @memset(k.before[0..k.ranks], 0);
    @memset(k.after[0..k.ranks], 0);
    @memset(k.rank_h[0..k.ranks], 0);
    for (k.items[0..k.n]) |*it| {
        const r = it.rank;
        k.rank_h[r] = @max(k.rank_h[r], it.along);
        var b: f32 = 0;
        var a: f32 = 0;
        var g = it.group;
        while (g != NONE) : (g = groups[g].parent) {
            if (k.span_lo[g] == r) b += pads.before(groups[g]);
            if (k.span_hi[g] == r) a += pads.after(groups[g]);
        }
        k.before[r] = @max(k.before[r], b);
        k.after[r] = @max(k.after[r], a);
    }
    settle(k, gap);
    if (flat) {
        // A title wider than its group: the last rank gets more room.
        for (0..groups.len) |i| {
            const g = groups.len - 1 - i;
            if (k.span_lo[g] == NONE) continue;
            const long = extent(k, groups, @intCast(g), pads);
            const lack = groups[g].title_w + 2 * o.pad - (long[1] - long[0]);
            if (lack > 0) {
                groups[g].more = lack;
                k.after[k.span_hi[g]] += lack;
                settle(k, gap);
            }
        }
    }

    // Across: everything to the right of 0.
    var lo: f32 = std.math.floatMax(f32);
    var hi: f32 = -std.math.floatMax(f32);
    for (k.items[0..k.n]) |*it| {
        lo = @min(lo, it.c - it.lo);
        hi = @max(hi, it.c + it.hi);
    }
    for (groups, 0..) |*g, i| {
        if (k.span_lo[i] == NONE) continue;
        const cross = [2]f32{ k.val[k.n + 2 * i], k.val[k.n + 2 * i + 1] };
        lo = @min(lo, cross[0]);
        hi = @max(hi, cross[1]);
        const long = extent(k, groups, @intCast(i), pads);
        g.* = .{ .parent = g.parent, .title_w = g.title_w, .title_h = g.title_h, .more = g.more, .x = cross[0], .w = cross[1] - cross[0], .y = long[0], .h = long[1] - long[0] };
    }
    const last = k.ranks - 1;
    const tall = k.rank_y[last] + k.rank_h[last] / 2 + k.after[last];
    const wide = hi - lo;

    try lines(k, nodes, edges);

    // Turned to the direction asked for.
    const turn = Turn{ .dir = o.dir, .lo = lo, .tall = tall };
    for (k.items[0..k.n]) |*it| if (it.node != NONE) {
        const p = turn.point(it.c, k.rank_y[it.rank]);
        nodes[it.node].x = p.x;
        nodes[it.node].y = p.y;
    };
    for (edges) |*e| {
        const p = turn.point(e.x, e.y);
        e.x = p.x;
        e.y = p.y;
    }
    for (k.points[0..k.n_points]) |*p| p.* = turn.point(p.x, p.y);
    for (groups) |*g| if (g.w > 0) {
        const p = turn.point(g.x, g.y);
        const q = turn.point(g.x + g.w, g.y + g.h);
        g.x = @min(p.x, q.x);
        g.y = @min(p.y, q.y);
        g.w = @max(p.x, q.x) - g.x;
        g.h = @max(p.y, q.y) - g.y;
    };
    return if (flat) .{ .w = tall, .h = wide } else .{ .w = wide, .h = tall };
}

const Turn = struct {
    dir: Dir,
    lo: f32,
    tall: f32,
    fn point(t: Turn, c: f32, y: f32) Point {
        const x = c - t.lo;
        return switch (t.dir) {
            .down => .{ .x = x, .y = y },
            .up => .{ .x = x, .y = t.tall - y },
            .right => .{ .x = y, .y = x },
            .left => .{ .x = t.tall - y, .y = x },
        };
    }
};

const PadsOf = struct {
    pad: f32,
    dir: Dir,
    fn before(p: PadsOf, g: Group) f32 {
        return p.pad + if (p.dir == .down) g.title_h else 0;
    }
    fn after(p: PadsOf, g: Group) f32 {
        return p.pad + g.more + if (p.dir == .up) g.title_h else 0;
    }
    fn low(p: PadsOf, g: Group) f32 {
        return p.pad + if (p.dir == .left or p.dir == .right) g.title_h else 0;
    }
};
fn padsOf(o: Options) PadsOf {
    return .{ .pad = o.pad, .dir = o.dir };
}

/// From where to where a group reaches along the axis.
fn extent(k: *const Work, groups: []const Group, g: u32, pads: PadsOf) [2]f32 {
    var a: f32 = pads.before(groups[g]);
    var b: f32 = pads.after(groups[g]);
    // Groups in it that begin or end on the same rank need their own room.
    for (groups, 0..) |_, i| {
        if (i == g or k.span_lo[i] == NONE) continue;
        var up: f32 = 0;
        var down: f32 = 0;
        var x: u32 = @intCast(i);
        while (x != NONE and x != g) : (x = groups[x].parent) {
            if (k.span_lo[x] == k.span_lo[g]) up += pads.before(groups[x]);
            if (k.span_hi[x] == k.span_hi[g]) down += pads.after(groups[x]);
        }
        if (x != g) continue;
        a = @max(a, up + pads.before(groups[g]));
        b = @max(b, down + pads.after(groups[g]));
    }
    const r0 = k.span_lo[g];
    const r1 = k.span_hi[g];
    return .{ k.rank_y[r0] - k.rank_h[r0] / 2 - a, k.rank_y[r1] + k.rank_h[r1] / 2 + b };
}

fn settle(k: *Work, gap: f32) void {
    var y: f32 = 0;
    for (0..k.ranks) |r| {
        y += k.before[r];
        k.rank_y[r] = y + k.rank_h[r] / 2;
        y += k.rank_h[r] + k.after[r] + gap;
    }
}

// ── Ranks ───────────────────────────────────────────────────────────────────

/// Marks the edges that close a cycle; they are read the other way round.
fn acyclic(k: *Work, nodes: []const Node, edges: []const Edge) void {
    const n = nodes.len;
    @memset(k.state[0..n], 0);
    @memset(k.degree[0..n], 0);
    @memset(k.turned[0..edges.len], false);
    // Edges by their first node.
    @memset(k.up_start[0 .. n + 1], 0);
    for (edges) |e| {
        k.up_start[e.a + 1] += 1;
        if (e.a != e.b) k.degree[e.b] += 1;
    }
    for (0..n) |i| k.up_start[i + 1] += k.up_start[i];
    for (0..n) |i| k.topo[i] = k.up_start[i];
    for (edges, 0..) |e, i| {
        k.up[k.topo[e.a]] = @intCast(i);
        k.topo[e.a] += 1;
    }
    // From the nodes nothing leads to, then from what is left.
    for (0..2) |round| for (0..n) |root| {
        if (k.state[root] != 0 or (round == 0 and k.degree[root] != 0)) continue;
        var depth: usize = 1;
        k.stack[0] = @intCast(root);
        k.state[root] = 1;
        k.topo[root] = k.up_start[root];
        while (depth > 0) {
            const v = k.stack[depth - 1];
            if (k.topo[v] == k.up_start[v + 1]) {
                k.state[v] = 2;
                depth -= 1;
                continue;
            }
            const e = k.up[k.topo[v]];
            k.topo[v] += 1;
            const to = edges[e].b;
            if (to == v) continue;
            if (k.state[to] == 1) k.turned[e] = true else if (k.state[to] == 0) {
                k.state[to] = 1;
                k.topo[to] = k.up_start[to];
                k.stack[depth] = to;
                depth += 1;
            }
        }
    };
}

fn ends(k: *const Work, edges: []const Edge, i: usize) [2]u32 {
    return if (k.turned[i]) .{ edges[i].b, edges[i].a } else .{ edges[i].a, edges[i].b };
}

fn rankNodes(k: *Work, nodes: []const Node, edges: []const Edge) Error!void {
    const n = nodes.len;
    @memset(k.rank[0..n], 0);
    @memset(k.degree[0..n], 0);
    // Edges by the node they leave, as turned.
    @memset(k.up_start[0 .. n + 1], 0);
    for (edges, 0..) |e, i| if (e.a != e.b) {
        const p = ends(k, edges, i);
        k.up_start[p[0] + 1] += 1;
        k.degree[p[1]] += 1;
    };
    for (0..n) |i| k.up_start[i + 1] += k.up_start[i];
    for (0..n) |i| k.stack[i] = k.up_start[i];
    for (edges, 0..) |e, i| if (e.a != e.b) {
        const a = ends(k, edges, i)[0];
        k.up[k.stack[a]] = @intCast(i);
        k.stack[a] += 1;
    };
    var head: usize = 0;
    var tail: usize = 0;
    for (0..n) |i| if (k.degree[i] == 0) {
        k.topo[tail] = @intCast(i);
        tail += 1;
    };
    while (head < tail) : (head += 1) {
        const v = k.topo[head];
        for (k.up[k.up_start[v]..k.up_start[v + 1]]) |e| {
            const to = ends(k, edges, e)[1];
            k.rank[to] = @max(k.rank[to], k.rank[v] + k.lens[e]);
            k.degree[to] -= 1;
            if (k.degree[to] == 0) {
                k.topo[tail] = to;
                tail += 1;
            }
        }
    }
    // Nodes with more edges on than to them come as near to what follows
    // as they can: short edges.
    @memset(k.degree[0..n], 0);
    for (edges, 0..) |e, i| if (e.a != e.b) {
        k.degree[ends(k, edges, i)[1]] += 1;
    };
    var i = tail;
    while (i > 0) {
        i -= 1;
        const v = k.topo[i];
        const out = k.up[k.up_start[v]..k.up_start[v + 1]];
        if (out.len == 0 or out.len <= k.degree[v]) continue;
        var most: u32 = NONE;
        for (out) |e| most = @min(most, k.rank[ends(k, edges, e)[1]] - k.lens[e]);
        k.rank[v] = @max(k.rank[v], most);
    }
    var low: u32 = NONE;
    var high: u32 = 0;
    for (k.rank[0..n]) |r| {
        low = @min(low, r);
        high = @max(high, r);
    }
    for (k.rank[0..n]) |*r| r.* -= low;
    if (high - low + 1 > max_ranks) return error.TooLarge;
    k.ranks = high - low + 1;
}

// ── Items ───────────────────────────────────────────────────────────────────

fn addItem(k: *Work, it: Item) Error!u32 {
    if (k.n == max_items) return error.TooLarge;
    k.items[k.n] = it;
    k.n += 1;
    return @intCast(k.n - 1);
}

fn within(groups: []const Group, inner: u32, outer: u32) bool {
    var g = inner;
    while (g != NONE) : (g = groups[g].parent) if (g == outer) return true;
    return outer == NONE;
}

/// The innermost group both are in.
fn shared(groups: []const Group, a: u32, b: u32) u32 {
    var g = a;
    while (g != NONE and !within(groups, b, g)) g = groups[g].parent;
    return g;
}

fn makeItems(k: *Work, nodes: []const Node, groups: []const Group, edges: []const Edge, flat: bool) Error!void {
    @memset(k.span_lo[0..groups.len], NONE);
    @memset(k.span_hi[0..groups.len], 0);
    for (nodes, 0..) |n, i| {
        const across = if (flat) n.h else n.w;
        _ = try addItem(k, .{ .node = @intCast(i), .group = n.group, .rank = k.rank[i], .lo = across / 2, .hi = across / 2 + n.loop, .along = if (flat) n.w else n.h });
        var g = n.group;
        while (g != NONE) : (g = groups[g].parent) {
            k.span_lo[g] = @min(k.span_lo[g], k.rank[i]);
            k.span_hi[g] = @max(k.span_hi[g], k.rank[i]);
        }
    }
    for (edges, 0..) |e, i| {
        k.first_item[i] = NONE;
        if (e.a == e.b) continue;
        const p = ends(k, edges, i);
        const from = k.rank[p[0]];
        const to = k.rank[p[1]];
        const common = shared(groups, nodes[p[0]].group, nodes[p[1]].group);
        const middle = (from + to) / 2;
        var last = p[0];
        for (from + 1..to) |r| {
            // It leaves a group at its end and enters one at its beginning.
            var home = common;
            var g = nodes[p[0]].group;
            while (g != common) : (g = groups[g].parent) if (r <= k.span_hi[g]) {
                home = g;
                break;
            };
            if (home == common) {
                g = nodes[p[1]].group;
                while (g != common) : (g = groups[g].parent) if (r >= k.span_lo[g]) {
                    home = g;
                    break;
                };
            }
            var it: Item = .{ .edge = @intCast(i), .group = home, .rank = @intCast(r), .lo = 2, .hi = 2 };
            if (r == middle and e.label_w > 0) {
                const across = if (flat) e.label_h else e.label_w;
                it.lo = across / 2 + 2;
                it.hi = across / 2 + 2;
                it.along = if (flat) e.label_w + 8 else e.label_h;
            }
            const id = try addItem(k, it);
            if (k.first_item[i] == NONE) k.first_item[i] = id;
            try addSeg(k, last, id);
            last = id;
        }
        try addSeg(k, last, p[1]);
    }
    // A group holds its place on every rank between its first and its last.
    for (groups, 0..) |_, g| {
        if (k.span_lo[g] == NONE) continue;
        var there: [max_ranks]bool = undefined;
        @memset(there[0..k.ranks], false);
        for (k.items[0..k.n]) |*it| if (within(groups, it.group, @intCast(g))) {
            there[it.rank] = true;
        };
        for (k.span_lo[g]..k.span_hi[g] + 1) |r| if (!there[r]) {
            _ = try addItem(k, .{ .group = @intCast(g), .rank = @intCast(r) });
        };
    }

    // Lists by rank, and the neighbours of each.
    @memset(k.start[0 .. k.ranks + 1], 0);
    for (k.items[0..k.n]) |*it| k.start[it.rank + 1] += 1;
    for (0..k.ranks) |r| k.start[r + 1] += k.start[r];
    for (0..k.ranks) |r| k.seg_start[r] = k.start[r];
    for (k.items[0..k.n], 0..) |*it, i| {
        k.order[k.seg_start[it.rank]] = @intCast(i);
        k.seg_start[it.rank] += 1;
    }
    index(k.up_start[0 .. k.n + 1], k.up[0..k.n_segs], k.segs[0..k.n_segs], true);
    index(k.down_start[0 .. k.n + 1], k.down[0..k.n_segs], k.segs[0..k.n_segs], false);
}

fn addSeg(k: *Work, a: u32, b: u32) Error!void {
    if (k.n_segs == max_segs) return error.TooLarge;
    k.segs[k.n_segs] = .{ .a = a, .b = b };
    k.n_segs += 1;
}

/// For each item the items at the other ends of its segments.
fn index(starts: []u32, list: []u32, segs: []const Seg, up: bool) void {
    @memset(starts, 0);
    for (segs) |s| starts[(if (up) s.b else s.a) + 1] += 1;
    for (0..starts.len - 1) |i| starts[i + 1] += starts[i];
    var i = segs.len;
    // (filled from the back, so that `starts` ends right)
    while (i > 0) {
        i -= 1;
        const s = segs[i];
        const of = (if (up) s.b else s.a) + 1;
        starts[of] -= 1;
        list[starts[of]] = if (up) s.a else s.b;
    }
    // Now starts[i + 1] is where i begins: move them down by one.
    for (0..starts.len - 1) |j| starts[j] = starts[j + 1];
    starts[starts.len - 1] = @intCast(segs.len);
}

// ── Order ───────────────────────────────────────────────────────────────────

const Sorter = struct {
    k: *const Work,
    groups: []const Group,

    fn less(s: Sorter, a: u32, b: u32) bool {
        const k = s.k;
        var x = k.items[a].group;
        var y = k.items[b].group;
        var ka = k.items[a].key;
        var kb = k.items[b].key;
        var ia = a;
        var ib = b;
        const G = max_items;
        // Up to where both stand in the same group.
        while (x != y) {
            const dx: i64 = if (x == NONE) -1 else k.depth[x];
            const dy: i64 = if (y == NONE) -1 else k.depth[y];
            if (dx >= dy) {
                ka = k.group_key[x];
                ia = G + x;
                x = s.groups[x].parent;
            }
            if (dy >= dx) {
                kb = k.group_key[y];
                ib = G + y;
                y = s.groups[y].parent;
            }
        }
        if (ka != kb) return ka < kb;
        return ia < ib;
    }
};

fn sortRank(k: *Work, groups: []const Group, r: usize) void {
    const list = k.order[k.start[r]..k.start[r + 1]];
    std.mem.sort(u32, list, Sorter{ .k = k, .groups = groups }, Sorter.less);
    seat(k, list);
}
fn seat(k: *Work, list: []const u32) void {
    const mid = @as(f32, @floatFromInt(list.len -| 1)) / 2;
    for (list, 0..) |i, p| k.items[i].pos = @as(f32, @floatFromInt(p)) - mid;
}

fn groupKeys(k: *Work, groups: []const Group) void {
    @memset(k.group_key[0..groups.len], 0);
    @memset(k.group_n[0..groups.len], 0);
    for (k.items[0..k.n]) |*it| {
        var g = it.group;
        while (g != NONE) : (g = groups[g].parent) {
            k.group_key[g] += it.pos;
            k.group_n[g] += 1;
        }
    }
    for (k.group_key[0..groups.len], k.group_n[0..groups.len]) |*x, n| if (n > 0) {
        x.* /= n;
    };
}

fn arrange(k: *Work, groups: []const Group) Error!void {
    // At first as they were written; stand-ins between their ends.
    for (k.items[0..k.n], 0..) |*it, i| it.key = @floatFromInt(i);
    for (0..k.ranks) |r| for (k.order[k.start[r]..k.start[r + 1]]) |i| {
        const it = &k.items[i];
        if (it.node != NONE) continue;
        const ups = k.up[k.up_start[i]..k.up_start[i + 1]];
        if (ups.len > 0) it.key = k.items[ups[0]].key + 0.1;
    };
    for (groups, 0..) |_, g| {
        k.group_key[g] = std.math.floatMax(f32);
        for (k.items[0..k.n], 0..) |*it, i| if (within(groups, it.group, @intCast(g))) {
            k.group_key[g] = @min(k.group_key[g], @as(f32, @floatFromInt(i)));
        };
    }
    for (0..k.ranks) |r| sortRank(k, groups, r);
    var fewest = crossings(k);
    @memcpy(k.best[0..k.n], k.order[0..k.n]);
    // Larger graphs get fewer rounds: the time stays short.
    const rounds: usize = if (k.n < 400) 16 else if (k.n < 1500) 10 else 6;
    var stale: usize = 0;
    for (0..rounds) |round| {
        if (fewest == 0 or stale > 5) break;
        groupKeys(k, groups);
        const down = round % 2 == 0;
        for (0..k.ranks) |step| {
            const r = if (down) step else k.ranks - 1 - step;
            for (k.order[k.start[r]..k.start[r + 1]]) |i| {
                const it = &k.items[i];
                const near = if (down) k.up[k.up_start[i]..k.up_start[i + 1]] else k.down[k.down_start[i]..k.down_start[i + 1]];
                it.key = it.pos;
                if (near.len == 0) continue;
                var sum: f32 = 0;
                for (near) |x| sum += k.items[x].pos;
                it.key = sum / @as(f32, @floatFromInt(near.len));
            }
            sortRank(k, groups, r);
        }
        const now = crossings(k);
        if (now < fewest) {
            fewest = now;
            stale = 0;
            @memcpy(k.best[0..k.n], k.order[0..k.n]);
        } else stale += 1;
    }
    @memcpy(k.order[0..k.n], k.best[0..k.n]);
    for (0..k.ranks) |r| seat(k, k.order[k.start[r]..k.start[r + 1]]);
}

/// How many pairs of segments cross, counted with a tree of sums.
fn crossings(k: *Work) u64 {
    var total: u64 = 0;
    for (0..k.ranks -| 1) |r| {
        const here = k.order[k.start[r]..k.start[r + 1]];
        const next = k.start[r + 2] - k.start[r + 1];
        const mid = @as(f32, @floatFromInt(next -| 1)) / 2;
        const tree = k.tree[0 .. next + 1];
        @memset(tree, 0);
        var seen: u64 = 0;
        for (here) |i| {
            const downs = k.down[k.down_start[i]..k.down_start[i + 1]];
            // First count against what came before, then add its own.
            for (downs) |d| {
                var p: usize = @intFromFloat(k.items[d].pos + mid + 1.5);
                var less: u64 = 0;
                while (p > 0) : (p &= p - 1) less += tree[p];
                total += seen - less;
            }
            for (downs) |d| {
                var p: usize = @intFromFloat(k.items[d].pos + mid + 1.5);
                while (p <= next) : (p += p & (~p +% 1)) tree[p] += 1;
                seen += 1;
            }
        }
    }
    return total;
}

// ── Places across the ranks ─────────────────────────────────────────────────

fn tie(k: *Work, from: usize, to: usize, d: f32) Error!void {
    if (k.n_ties == max_ties) return error.TooLarge;
    k.ties[k.n_ties] = .{ .from = @intCast(from), .to = @intCast(to), .d = d };
    k.n_ties += 1;
}

fn place(k: *Work, groups: []const Group, o: Options, flat: bool) Error!void {
    const pads = padsOf(o);
    // What must keep which distance. A group's two edges are places too.
    const lows = k.n;
    k.n_vars = k.n + 2 * groups.len;
    for (k.items[0..k.n], 0..) |*it, i| if (it.group != NONE) {
        const g = groups[it.group];
        try tie(k, lows + 2 * it.group, i, it.lo + pads.low(g));
        try tie(k, i, lows + 2 * it.group + 1, it.hi + o.pad);
    };
    for (groups, 0..) |g, i| {
        if (k.span_lo[i] == NONE) continue;
        if (g.parent != NONE) {
            try tie(k, lows + 2 * g.parent, lows + 2 * i, pads.low(groups[g.parent]));
            try tie(k, lows + 2 * i + 1, lows + 2 * g.parent + 1, o.pad);
        }
        try tie(k, lows + 2 * i, lows + 2 * i + 1, if (flat) g.title_h + 2 * o.pad else g.title_w + 2 * o.pad);
    }
    for (0..k.ranks) |r| {
        const list = k.order[k.start[r]..k.start[r + 1]];
        for (list, 0..) |b, p| {
            const at = k.start[r] + p;
            k.sep[at] = 0;
            if (p == 0) continue;
            const a = list[p - 1];
            const x = &k.items[a];
            const y = &k.items[b];
            const common = shared(groups, x.group, y.group);
            var gap: f32 = if (x.node != NONE and y.node != NONE) o.node_gap else if (x.node == NONE and y.node == NONE) 12 else 20;
            var from: usize = a;
            var to: usize = b;
            var d = x.hi + y.lo;
            var g = x.group;
            while (g != common) : (g = groups[g].parent) {
                d += o.pad;
                from = lows + 2 * g + 1;
            }
            g = y.group;
            while (g != common) : (g = groups[g].parent) {
                d += pads.low(groups[g]);
                to = lows + 2 * g;
            }
            if (from != a or to != b) gap = 20;
            k.sep[at] = d + gap;
            try tie(k, from, to, gap + (if (from == a) x.hi else 0) + (if (to == b) y.lo else 0));
        }
    }
    try sortVars(k);
    // From the left as near as they may be.
    for (k.vars[0..k.n_vars]) |v| {
        k.val[v] = @max(0, lowest(k, v));
        if (v < k.n) k.items[v].c = k.val[v];
    }
    const rounds: usize = if (k.n < 1000) 24 else 12;
    for (0..rounds) |round| {
        const down = round % 2 == 0;
        for (k.items[0..k.n]) |*it| it.t = it.c;
        for (0..k.ranks) |step| {
            const r = if (down) step else k.ranks - 1 - step;
            pull(k, r, if (round + 4 >= rounds) .both else if (down) .up else .down);
        }
        if (groups.len == 0) {
            for (k.items[0..k.n]) |*it| it.c = it.t;
            continue;
        }
        // As far as the groups let them.
        var i = k.n_vars;
        while (i > 0) {
            i -= 1;
            const v = k.vars[i];
            const most = highest(k, v);
            if (v >= k.n) k.val[v] = most else {
                const it = &k.items[v];
                if (it.t > it.c) it.c = @max(it.c, @min(it.t, most));
                k.val[v] = it.c;
            }
        }
        for (k.vars[0..k.n_vars]) |v| {
            const least = lowest(k, v);
            if (v >= k.n) k.val[v] = least else {
                const it = &k.items[v];
                if (it.t < it.c) it.c = @min(it.c, @max(it.t, least));
                k.val[v] = it.c;
            }
        }
    }
    edgesOf(k, groups, o, pads, flat);
}

/// The two edges of each group, close around what is in it.
fn edgesOf(k: *Work, groups: []const Group, o: Options, pads: PadsOf, flat: bool) void {
    const lows = k.n;
    // The furthest each edge may go, as things stand now.
    for (k.items[0..k.n], 0..) |*it, i| k.val[i] = it.c;
    for (k.vars[0..k.n_vars]) |v| if (v >= k.n) {
        k.val[v] = lowest(k, v);
    };
    var free: [max_groups][2]f32 = undefined;
    for (groups, 0..) |_, g| free[g][0] = k.val[lows + 2 * g];
    var i = k.n_vars;
    while (i > 0) {
        i -= 1;
        const v = k.vars[i];
        if (v >= k.n) k.val[v] = highest(k, v);
    }
    for (groups, 0..) |_, g| free[g][1] = k.val[lows + 2 * g + 1];
    // From the innermost out.
    var depth: u32 = max_depth + 1;
    while (depth > 0) {
        depth -= 1;
        for (groups, 0..) |g, n| {
            if (k.depth[n] != depth or k.span_lo[n] == NONE) continue;
            var a: f32 = std.math.floatMax(f32);
            var b: f32 = -std.math.floatMax(f32);
            for (k.items[0..k.n]) |*it| if (it.group == n) {
                a = @min(a, it.c - it.lo);
                b = @max(b, it.c + it.hi);
            };
            for (groups, 0..) |x, m| if (x.parent == n and k.span_lo[m] != NONE) {
                a = @min(a, k.val[lows + 2 * m]);
                b = @max(b, k.val[lows + 2 * m + 1]);
            };
            a -= pads.low(g);
            b += o.pad;
            const lack = (if (flat) g.title_h + 2 * o.pad else g.title_w + 2 * o.pad) - (b - a);
            if (lack > 0) {
                const on_left = std.math.clamp(lack / 2, 0, @max(0, a - free[n][0]));
                const on_right = std.math.clamp(lack - on_left, 0, @max(0, free[n][1] - b));
                a -= lack - on_right;
                b += on_right;
            }
            k.val[lows + 2 * n] = a;
            k.val[lows + 2 * n + 1] = b;
        }
    }
}

/// The least place the distances to the left allow, and the greatest.
fn lowest(k: *const Work, v: u32) f32 {
    var x: f32 = -far;
    for (k.ins[k.in_start[v]..k.in_start[v + 1]]) |i| x = @max(x, k.val[k.ties[i].from] + k.ties[i].d);
    return x;
}
fn highest(k: *const Work, v: u32) f32 {
    var x: f32 = far;
    for (k.outs[k.out_start[v]..k.out_start[v + 1]]) |i| x = @min(x, k.val[k.ties[i].to] - k.ties[i].d);
    return x;
}
const far = 1e6;

/// All places from left to right, so that each comes after those it must
/// keep away from.
fn sortVars(k: *Work) Error!void {
    const n = k.n_vars;
    @memset(k.out_start[0 .. n + 1], 0);
    @memset(k.in_start[0 .. n + 1], 0);
    for (k.ties[0..k.n_ties]) |t| {
        k.out_start[t.from + 1] += 1;
        k.in_start[t.to + 1] += 1;
    }
    for (0..n) |i| {
        k.out_start[i + 1] += k.out_start[i];
        k.in_start[i + 1] += k.in_start[i];
    }
    @memcpy(k.left[0..n], k.out_start[0..n]);
    for (k.ties[0..k.n_ties], 0..) |t, i| {
        k.outs[k.left[t.from]] = @intCast(i);
        k.left[t.from] += 1;
    }
    @memcpy(k.left[0..n], k.in_start[0..n]);
    for (k.ties[0..k.n_ties], 0..) |t, i| {
        k.ins[k.left[t.to]] = @intCast(i);
        k.left[t.to] += 1;
    }
    var tail: usize = 0;
    for (0..n) |i| {
        k.left[i] = k.in_start[i + 1] - k.in_start[i];
        if (k.left[i] == 0) {
            k.vars[tail] = @intCast(i);
            tail += 1;
        }
    }
    var head: usize = 0;
    while (head < tail) : (head += 1) {
        const v = k.vars[head];
        for (k.outs[k.out_start[v]..k.out_start[v + 1]]) |i| {
            const to = k.ties[i].to;
            k.left[to] -= 1;
            if (k.left[to] == 0) {
                k.vars[tail] = to;
                tail += 1;
            }
        }
    }
    // (the order in the ranks is the same for a group everywhere, so there
    // is no circle; if there were, the caller shows the text instead)
    if (tail != n) return error.TooLarge;
}

/// Draws a rank to its neighbours: the places nearest to where each wants to
/// be that keep the distances, by joining those that push each other.
fn pull(k: *Work, r: usize, how: enum { up, down, both }) void {
    const from = k.start[r];
    const list = k.order[from..k.start[r + 1]];
    var runs: usize = 0;
    var off: f32 = 0;
    for (list, 0..) |i, p| {
        const it = &k.items[i];
        off += k.sep[from + p];
        var sum: f32 = 0;
        var weight: f32 = 0;
        if (how != .down) for (k.up[k.up_start[i]..k.up_start[i + 1]]) |x| add(k, it, x, &sum, &weight);
        if (how != .up) for (k.down[k.down_start[i]..k.down_start[i + 1]]) |x| add(k, it, x, &sum, &weight);
        if (weight == 0) {
            weight = 0.2;
            sum = it.t * weight;
        }
        k.sum_x[runs] = sum - off * weight;
        k.sum_w[runs] = weight;
        k.run_n[runs] = 1;
        runs += 1;
        while (runs > 1 and k.sum_x[runs - 2] * k.sum_w[runs - 1] >= k.sum_x[runs - 1] * k.sum_w[runs - 2]) {
            k.sum_x[runs - 2] += k.sum_x[runs - 1];
            k.sum_w[runs - 2] += k.sum_w[runs - 1];
            k.run_n[runs - 2] += k.run_n[runs - 1];
            runs -= 1;
        }
    }
    off = 0;
    var p: usize = 0;
    for (0..runs) |q| {
        const y = k.sum_x[q] / k.sum_w[q];
        for (0..k.run_n[q]) |_| {
            off += k.sep[from + p];
            k.items[list[p]].t = y + off;
            p += 1;
        }
    }
}
fn add(k: *const Work, it: *const Item, x: u32, sum: *f32, weight: *f32) void {
    const o = &k.items[x];
    // Long edges are straight before all else.
    const w: f32 = if (it.node == NONE and o.node == NONE) 8 else if (it.node == NONE or o.node == NONE) 2 else 1;
    sum.* += o.t * w;
    weight.* += w;
}

// ── Edges ───────────────────────────────────────────────────────────────────

fn point(k: *Work, x: f32, y: f32) void {
    k.points[k.n_points] = .{ .x = x, .y = y };
    k.n_points += 1;
}

/// Where edge `i` meets a node: the edges of one side stand apart, in the
/// order of where they lead to.
fn port(k: *const Work, nodes: []const Node, edges: []const Edge, i: usize, node: u32, first: bool) f32 {
    const it = &k.items[node];
    const room = nodes[node].port;
    if (room <= 0) return it.c;
    const mine = toward(k, edges, i, first);
    var n: f32 = 0;
    var before: f32 = 0;
    for (edges, 0..) |e, j| {
        if (e.a == e.b or ends(k, edges, j)[if (first) 0 else 1] != node) continue;
        n += 1;
        const at = toward(k, edges, j, first);
        if (at < mine or (at == mine and j < i)) before += 1;
    }
    if (n < 2) return it.c;
    const step = @min(18, 2 * room / (n - 1));
    return it.c + (before - (n - 1) / 2) * step;
}
/// Where the edge goes from its first or last node.
fn toward(k: *const Work, edges: []const Edge, i: usize, first: bool) f32 {
    const p = ends(k, edges, i);
    if (k.first_item[i] == NONE) return k.items[p[if (first) 1 else 0]].c;
    const n = k.rank[p[1]] - k.rank[p[0]] - 1;
    return k.items[k.first_item[i] + if (first) 0 else n - 1].c;
}

fn lines(k: *Work, nodes: []const Node, edges: []Edge) Error!void {
    for (edges, 0..) |*e, i| {
        e.first = @intCast(k.n_points);
        e.count = 0;
        if (e.a == e.b) continue;
        if (k.n_points + 4 > k.points.len) return error.TooLarge;
        const p = ends(k, edges, i);
        const a = &k.items[p[0]];
        const b = &k.items[p[1]];
        point(k, port(k, nodes, edges, i, p[0], true), k.rank_y[a.rank] + a.along / 2);
        const n = b.rank - a.rank - 1;
        const last = k.points[k.n_points - 1];
        e.x = (last.x + b.c) / 2;
        e.y = (last.y + k.rank_y[b.rank] - b.along / 2) / 2;
        for (0..n) |j| {
            const it = &k.items[k.first_item[i] + j];
            if (k.n_points + 3 > k.points.len) return error.TooLarge;
            // Straight past what stands on this rank.
            const half = k.rank_h[it.rank] / 2;
            const y = k.rank_y[it.rank];
            if (half > 6) {
                point(k, it.c, y - half);
                point(k, it.c, y + half);
            } else point(k, it.c, y);
            if (it.along > 0 or (e.label_w == 0 and j == n / 2)) {
                e.x = it.c;
                e.y = y;
            }
        }
        point(k, port(k, nodes, edges, i, p[1], false), k.rank_y[b.rank] - b.along / 2);
        e.count = @as(u32, @intCast(k.n_points)) - e.first;
        if (k.turned[i]) std.mem.reverse(Point, k.points[e.first..][0..e.count]);
    }
}

/// Points of the curve from p to q that leaves and arrives along the ranks'
/// axis; p itself is not among them. Straight where it can be.
pub fn bend(p: Point, q: Point, dir: Dir, out: *[12]Point) []const Point {
    const flat = dir == .right or dir == .left;
    const across = if (flat) @abs(p.y - q.y) else @abs(p.x - q.x);
    if (across < 0.75) {
        out[0] = q;
        return out[0..1];
    }
    for (out, 1..) |*o, i| {
        const t = @as(f32, @floatFromInt(i)) / out.len;
        const s = t * t * (3 - 2 * t);
        // (a cubic whose middle two points stand half way)
        const m = 1.5 * t * (1 - t) * (1 - t) + 1.5 * t * t * (1 - t) + t * t * t;
        o.* = if (flat) .{ .x = p.x + (q.x - p.x) * m, .y = p.y + (q.y - p.y) * s } else .{ .x = p.x + (q.x - p.x) * s, .y = p.y + (q.y - p.y) * m };
    }
    return out;
}

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;

const T = struct {
    var work: Work = undefined;
    var nodes: [max_nodes]Node = undefined;
    var groups: [max_groups]Group = undefined;
    var edges: [max_edges]Edge = undefined;

    /// What every layout must keep, whatever the graph.
    fn check(nodes_: []const Node, groups_: []const Group, edges_: []const Edge, size: Size) !void {
        for (nodes_, 0..) |a, i| {
            try testing.expect(a.x - a.w / 2 > -0.5 and a.y - a.h / 2 > -0.5 and a.x + a.w / 2 < size.w + 0.5 and a.y + a.h / 2 < size.h + 0.5);
            for (nodes_[0..i]) |b| try testing.expect(apart(rectOf(a), rectOf(b)));
            for (groups_, 0..) |g, j| {
                if (g.w == 0) continue;
                const box = [4]f32{ g.x, g.y, g.x + g.w, g.y + g.h };
                if (a.group != NONE and within(groups_, a.group, @intCast(j))) {
                    const r = rectOf(a);
                    try testing.expect(r[0] >= box[0] - 0.5 and r[1] >= box[1] + g.title_h - 0.5 and r[2] <= box[2] + 0.5 and r[3] <= box[3] + 0.5);
                } else try testing.expect(apart(rectOf(a), box));
            }
        }
        for (groups_, 0..) |g, i| if (g.w > 0) {
            try testing.expect(g.w >= g.title_w);
            for (groups_[0..i], 0..) |x, j| if (x.w > 0 and !within(groups_, @intCast(i), @intCast(j)) and !within(groups_, @intCast(j), @intCast(i)))
                try testing.expect(apart(.{ g.x, g.y, g.x + g.w, g.y + g.h }, .{ x.x, x.y, x.x + x.w, x.y + x.h }));
        };
        for (edges_) |e| if (e.a != e.b) {
            const p = work.points[e.first..][0..e.count];
            try testing.expect(p.len >= 2);
            try testing.expect(near(nodes_[e.a], p[0]) and near(nodes_[e.b], p[p.len - 1]));
        };
    }
    fn rectOf(n: Node) [4]f32 {
        return .{ n.x - n.w / 2, n.y - n.h / 2, n.x + n.w / 2, n.y + n.h / 2 };
    }
    fn near(n: Node, p: Point) bool {
        const r = rectOf(n);
        return p.x > r[0] - 1 and p.x < r[2] + 1 and p.y > r[1] - 1 and p.y < r[3] + 1;
    }
    fn apart(a: [4]f32, b: [4]f32) bool {
        return a[2] <= b[0] + 0.5 or b[2] <= a[0] + 0.5 or a[3] <= b[1] + 0.5 or b[3] <= a[1] + 0.5;
    }
};

test "a chain with a branch, in all four directions" {
    for ([_]Dir{ .down, .up, .right, .left }) |dir| {
        var nodes = [_]Node{ .{ .w = 80, .h = 40 }, .{ .w = 60, .h = 30 }, .{ .w = 100, .h = 40 }, .{ .w = 50, .h = 50 } };
        var edges = [_]Edge{ .{ .a = 0, .b = 1 }, .{ .a = 0, .b = 2, .label_w = 40, .label_h = 16 }, .{ .a = 1, .b = 3 }, .{ .a = 2, .b = 3 }, .{ .a = 3, .b = 0 } };
        const size = try run(&T.work, &nodes, &.{}, &edges, .{ .dir = dir });
        try T.check(&nodes, &.{}, &edges, size);
        const first = nodes[0];
        const last = nodes[3];
        try testing.expect(switch (dir) {
            .down => first.y < last.y,
            .up => first.y > last.y,
            .right => first.x < last.x,
            .left => first.x > last.x,
        });
        // The one edge into the first node comes back up.
        const back = T.work.points[edges[4].first..][0..edges[4].count];
        try testing.expect(T.near(nodes[3], back[0]));
    }
}

test "straight chains are straight" {
    var nodes: [6]Node = @splat(.{ .w = 80, .h = 30 });
    var edges: [5]Edge = undefined;
    for (&edges, 0..) |*e, i| e.* = .{ .a = @intCast(i), .b = @intCast(i + 1) };
    _ = try run(&T.work, &nodes, &.{}, &edges, .{});
    for (nodes) |n| try testing.expectApproxEqAbs(nodes[0].x, n.x, 0.5);
}

test "random graphs with groups keep their distances" {
    var rng = std.Random.DefaultPrng.init(7);
    const r = rng.random();
    for (0..400) |round| {
        const n = 1 + r.uintLessThan(usize, if (round % 40 == 0) 120 else 24);
        const g = r.uintLessThan(usize, 7);
        const m = r.uintLessThan(usize, 2 * n + 1);
        for (T.groups[0..g], 0..) |*x, i| x.* = .{ .parent = if (i > 0 and r.boolean()) r.uintLessThan(u32, @intCast(i)) else NONE, .title_w = r.float(f32) * 160, .title_h = 20 };
        for (T.nodes[0..n]) |*x| x.* = .{ .w = 20 + r.float(f32) * 140, .h = 20 + r.float(f32) * 50, .group = if (g > 0 and r.uintLessThan(u8, 3) > 0) r.uintLessThan(u32, @intCast(g)) else NONE, .port = 10 };
        const labels = r.boolean();
        for (T.edges[0..m]) |*x| x.* = .{ .a = r.uintLessThan(u32, @intCast(n)), .b = r.uintLessThan(u32, @intCast(n)), .label_w = if (labels and r.boolean()) 50 else 0, .label_h = 16, .len = 1 + r.uintLessThan(u16, 3) };
        const dir: Dir = @enumFromInt(r.uintLessThan(u2, 3));
        const size = run(&T.work, T.nodes[0..n], T.groups[0..g], T.edges[0..m], .{ .dir = dir }) catch |e| {
            if (n < 30) return e;
            continue;
        };
        T.check(T.nodes[0..n], T.groups[0..g], T.edges[0..m], size) catch |e| {
            std.debug.print("round {d}: {d} nodes, {d} groups, {d} edges, {s}\n", .{ round, n, g, m, @tagName(dir) });
            return e;
        };
    }
}

test "the largest graphs end, or are refused" {
    var rng = std.Random.DefaultPrng.init(3);
    const r = rng.random();
    for ([_]usize{ 0, 1, 2 }) |how| {
        for (&T.nodes) |*x| x.* = .{ .w = 60, .h = 30 };
        for (&T.edges, 0..) |*x, i| x.* = switch (how) {
            0 => .{ .a = @intCast(i % max_nodes), .b = @intCast((i + 1) % max_nodes) },
            1 => .{ .a = r.uintLessThan(u32, max_nodes), .b = r.uintLessThan(u32, max_nodes) },
            else => .{ .a = 0, .b = @intCast(i % max_nodes) },
        };
        _ = run(&T.work, &T.nodes, &.{}, &T.edges, .{}) catch |e| try testing.expectEqual(error.TooLarge, e);
    }
}
