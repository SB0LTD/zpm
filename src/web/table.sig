//! Tables: columns as wide as their cells want them, rows as high.
const std = @import("std");
const st = @import("style.sig");
const boxes = @import("boxes.sig");
const layout = @import("layout.sig");
const Box = boxes.Box;
const Layout = layout.Layout;
const Oom = boxes.Oom;
const inf = std.math.inf(f32);

const Cell = struct { b: *Box, x: u32, y: u32, w: u32, h: u32 };
const Row = struct { b: ?*Box, h: f32 = 0, at: f32 = 0, base: f32 = 0, over: f32 = 0, own: bool = false };
const Col = struct { min: f32 = 0, max: f32 = 0, fixed: bool = false, pct: f32 = 0, w: f32 = 0, at: f32 = 0 };
const Grid = struct { cells: []Cell, rows: []Row, cols: []Col, groups: []*Box, captions: []*Box, gap: [2]f32, edge: [2]f32 };

fn read(l: *Layout, b: *Box) Oom!Grid {
    var n: usize = 0;
    var parts: usize = 0;
    var c = b.first;
    while (c) |x| : (c = x.next) {
        parts += 1;
        n += 1;
        var r = x.first;
        while (r) |y| : (r = y.next) n += 1;
    }
    var rows = try l.a.alloc(Row, n + 1);
    const groups = try l.a.alloc(*Box, parts);
    const captions = try l.a.alloc(*Box, parts);
    var n_rows: usize = 0;
    var n_groups: usize = 0;
    var n_caps: usize = 0;
    var n_cells: usize = 0;
    for ([_]st.Display{ .header_group, .row_group, .footer_group }) |want| {
        c = b.first;
        while (c) |x| : (c = x.next) {
            if (x.out == .absolute) {
                x.static_up = b;
                continue;
            }
            const d = x.style.display;
            if (x.kind == .caption) {
                if (want == .row_group) {
                    x.up = b;
                    captions[n_caps] = x;
                    n_caps += 1;
                }
                continue;
            }
            if (d == .column or d == .column_group) continue;
            if (x.kind == .row_group) {
                if (d != want) continue;
                x.up = b;
                groups[n_groups] = x;
                n_groups += 1;
                var r = x.first;
                while (r) |y| : (r = y.next) if (y.kind == .row) {
                    y.up = x;
                    rows[n_rows] = .{ .b = y };
                    n_rows += 1;
                };
            } else if (want == .row_group and x.kind == .row) {
                x.up = b;
                rows[n_rows] = .{ .b = x };
                n_rows += 1;
            } else if (want == .row_group and !(x.kind == .text or x.kind == .br)) {
                // A cell without a row, or something else: a row of its own
                x.up = b;
                rows[n_rows] = .{ .b = null };
                rows[n_rows].b = x;
                rows[n_rows].own = true;
                n_rows += 1;
            }
        }
    }
    for (rows[0..n_rows]) |r| {
        if (r.own) {
            n_cells += 1;
            continue;
        }
        var k = r.b.?.first;
        while (k) |x| : (k = x.next) n_cells += 1;
    }
    const cells = try l.a.alloc(Cell, n_cells);
    // Which column is free, below cells that reach over rows
    var held: [1000]u32 = @splat(0);
    var n_cols: u32 = 0;
    n_cells = 0;
    for (rows[0..n_rows], 0..) |r, y| {
        var x: u32 = 0;
        var k: ?*Box = if (r.own) r.b else r.b.?.first;
        while (k) |q| : (k = if (r.own) null else q.next) {
            if (q.kind == .text or q.kind == .br or q.out == .absolute) {
                if (q.out == .absolute) q.static_up = b;
                continue;
            }
            while (x < held.len and held[x] > y) x += 1;
            const w: u32 = @min(q.span[0], 1000 - @min(x, 999));
            if (x >= held.len) break;
            const h: u32 = @min(q.span[1], @as(u32, @intCast(n_rows - y)));
            for (held[x..@min(held.len, x + w)]) |*e| e.* = @as(u32, @intCast(y)) + h;
            if (!r.own) q.up = r.b;
            cells[n_cells] = .{ .b = q, .x = x, .y = @intCast(y), .w = w, .h = h };
            n_cells += 1;
            x += w;
            n_cols = @max(n_cols, x);
        }
    }
    var g = Grid{ .cells = cells[0..n_cells], .rows = rows[0..n_rows], .cols = try l.a.alloc(Col, n_cols), .groups = groups[0..n_groups], .captions = captions[0..n_caps], .gap = b.style.spacing, .edge = b.style.spacing };
    for (g.cols) |*x| x.* = .{};
    if (b.style.collapse) {
        // Borders of neighbours lie on each other.
        var e = [4]f32{ 0, 0, 0, 0 };
        for (g.cells) |x| for (0..4) |i| {
            e[i] = @max(e[i], x.b.style.edge(i));
        };
        g.gap = .{ -@min(e[1], e[3]), -@min(e[0], e[2]) };
        g.edge = .{ -@min(b.style.edge(3), e[3]), -@min(b.style.edge(0), e[0]) };
    }
    // Widths of <col>
    var at: usize = 0;
    c = b.first;
    while (c) |x| : (c = x.next) {
        const d = x.style.display;
        if (d != .column and d != .column_group) continue;
        var k: ?*Box = if (d == .column_group and x.first != null) x.first else x;
        while (k) |q| : (k = if (q == x) null else q.next) {
            const span: usize = if (q.node) |m| @intFromFloat(std.math.clamp(m.attrNum("span") orelse 1, 1, 1000)) else 1;
            for (0..span) |_| {
                if (at < g.cols.len) if (q.style.width.kind == .px) {
                    if (q.style.width.pct > 0) g.cols[at].pct = q.style.width.pct else {
                        g.cols[at].fixed = true;
                        g.cols[at].max = q.style.width.px;
                    }
                };
                at += 1;
            }
        }
    }
    return g;
}
fn gaps(g: *const Grid, axis: usize) f32 {
    const n: f32 = @floatFromInt(if (axis == 0) g.cols.len else g.rows.len);
    return if (n == 0) 0 else g.edge[axis] * 2 + g.gap[axis] * (n - 1);
}
/// What the columns ask for.
fn wants(l: *Layout, b: *Box, g: *Grid) Oom!void {
    const fixed = b.style.table_fixed and b.style.width.kind != .auto;
    for (0..2) |pass| for (g.cells) |c| {
        if ((c.w == 1) != (pass == 0)) continue;
        if (fixed and c.y > 0) continue;
        const s = c.b.style;
        var z = try l.sizesOf(c.b);
        if (s.width.kind == .px and s.width.pct == 0) {
            // (a cell is never narrower than its words)
            const e = (try l.inner(c.b))[0] + c.b.edges(0);
            z = .{ e, @max(e, z[1]) };
        }
        if (s.white == .nowrap) z[0] = z[1];
        const part = g.cols[c.x..][0..c.w];
        if (pass == 0) {
            const q = &part[0];
            if (!fixed) q.min = @max(q.min, z[0]);
            if (s.width.kind == .px and s.width.pct > 0) q.pct = @max(q.pct, s.width.pct) else if (s.width.kind == .px) {
                q.max = if (q.fixed) @max(q.max, z[1]) else z[1];
                q.fixed = true;
            } else if (!q.fixed and !fixed) q.max = @max(q.max, z[1]);
            q.max = @max(q.max, q.min);
            continue;
        }
        if (fixed) continue;
        const gap = g.gap[0] * @as(f32, @floatFromInt(c.w - 1));
        inline for (.{ "min", "max" }, 0..) |f, i| {
            var have = gap;
            var weight: f32 = 0;
            for (part) |q| {
                have += @field(q, f);
                weight += q.max;
            }
            const more = z[i] - have;
            if (more > 0) for (part) |*q| {
                @field(q, f) += more * if (weight > 0) q.max / weight else 1 / @as(f32, @floatFromInt(c.w));
            };
        }
        for (part) |*q| q.max = @max(q.max, q.min);
    };
}
pub fn sizes(l: *Layout, b: *Box) Oom![2]f32 {
    var g = try read(l, b);
    try wants(l, b, &g);
    var r = [2]f32{ gaps(&g, 0), gaps(&g, 0) };
    var pct: f32 = 0;
    var rest: f32 = 0;
    var most: f32 = 0;
    for (g.cols) |c| {
        r[0] += c.min;
        r[1] += c.max;
        if (c.pct > 0) {
            pct += c.pct;
            most = @max(most, c.max * 100 / c.pct);
        } else rest += c.max;
    }
    if (pct > 0) r[1] = @max(r[1], @max(@min(most, 10000), if (pct < 100) rest * 100 / (100 - pct) else 0));
    for (g.captions) |c| r[0] = @max(r[0], (try l.outer(c))[0]);
    r[1] = @max(r[0], r[1]);
    return r;
}
fn divide(cols: []Col, room: f32, same: bool) void {
    var min: f32 = 0;
    var max: f32 = 0;
    var pct: f32 = 0;
    for (cols) |*c| {
        c.w = c.min;
        min += c.min;
        max += c.max;
        pct += c.pct;
    }
    if (cols.len == 0) return;
    if (same) {
        // The first row decides, the others share alike.
        var free = room;
        var n: f32 = 0;
        for (cols) |*c| {
            if (c.pct > 0) c.w = room * c.pct / 100 else if (c.fixed) c.w = c.max else n += 1;
            if (c.pct > 0 or c.fixed) free -= c.w;
        }
        for (cols) |*c| if (!(c.pct > 0 or c.fixed)) {
            c.w = @max(0, free / n);
        };
        if (n == 0 and free > 0) for (cols) |*c| {
            c.w += free / @as(f32, @floatFromInt(cols.len));
        };
        return;
    }
    if (room <= min) return;
    if (pct > 0) {
        const k = if (pct > 100) 100 / pct else 1;
        for (cols) |*c| if (c.pct > 0) {
            c.max = @max(c.min, room * c.pct * k / 100);
        };
        max = 0;
        for (cols) |c| max += c.max;
    }
    if (room < max) {
        const k = (room - min) / (max - min);
        for (cols) |*c| c.w = c.min + (c.max - c.min) * k;
        return;
    }
    // More than they want: those without a width of their own take it.
    var weight: f32 = 0;
    var loose = false;
    for (cols) |c| if (!c.fixed and c.pct == 0) {
        weight += c.max;
        loose = true;
    };
    const free = room - max;
    for (cols) |*c| {
        c.w = c.max;
        if (loose) {
            if (!c.fixed and c.pct == 0) c.w += if (weight > 0) free * c.max / weight else free / @as(f32, @floatFromInt(cols.len));
        } else c.w += if (max > 0) free * c.max / max else free / @as(f32, @floatFromInt(cols.len));
    }
}
fn width(g: *const Grid, c: Cell) f32 {
    var w = g.gap[0] * @as(f32, @floatFromInt(c.w - 1));
    for (g.cols[c.x..][0..c.w]) |q| w += q.w;
    return w;
}
pub fn lay(l: *Layout, b: *Box, cw: f32) Oom!f32 {
    var g = try read(l, b);
    try wants(l, b, &g);
    divide(g.cols, cw - gaps(&g, 0), b.style.table_fixed and b.style.width.kind != .auto);
    var x = g.edge[0];
    for (g.cols) |*c| {
        c.at = x;
        x += c.w + g.gap[0];
    }
    // Heights
    for (g.cells) |c| {
        const q = c.b;
        l.edgesOf(q, cw);
        const h = try l.heightFor(q, .{ .w = width(&g, c), .fix_w = width(&g, c) });
        if (c.h == 1) {
            const r = &g.rows[c.y];
            r.h = @max(r.h, h);
            if (q.style.valign == .baseline) {
                const v = q.base orelse 0;
                r.base = @max(r.base, v);
            }
        }
    }
    for (g.cells) |c| if (c.h == 1 and c.b.style.valign == .baseline) {
        const r = &g.rows[c.y];
        r.h = @max(r.h, r.base - (c.b.base orelse 0) + c.b.h);
    };
    for (g.rows) |*r| if (!r.own) {
        if (r.b.?.style.height.get(b.known)) |h| r.h = @max(r.h, h);
    };
    for (g.cells) |c| if (c.h > 1) {
        var have = g.gap[1] * @as(f32, @floatFromInt(c.h - 1));
        for (g.rows[c.y..][0..c.h]) |r| have += r.h;
        if (c.b.h > have) g.rows[c.y + c.h - 1].h += c.b.h - have;
    };
    var top: f32 = 0;
    for (g.captions) |c| {
        l.edgesOf(c, cw);
        try l.box(c, .{ .w = b.w });
        c.x = c.m[3];
        if (!b.style.caption_bottom and !c.style.caption_bottom) {
            c.y = top + c.m[0];
            top += c.h + c.m[0] + c.m[2];
        }
    }
    var total = gaps(&g, 1);
    for (g.rows) |r| total += r.h;
    if (g.rows.len == 0) total = 0;
    const want = @max(b.known orelse 0, b.lo_h);
    if (want > total and g.rows.len > 0) {
        const sum = total - gaps(&g, 1);
        for (g.rows) |*r| r.h += (want - total) * if (sum > 0) r.h / sum else 1 / @as(f32, @floatFromInt(g.rows.len));
        total = want;
    }
    b.grid_y = top;
    b.grid_h = total + b.edges(1);
    const y0 = top + b.head();
    var y = g.edge[1];
    for (g.rows) |*r| {
        r.at = y;
        y += r.h + g.gap[1];
    }
    // Rows and their groups: what their cells fill
    for (g.groups) |q| {
        q.x = b.left();
        q.w = cw;
        var lo: f32 = inf;
        var hi: f32 = 0;
        for (g.rows) |r| if (r.b.?.parent == q) {
            lo = @min(lo, r.at);
            hi = @max(hi, r.at + r.h);
        };
        if (lo == inf) lo = 0;
        q.y = y0 + lo;
        q.h = @max(0, hi - lo);
        for (g.rows) |r| if (r.b.?.parent == q) {
            r.b.?.y = r.at - lo;
        };
    }
    for (g.rows) |r| if (!r.own) {
        const q = r.b.?;
        q.x = if (q.parent == b) b.left() else 0;
        if (q.parent == b) q.y = y0 + r.at;
        q.w = cw;
        q.h = r.h;
    };
    b.base = null;
    for (g.cells) |c| {
        const q = c.b;
        var h = g.gap[1] * @as(f32, @floatFromInt(c.h - 1));
        for (g.rows[c.y..][0..c.h]) |r| h += r.h;
        const natural = q.h;
        const w = width(&g, c);
        const v = q.style.valign;
        q.laid = null;
        try l.box(q, .{ .w = w, .fix_w = w, .fix_h = if (natural > h) natural else h });
        const free = h - natural;
        if (free > 0.01 and q.kind == .cell) switch (v) {
            .middle => layout.Layout.shift(q, 0, free / 2),
            .bottom => layout.Layout.shift(q, 0, free),
            .baseline => layout.Layout.shift(q, 0, @max(0, @min(free, g.rows[c.y].base - (q.base orelse 0)))),
            else => {},
        };
        q.laid = null;
        const at = g.cols[c.x].at;
        q.x = (if (g.rows[c.y].own) b.left() else 0) + if (b.style.rtl) cw - at - w else at;
        q.y = if (g.rows[c.y].own) y0 + g.rows[c.y].at else 0;
        if (b.base == null) if (q.base) |z| {
            b.base = y0 + g.rows[c.y].at + z;
        };
    }
    b.base_last = b.base;
    for (g.captions) |c| if (b.style.caption_bottom or c.style.caption_bottom) {
        c.y = top + b.grid_h + c.m[0];
        top += c.h + c.m[0] + c.m[2];
    };
    return total + top;
}
