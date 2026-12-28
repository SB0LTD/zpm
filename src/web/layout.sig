//! Where everything goes: blocks below each other with their margins,
//! floats, and what stands apart from the flow. Lines, flex, grid and
//! tables have files of their own.
const std = @import("std");
const js = @import("js");
const st = @import("style.sig");
const boxes = @import("boxes.sig");
const lines = @import("lines.sig");
const flex = @import("flex.sig");
const grid = @import("grid.sig");
const table = @import("table.sig");
const text = @import("text.sig");
const forms = @import("forms.sig");
const Box = boxes.Box;
const Space = boxes.Space;
const Margin = boxes.Margin;
const Rect = boxes.Rect;
const Style = st.Style;
const Arena = js.heap.Arena;
const Oom = boxes.Oom;
const inf = std.math.inf(f32);

/// The floats of one block formatting context, in its coordinates.
pub const Floats = struct {
    list: js.heap.List(struct { r: Rect, right: bool }) = .{},
    w: f32 = 0,

    /// Narrows [lo, hi), counted from x0, to what is free at y.
    pub fn room(f: *const Floats, y: f32, h: f32, x0: f32, lo: *f32, hi: *f32) void {
        for (f.list.slice()) |q| {
            if (q.r.y >= y + h or q.r.y + q.r.h <= y or q.r.h <= 0) continue;
            if (q.right) hi.* = @min(hi.*, q.r.x - x0) else lo.* = @max(lo.*, q.r.x + q.r.w - x0);
        }
        if (hi.* < lo.*) hi.* = lo.*;
    }
    /// The nearest end of a float below y.
    pub fn below(f: *const Floats, y: f32) f32 {
        var b: f32 = inf;
        for (f.list.slice()) |q| if (q.r.y + q.r.h > y + 0.01) {
            b = @min(b, q.r.y + q.r.h);
        };
        return if (b == inf) y + 1 else b;
    }
    pub fn end(f: *const Floats, side: st.Side) f32 {
        var b: f32 = -inf;
        for (f.list.slice()) |q| if (side == .both or q.right == (side == .right)) {
            b = @max(b, q.r.y + q.r.h);
        };
        return b;
    }
};

pub const Layout = struct {
    a: *Arena,
    text: *text.Text,
    vw: f32 = 800,
    vh: f32 = 600,
    root: *Box = undefined,
    /// What percentages of inline boxes' edges count from.
    inline_w: f32 = 0,
    /// The columns that are filled now, and how wide they are together.
    many: ?*Box = null,
    many_w: f32 = 0,
    depth: u32 = 0,

    pub fn page(l: *Layout, root: *Box) Oom!void {
        l.root = root;
        root.w = l.vw;
        root.laid = null;
        root.known = l.vh;
        const f = try l.floats();
        // The root element collapses with nothing.
        const end = try l.blocks(root, l.vw, f, 0, 0);
        root.h = l.vh;
        root.known = l.vh;
        _ = end;
        try l.apart(root);
        extent(root);
    }
    fn floats(l: *Layout) Oom!*Floats {
        const f = &(try l.a.alloc(Floats, 1))[0];
        f.* = .{};
        return f;
    }

    // ── Sizes ───────────────────────────────────────────────────────────────

    pub fn edgesOf(_: *Layout, b: *Box, w: f32) void {
        const s = b.style;
        if (b.kind == .text or b.kind == .br) return;
        for (0..4) |i| {
            b.m[i] = s.margin[i].or0(w);
            b.p[i] = @max(0, s.padding[i].or0(w));
            b.b[i] = s.edge(i);
        }
        switch (b.kind) {
            .row, .row_group => {
                b.m = @splat(0);
                b.p = @splat(0);
                b.b = @splat(0);
            },
            .cell => b.m = @splat(0),
            .table => if (s.collapse) {
                b.p = @splat(0);
            },
            else => {},
        }
    }
    pub fn measure(l: *Layout, f: *lines.Frame, up: ?*lines.Frame) void {
        const s = f.style;
        const m = l.text.metrics(s);
        f.fa = m.ascent;
        f.fd = m.descent;
        f.x_height = m.x_height;
        const own = m.ascent + m.descent + m.gap;
        const h = s.lineOf() orelse own;
        const lead = h - (m.ascent + m.descent);
        const above = if (s.line_height.kind == .normal) m.gap / 2 else @floor(lead / 2);
        f.asc = m.ascent + above;
        f.desc = h - f.asc;
        const p = up orelse return;
        f.raise = p.raise + switch (s.valign) {
            .baseline => 0,
            .sub => -@floor(p.style.size / 5 + 1),
            .super => @floor(p.style.size / 3 + 1),
            .middle => p.x_height / 2 - (f.asc - f.desc) / 2,
            .text_top => p.fa - f.asc,
            .text_bottom => f.desc - p.fd,
            .len => |x| x.or0(h),
            .top, .bottom => 0,
        };
        f.snap = switch (s.valign) {
            .top => .top,
            .bottom => .bottom,
            else => .no,
        };
    }
    /// The height of the content when the content does not decide it.
    pub fn known(_: *const Layout, b: *const Box) ?f32 {
        return b.known;
    }
    fn toBorder(b: *const Box, x: f32, axis: u1) f32 {
        return if (b.style.border_box) @max(x, b.edges(axis)) else x + b.edges(axis);
    }
    /// A length of the style as the size of the border box.
    pub fn given(l: *Layout, b: *Box, v: st.Len, base: ?f32, axis: u1) Oom!?f32 {
        switch (v.kind) {
            .px => return toBorder(b, @max(0, v.get(base) orelse return null), axis),
            .min, .max, .fit => {
                if (axis == 1) return null;
                const z = try l.inner(b);
                const e = b.edges(0);
                return switch (v.kind) {
                    .min => z[0] + e,
                    .max => z[1] + e,
                    else => @max(z[0] + e, @min(z[1] + e, (base orelse inf) - @max(0, b.m[1]) - @max(0, b.m[3]))),
                };
            },
            else => return null,
        }
    }
    pub fn clampW(l: *Layout, b: *Box, w0: f32, base: ?f32) Oom!f32 {
        var w = w0;
        if (try l.given(b, b.style.max_w, base, 0)) |x| w = @min(w, x);
        if (try l.given(b, b.style.min_w, base, 0)) |x| w = @max(w, x);
        return @max(w, b.edges(0));
    }
    pub fn clampH(l: *Layout, b: *Box, h0: f32, base: ?f32) Oom!f32 {
        var h = h0;
        if (try l.given(b, b.style.max_h, base, 1)) |x| h = @min(h, x);
        if (try l.given(b, b.style.min_h, base, 1)) |x| h = @max(h, x);
        return @max(h, b.edges(1));
    }
    /// Smallest and largest width of the border box, as its surroundings
    /// see it when they have none of their own.
    pub fn sizesOf(l: *Layout, b: *Box) Oom![2]f32 {
        const s = b.style;
        l.edgesOf(b, 0);
        var r: [2]f32 = undefined;
        if (s.width.kind == .px and !s.width.hasPct()) {
            r = @splat((try l.given(b, s.width, 0, 0)).?);
        } else {
            const z = try l.inner(b);
            const e = b.edges(0);
            r = .{ z[0] + e, z[1] + e };
            if (s.width.kind == .min) r[1] = r[0];
            if (s.width.kind == .max) r[0] = r[1];
            if (s.width.hasPct() and (b.kind == .replaced or b.kind == .field)) r[0] = e;
        }
        if (s.max_w.kind != .px or !s.max_w.hasPct()) if (try l.given(b, s.max_w, null, 0)) |x| {
            r = .{ @min(r[0], x), @min(r[1], x) };
        };
        if (s.max_w.hasPct() and b.kind == .replaced) r[0] = b.edges(0);
        if (s.min_w.kind == .fit) {
            const z = try l.inner(b);
            r = .{ @max(r[0], z[0] + b.edges(0)), @max(r[1], z[1] + b.edges(0)) };
        } else if (!s.min_w.hasPct()) if (try l.given(b, s.min_w, null, 0)) |x| {
            r = .{ @max(r[0], x), @max(r[1], x) };
        };
        return r;
    }
    /// With its margins.
    pub fn outer(l: *Layout, b: *Box) Oom![2]f32 {
        const z = try l.sizesOf(b);
        const m = b.m[1] + b.m[3];
        return .{ @max(0, z[0] + m), @max(0, z[1] + m) };
    }
    /// Of the content.
    pub fn inner(l: *Layout, b: *Box) Oom![2]f32 {
        if (b.sizes) |z| return z;
        if (l.depth > 200) return .{ 0, 0 };
        l.depth += 1;
        defer l.depth -= 1;
        var r = [2]f32{ 0, 0 };
        switch (b.kind) {
            .replaced => {
                const z = l.replacedSize(b, .{ .w = 0, .shrink = true });
                r = @splat(@max(0, z[0] - b.edges(0)));
            },
            .field => r = @splat(try l.fieldWidth(b)),
            .flex => r = try flex.sizes(l, b),
            .grid => r = try grid.sizes(l, b),
            .table => r = try table.sizes(l, b),
            else => if (b.lined) {
                r = try lines.sizes(l, b);
            } else {
                var c = b.first;
                var side: f32 = 0;
                while (c) |x| : (c = x.next) {
                    if (x.out == .absolute) continue;
                    const z = try l.outer(x);
                    r[0] = @max(r[0], z[0]);
                    if (x.out == .float) {
                        side += z[1];
                        r[1] = @max(r[1], side);
                    } else {
                        r[1] = @max(r[1], z[1]);
                        if (x.style.clear != .none) side = 0;
                    }
                }
                if (b.legend) |x| r[0] = @max(r[0], (try l.outer(x))[0]);
            },
        }
        if (b.style.columns > 1 and b.kind == .block) r[1] *= @floatFromInt(b.style.columns);
        b.sizes = r;
        return r;
    }
    fn widthOf(l: *Layout, b: *Box, in: Space) Oom!f32 {
        if (in.fix_w) |w| return @max(w, b.edges(0));
        const s = b.style;
        const room = in.w - b.m[1] - b.m[3];
        const w = try l.given(b, s.width, in.w, 0) orelse blk: {
            if (s.ratio > 0 and s.height.kind == .px and b.kind != .table) if (try l.given(b, s.height, in.h, 1)) |h| break :blk h * s.ratio;
            if (in.fix_h) |h| if (s.ratio > 0 and in.shrink) break :blk h * s.ratio;
            if (b.kind == .field) break :blk try l.fieldWidth(b) + b.edges(0);
            if (!in.shrink and b.kind != .table and !(b.node != null and b.node.?.isEl(.button))) break :blk room;
            const z = try l.inner(b);
            const e = b.edges(0);
            break :blk @max(z[0] + e, @min(room, z[1] + e));
        };
        return l.clampW(b, w, in.w);
    }

    /// Lays a box out: afterwards w, h and everything inside it are known;
    /// x and y are its parent's business.
    pub fn box(l: *Layout, b: *Box, in: Space) Oom!void {
        if (b.laid) |x| if (std.meta.eql(x, in)) return;
        return l.flowBox(b, in, null, 0, 0);
    }
    /// The same for the height only, which is remembered for two widths.
    pub fn heightFor(l: *Layout, b: *Box, in: Space) Oom!f32 {
        for (b.measured) |q| if (q) |x| if (std.meta.eql(x.in, in)) {
            b.w = x.w;
            b.h = x.h;
            b.base = x.base;
            return x.h;
        };
        try l.box(b, in);
        b.measured[1] = b.measured[0];
        b.measured[0] = .{ .in = in, .w = b.w, .h = b.h, .base = b.base };
        return b.h;
    }

    fn flowBox(l: *Layout, b: *Box, in: Space, fl0: ?*Floats, ox: f32, oy: f32) Oom!void {
        if (l.depth > 300) return;
        l.depth += 1;
        defer l.depth -= 1;
        l.edgesOf(b, in.w);
        const s = b.style;
        if (b.kind == .replaced) {
            const z = l.replacedSize(b, in);
            b.w = z[0];
            b.h = z[1];
            b.laid = in;
            b.top = .of(b.m[0]);
            b.bottom = .of(b.m[2]);
            return;
        }
        b.w = try l.widthOf(b, in);
        const ew = b.edges(0);
        const eh = b.edges(1);
        const cw = @max(0, b.w - ew);
        var h: ?f32 = in.fix_h orelse try l.given(b, s.height, in.h, 1);
        const by_ratio = h == null and s.ratio > 0;
        if (by_ratio) h = if (s.border_box) b.w / s.ratio else cw / s.ratio + eh;
        if (h) |x| if (in.fix_h == null) {
            h = try l.clampH(b, x, in.h);
        };
        b.known = if (h) |x| @max(0, x - eh) else null;
        b.lo_h = if (try l.given(b, s.min_h, in.h, 1)) |x| @max(0, x - eh) else 0;
        b.hi_h = if (try l.given(b, s.max_h, in.h, 1)) |x| @max(0, x - eh) else inf;
        var own: Floats = .{};
        const closed = b.closed();
        const fl = if (closed or fl0 == null) &own else fl0.?;
        const fx = if (closed or fl0 == null) 0 else ox;
        const fy = if (closed or fl0 == null) 0 else oy;
        b.through = false;
        b.top = .of(b.m[0]);
        b.bottom = .of(b.m[2]);
        const had = fl.list.n;
        var c: f32 = switch (b.kind) {
            .field => try l.fieldIn(b, cw),
            .flex => try flex.lay(l, b, cw),
            .grid => try grid.lay(l, b, cw),
            .table => try table.lay(l, b, cw),
            else => if (s.columns > 0 or s.column_w.kind == .px) try l.columns(b, cw, fl) else if (b.lined) blk: {
                const y = try lines.flow(l, b, cw, b.left(), b.head(), fl, fx, fy);
                break :blk y - b.head();
            } else try l.blocks(b, cw, fl, fx, fy),
        };
        if (closed) for (fl.list.slice()) |q| {
            c = @max(c, q.r.y + q.r.h - b.head());
        };
        if (by_ratio) h = @max(h.?, c + eh);
        var full = h orelse try l.clampH(b, c + eh, in.h);
        if (b.kind == .table) full = @max(full, c + eh);
        b.h = full;
        if (b.centered and b.kind == .block and full - eh > c + 0.01) shift(b, 0, (full - eh - c) / 2);
        if (full - eh > c + 0.01 and b.through) b.through = false;
        if (h != null or full - eh != c) if (b.kind == .block and !closed) {
            // The last child's margin stays inside.
            if (h != null or b.lo_h > c) b.bottom = .of(b.m[2]);
        };
        if (b.marker) |x| {
            // Beside the first line
            const z = (try lines.sizes(l, x))[1];
            try l.box(x, .{ .w = z + 1, .fix_w = z });
            x.x = if (s.rtl) b.w - b.left() + 2 else b.left() - z - 2;
            const v = firstBase(b, b.head());
            x.y = if (v) |y| y - (x.base orelse 0) else b.head();
            if (v == null and full - eh < x.h and h == null) b.h = x.h + eh;
        }
        // (what floats around it changes nothing next time only when there was none)
        b.laid = if (fl0 != null and !closed and fl.list.n + had > 0) null else in;
        if (fl0 != null and !closed) b.laid = null;
    }
    /// Where the first line of words stands.
    fn firstBase(b: *const Box, _: f32) ?f32 {
        return b.base;
    }
    /// Moves the content without the box.
    pub fn shift(b: *Box, dx: f32, dy: f32) void {
        if (b.lined) {
            const p = b.para orelse return;
            for (p.lines) |*q| {
                q.y += dy;
                q.base += dy;
                q.x += dx;
            }
            for (p.frags) |*q| q.x += dx;
            for (p.pieces) |*q| {
                q.x += dx;
                q.y += dy;
            }
            for (p.runs) |r| if (r.kind == .atom) {
                r.box.x += dx;
                r.box.y += dy;
            } else if (r.kind == .float or r.kind == .hung) {
                r.box.x += dx;
                r.box.y += dy;
                r.box.static[0] += dx;
                r.box.static[1] += dy;
            };
        } else {
            var c = b.first;
            while (c) |x| : (c = x.next) {
                x.x += dx;
                x.y += dy;
                x.static[0] += dx;
                x.static[1] += dy;
            }
        }
        if (b.base) |*x| x.* += dy;
        if (b.base_last) |*x| x.* += dy;
    }

    // ── Blocks ──────────────────────────────────────────────────────────────

    /// Nothing in it that would keep margins apart.
    fn hollow(l: *Layout, b: *Box, w: f32) bool {
        if (b.lined or b.closed()) return false;
        l.edgesOf(b, w);
        if (b.p[0] + b.p[2] + b.b[0] + b.b[2] != 0) return false;
        const s = b.style;
        if ((s.height.kind == .px and !s.height.is0()) or s.ratio > 0) return false;
        if (s.min_h.kind == .px and !s.min_h.is0()) return false;
        var c = b.first;
        while (c) |x| : (c = x.next) if (x.out == .flow and !l.hollow(x, w)) return false;
        return true;
    }
    /// The margin above b, with those that come together with it.
    fn topOf(l: *Layout, b: *Box, w: f32) Margin {
        l.edgesOf(b, w);
        var m = Margin.of(b.m[0]);
        if (b.closed() or b.p[0] + b.b[0] != 0 or b.lined or b.kind != .block) return m;
        var c = b.first;
        while (c) |x| : (c = x.next) {
            if (x.out != .flow) continue;
            m = m.with(l.topOf(x, w));
            if (!l.hollow(x, w)) break;
            m = m.with(.of(x.m[2]));
        }
        return m;
    }
    fn blocks(l: *Layout, b: *Box, cw0: f32, fl: *Floats, ox: f32, oy: f32) Oom!f32 {
        const closed = b.closed() or b == l.root;
        const x0 = b.left();
        var y = b.head();
        var pending: Margin = .{};
        var start = !closed and b.p[0] + b.b[0] == 0;
        const starts = start;
        b.base = null;
        b.base_last = null;
        const fieldset = b.node != null and b.node.?.isEl(.fieldset);
        const middle = b.node != null and b.node.?.isEl(.center);
        var lift: f32 = 0;
        var c = b.first;
        while (c) |x| : (c = x.next) {
            x.up = b;
            const cw = if (x.style.spans and l.many == b) l.many_w else cw0;
            if (x.out == .absolute) {
                x.static = .{ x0, y + pending.sum() };
                x.static_up = b;
                continue;
            }
            if (x.out == .float) {
                try l.float(x, b, fl, cw, x0, y + pending.sum(), ox, oy);
                continue;
            }
            if (fieldset and b.legend == null and x.node != null and x.node.?.isEl(.legend)) {
                b.legend = x;
                try l.box(x, .{ .w = cw, .shrink = true });
                x.x = x0 + if (x.style.@"align" == .center) (cw - x.w) / 2 else if (b.style.rtl) cw - x.w else 0;
                // It stands on the border.
                x.y = 0;
                lift = @max(0, x.h - b.b[0]);
                y += lift;
                continue;
            }
            const top = l.topOf(x, cw);
            var cy = y;
            if (!start) {
                pending = pending.with(top);
                cy = y + pending.sum();
            }
            if (x.style.clear != .none) {
                const e = fl.end(x.style.clear) - oy;
                if (e > cy) {
                    cy = e;
                    start = false;
                }
            }
            var w = cw;
            var cx: f32 = 0;
            // Next to a float a closed box is narrower, not under it.
            if (fl.list.n > 0 and x.closed()) {
                var tries: u32 = 0;
                while (tries < 50) : (tries += 1) {
                    var lo: f32 = 0;
                    var hi: f32 = cw;
                    fl.room(oy + cy, 1, ox + x0, &lo, &hi);
                    if (hi - lo >= cw - 0.01) break;
                    const need = if (x.style.width.kind == .auto and x.kind != .table) (try l.sizesOf(x))[0] else (try l.sizesOf(x))[1];
                    if (need + x.m[1] + x.m[3] <= hi - lo) {
                        if (x.style.width.kind == .auto) w = hi - lo;
                        cx = lo;
                        break;
                    }
                    cy = fl.below(oy + cy) - oy;
                }
            }
            // (its x is needed for floats before its width is known)
            l.edgesOf(x, cw);
            const auto_l = x.style.margin[3].kind == .auto;
            const auto_r = x.style.margin[1].kind == .auto;
            const in = Space{ .w = w, .h = b.known };
            var px = x0 + cx + x.m[3];
            if (auto_l or auto_r or b.style.rtl or middle) {
                if (x.kind != .replaced) {
                    const wd = if (x.laid != null and std.meta.eql(x.laid.?, in)) x.w else try l.widthOf(x, in);
                    px = x0 + cx + sideways(x, w, wd, auto_l, auto_r, b.style.rtl, middle);
                }
            }
            if (x.kind == .block and !x.closed()) try l.flowBox(x, in, fl, ox + px, oy + cy) else try l.box(x, in);
            if (x.kind == .replaced) px = x0 + cx + sideways(x, w, x.w, auto_l, auto_r, b.style.rtl, middle);
            x.x = px;
            x.y = cy;
            if (x.base) |v| {
                if (b.base == null) b.base = cy + v;
            }
            if (x.base_last) |v| b.base_last = cy + v;
            if (x.through and x.h == 0) {
                if (!start) pending = pending.with(x.bottom) else pending = pending.with(top).with(x.bottom);
                continue;
            }
            if (start) pending = .{};
            start = false;
            y = cy + x.h;
            pending = x.bottom;
        }
        if (!closed and start and b.b[2] + b.p[2] == 0 and starts) {
            // Empty: its margins are one.
            b.through = true;
            b.bottom = pending.with(.of(b.m[0])).with(.of(b.m[2]));
            return 0;
        }
        if (!closed and b.p[2] + b.b[2] == 0 and b.known == null) {
            b.bottom = pending.with(.of(b.m[2]));
            return y - b.head();
        }
        return @max(0, y + pending.sum() - b.head());
    }
    fn sideways(x: *const Box, w: f32, wd: f32, auto_l: bool, auto_r: bool, rtl: bool, middle: bool) f32 {
        const free = w - wd - x.m[1] - x.m[3];
        if ((auto_l and auto_r) or (middle and !auto_l and !auto_r)) return x.m[3] + @max(0, free / 2);
        if (auto_l) return @max(0, free);
        if (!auto_r and rtl) return x.m[3] + free;
        return x.m[3];
    }

    /// Lays a float out and finds its place, at y (in b) or below.
    pub fn float(l: *Layout, x: *Box, b: *Box, fl0: ?*Floats, cw: f32, x0: f32, y0: f32, ox: f32, oy: f32) Oom!void {
        const fl = fl0 orelse return;
        x.up = b;
        try l.box(x, .{ .w = cw, .h = b.known, .shrink = true });
        const w = x.w + x.m[1] + x.m[3];
        const h = x.h + x.m[0] + x.m[2];
        var y = oy + y0;
        // Not above one that came before
        for (fl.list.slice()) |q| y = @max(y, q.r.y);
        if (x.style.clear != .none) y = @max(y, fl.end(x.style.clear));
        var lo: f32 = 0;
        var hi: f32 = cw;
        for (0..200) |_| {
            lo = 0;
            hi = cw;
            fl.room(y, @max(1, h), ox + x0, &lo, &hi);
            if (w <= hi - lo + 0.01 or (lo == 0 and hi == cw)) break;
            y = fl.below(y);
        }
        const right = x.style.float == .right;
        const at = if (right) hi - w else lo;
        x.x = x0 + at + x.m[3];
        x.y = y - oy + x.m[0];
        _ = try fl.list.add(l.a, .{ .r = .{ .x = ox + x0 + at, .y = y, .w = w, .h = h }, .right = right });
    }

    /// How many columns, how wide, and what is between two.
    pub fn across(s: *const Style, cw: f32) [3]f32 {
        const gap = if (s.col_gap.kind == .normal) s.size else s.col_gap.or0(cw);
        var n: f32 = @floatFromInt(@max(1, s.columns));
        if (s.column_w.kind == .px and s.column_w.px > 0) {
            const m = @max(1, @floor((cw + gap) / (s.column_w.px + gap)));
            n = if (s.columns > 0) @min(n, m) else m;
        }
        return .{ n, @max(1, (cw - gap * (n - 1)) / n), gap };
    }
    /// Columns side by side; a child block or a line is never cut.
    fn columns(l: *Layout, b: *Box, cw: f32, _: *Floats) Oom!f32 {
        const n, const w, const gap = across(b.style, cw);
        var own: Floats = .{};
        const many = .{ l.many, l.many_w };
        l.many = b;
        l.many_w = cw;
        defer l.many, l.many_w = many;
        const total = if (b.lined) try lines.flow(l, b, w, b.left(), b.head(), &own, 0, 0) - b.head() else try l.blocks(b, w, &own, 0, 0);
        if (!b.lined) {
            var x = b.first;
            while (x) |y| : (x = y.next) if (y.style.spans and y.out == .flow) return parts(b, n, w + gap, total);
        }
        var h = b.known orelse (total / n);
        for (0..60) |_| {
            var c = Cut{ .top = b.head(), .head = b.head(), .h = h };
            c.walk(b, 0);
            if (c.col < n or b.known != null) break;
            h += @max(4, total / n / 20);
        }
        var c = Cut{ .top = b.head(), .head = b.head(), .h = h, .step = w + gap, .do = true };
        c.walk(b, 0);
        return @min(h, total);
    }
    /// Columns above, between and below what lies across them all.
    fn parts(b: *Box, n: f32, step: f32, total: f32) f32 {
        var out = b.head();
        var x = b.first;
        while (x) |from| {
            var e: ?*Box = from;
            var top: ?f32 = null;
            while (e) |y| : (e = y.next) if (y.out == .flow) {
                if (y.style.spans) break;
                if (top == null) top = y.y;
            };
            if (top) |y0| {
                const size = (if (e) |y| y.y else b.head() + total) - y0;
                var h = size / n;
                for (0..60) |_| {
                    var c = Cut{ .top = y0, .head = y0, .h = h };
                    c.some(from, e, 0);
                    if (c.col < n) break;
                    h += @max(4, size / n / 20);
                }
                var c = Cut{ .top = y0, .head = y0, .h = h, .step = step, .do = true };
                c.some(from, e, 0);
                var k: ?*Box = from;
                while (k != e) : (k = k.?.next) if (k.?.out == .flow) {
                    k.?.y += out - y0;
                };
                out += @min(h, size);
            }
            const y = e orelse break;
            var k = y.next;
            while (k != null and k.?.out != .flow) k = k.?.next;
            const down = (if (k) |q| q.y else b.head() + total) - y.y;
            y.y = out;
            out += down;
            x = y.next;
        }
        return out - b.head();
    }
    /// Deals what lies in one long column out over several.
    const Cut = struct {
        col: f32 = 0,
        /// Where the present column begins in the long one.
        top: f32,
        head: f32,
        h: f32,
        step: f32 = 0,
        do: bool = false,

        fn next(c: *Cut, y: f32) void {
            c.col += 1;
            c.top = y;
        }
        /// `oy`: where `b` lies in the long column. Its children are moved
        /// from there, and by what `b` itself was not.
        fn walk(c: *Cut, b: *Box, oy: f32) void {
            const col0 = c.col;
            const top0 = c.top;
            if (b.lined) {
                const p = b.para.?;
                for (p.lines, 0..) |*q, i| {
                    const y = oy + q.y;
                    if (y + q.h - c.top > c.h + 0.5 and y > c.top) c.next(y);
                    if (!c.do) continue;
                    const dx = (c.col - col0) * c.step;
                    const dy = top0 - c.top;
                    if (dx == 0) continue;
                    q.y += dy;
                    q.base += dy;
                    q.x += dx;
                    for (p.frags[q.frag..][0..q.n]) |*f| f.x += dx;
                    for (p.pieces) |*z| if (z.line == i) {
                        z.x += dx;
                        z.y += dy;
                    };
                }
                return;
            }
            c.some(b.first, null, oy);
        }
        fn some(c: *Cut, from_: ?*Box, to: ?*Box, oy: f32) void {
            const col0 = c.col;
            const top0 = c.top;
            var k = from_;
            while (k != to) : (k = k.?.next) {
                const x = k.?;
                if (x.out != .flow) continue;
                const y = oy + x.y;
                const long = y + x.h - c.top > c.h + 0.5;
                const cuts = long and x.kind == .block and !x.style.whole and !x.style.clips() and (x.lined or x.first != null);
                if (long and (!cuts or y > c.top + c.h) and y > c.top + 0.5 and (c.top != c.head or y > c.head + x.top.pos + x.top.neg)) c.next(y);
                if (c.do) {
                    x.x += (c.col - col0) * c.step;
                    x.y += top0 - c.top;
                }
                if (cuts) {
                    const from = c.col;
                    const top = c.top;
                    c.walk(x, y);
                    if (c.do and c.col > from) x.h = @max(0, top + c.h - y);
                }
            }
        }
    };

    // ── Pictures and fields ─────────────────────────────────────────────────

    fn replacedSize(l: *Layout, b: *Box, in: Space) [2]f32 {
        const s = b.style;
        const e = [2]f32{ b.edges(0), b.edges(1) };
        var ratio = if (s.ratio > 0 and b.ratio == 0) s.ratio else b.ratio;
        var nw = b.nat_w;
        var nh = b.nat_h;
        if (b.str.len > 0) {
            nw = l.width(s, b.str) + 20;
            nh = @max(16, s.size * 1.25);
            ratio = 0;
        }
        var w: ?f32 = if (in.fix_w) |x| x else (l.given(b, s.width, if (in.shrink and in.w == 0) null else in.w, 0) catch null);
        var h: ?f32 = if (in.fix_h) |x| x else (l.given(b, s.height, in.h, 1) catch null);
        const max_w = if (in.shrink and in.w == 0 and s.max_w.hasPct()) inf else (l.given(b, s.max_w, in.w, 0) catch null) orelse inf;
        const min_w = (l.given(b, s.min_w, in.w, 0) catch null) orelse 0;
        const max_h = (l.given(b, s.max_h, in.h, 1) catch null) orelse inf;
        const min_h = (l.given(b, s.min_h, in.h, 1) catch null) orelse 0;
        const free_w = w == null;
        const free_h = h == null;
        if (w == null) {
            if (h != null and ratio > 0) w = (@min(h.?, max_h) - e[1]) * ratio + e[0] else if (nw > 0) w = nw + e[0] else if (nh > 0 and ratio > 0) w = nh * ratio + e[0] else if (ratio > 0 and in.w > 0) w = in.w - b.m[1] - b.m[3] else w = @as(f32, if (b.str.len == 0 and picture(b)) 0 else 300) + e[0];
        }
        w = @max(min_w, @min(max_w, w.?));
        if (h == null) h = if (ratio > 0) (w.? - e[0]) / ratio + e[1] else @as(f32, if (nh > 0) nh else if (picture(b)) 0 else 150) + e[1];
        const h1 = @max(min_h, @min(max_h, h.?));
        if (h1 != h.? and free_h and free_w and ratio > 0) w = @max(min_w, @min(max_w, (h1 - e[1]) * ratio + e[0]));
        return .{ @max(e[0], w.?), @max(e[1], h1) };
    }
    fn picture(b: *const Box) bool {
        return b.node != null and (b.node.?.isEl(.img) or b.node.?.isEl(.input) or b.node.?.isEl(.object) or b.node.?.isEl(.embed));
    }
    /// The width of words on one line.
    pub fn width(l: *Layout, s: *const Style, str: []const u8) f32 {
        var chars: [256]text.Char = undefined;
        var n: usize = 0;
        var i: usize = 0;
        while (i < str.len and n < chars.len) : (n += 1) chars[n] = .{ .cp = js.strings.decode(str, &i) };
        const keep = l.a.used;
        var out = text.Text.Out{ .a = l.a };
        l.text.shape(chars[0..n], s, &out) catch return 0;
        l.a.used = keep;
        return text.Text.width(chars[0..n]);
    }
    fn fieldWidth(l: *Layout, b: *Box) Oom!f32 {
        const s = b.style;
        const n = b.node orelse return 0;
        if (n.isEl(.select)) {
            var it = forms.options(n);
            var w: f32 = 0;
            var k: usize = 0;
            while (it.next()) |o| : (k += 1) {
                if (k > 300) break;
                const c = if (o.attr("label")) |x| x.chars() else if (o.first) |f| (f.data orelse continue).chars() else continue;
                var buf: [600]u8 = undefined;
                if (c.len() > 190) continue;
                w = @max(w, l.width(s, std.mem.trim(u8, js.strings.toUtf8(c, &buf), " \n\t\r")));
            }
            return @ceil(w) + 21;
        }
        if (n.isEl(.textarea)) return @as(f32, @floatCast(@max(1, n.attrNum("cols") orelse 20))) * 0.55 * s.size + 3;
        if (!n.isEl(.input)) return 160;
        switch (forms.typeOf(n)) {
            .submit, .reset, .button => return if (b.first) |f| (try lines.sizes(l, f))[1] else 0,
            .file => return l.width(s, "Choose File") + 20 + (if (b.first) |f| (try lines.sizes(l, f))[1] else 0),
            .checkbox, .radio => return 13,
            .range => return 129,
            .color => return 44,
            .date => return s.size * 7.4 + 12,
            .time => return s.size * 5.4,
            .@"datetime-local" => return s.size * 11.5 + 12,
            .month, .week => return s.size * 9 + 12,
            else => {
                const size: f32 = @floatCast(n.attrNum("size") orelse 20);
                return @round(size * 0.4414 * s.size + 2.2 * s.size);
            },
        }
    }
    fn fieldIn(l: *Layout, b: *Box, cw: f32) Oom!f32 {
        const x = b.first orelse return if (b.node.?.isEl(.input)) (switch (forms.typeOf(b.node.?)) {
            .range => 16,
            .color => 23,
            else => 13,
        }) else b.style.size;
        x.up = b;
        const n = b.node.?;
        const area = n.isEl(.textarea);
        const t: forms.Type = if (n.isEl(.input)) forms.typeOf(n) else .text;
        var w = cw;
        var at: f32 = 0;
        if (n.isEl(.select)) w -= 18;
        if (t == .file) {
            at = l.width(b.style, "Choose File") + 20;
            w -= at;
        }
        if (t == .date or t == .month or t == .week or t == .@"datetime-local") w -= 18;
        const button = t == .submit or t == .reset or t == .button;
        if (!area and !button) w = @max(w, (try lines.sizes(l, x))[1] + 1);
        try l.box(x, .{ .w = @max(1, w) });
        x.x = b.left() + at;
        x.y = b.head();
        if (b.style.rtl and !area) x.x = @min(x.x, b.left() + at + (cw - at) - x.w);
        if (x.base) |v| {
            b.base = x.y + v;
            b.base_last = b.base;
        }
        const h = if (area) blk: {
            const q = x.para;
            const one = if (q != null and q.?.lines.len > 0) q.?.lines[0].h else b.style.size * 1.2;
            break :blk one * @as(f32, @floatCast(@max(1, n.attrNum("rows") orelse 2)));
        } else x.h;
        if (b.known) |k| if (!area) {
            const d = (k - h) / 2;
            x.y += d;
            if (b.base) |*v| v.* += d;
            if (b.base_last) |*v| v.* += d;
        };
        if (t == .file) return @max(h, b.style.size + 8);
        return h;
    }

    // ── Apart from the flow ─────────────────────────────────────────────────

    pub fn hang(_: *Layout, _: *Box) Oom!void {}

    fn apart(l: *Layout, b: *Box) Oom!void {
        var c = b.first;
        while (c) |x| : (c = x.next) {
            if (x.out == .absolute) try l.place(x);
            try l.apart(x);
        }
    }
    const Holder = struct { up: ?*Box, r: Rect };
    /// The box around, as absolute boxes see it.
    fn holder(l: *Layout, x: *Box) Holder {
        const fixed = x.style.position == .fixed;
        var p = x.parent;
        while (p) |q| : (p = q.parent) {
            if (q == l.root) break;
            if (!(if (fixed) q.style.holdsFixed() else q.style.holdsAbsolute())) continue;
            if (q.anon) continue;
            if (q.kind == .inline_) {
                var r: ?Rect = null;
                const u = q.up orelse continue;
                if (u.para) |pp| for (pp.pieces) |z| if (z.box == q) {
                    if (r) |*w| {
                        const x1 = @max(w.x + w.w, z.x + z.w);
                        const y1 = @max(w.y + w.h, z.y + z.h);
                        w.x = @min(w.x, z.x);
                        w.y = @min(w.y, z.y);
                        w.w = x1 - w.x;
                        w.h = y1 - w.y;
                    } else r = .{ .x = z.x, .y = z.y, .w = z.w, .h = z.h };
                };
                return .{ .up = u, .r = r orelse .{} };
            }
            return .{ .up = q, .r = .{ .x = q.b[3], .y = q.b[0], .w = q.w - q.b[1] - q.b[3], .h = q.h - q.b[0] - q.b[2] } };
        }
        return .{ .up = if (fixed) null else l.root, .r = .{ .w = l.vw, .h = l.vh } };
    }
    fn seen(at: [2]f32, from: ?*Box, cb: Holder) [2]f32 {
        var r = at;
        var q = from;
        while (q) |v| : (q = v.up) {
            if (v == cb.up) break;
            r[0] += v.x;
            r[1] += v.y;
        }
        return .{ r[0] - cb.r.x, r[1] - cb.r.y };
    }
    fn place(l: *Layout, x: *Box) Oom!void {
        const s = x.style;
        const cb = l.holder(x);
        const W = cb.r.w;
        const H = cb.r.h;
        l.edgesOf(x, W);
        // The place it would have had, seen from the box that holds it
        const item = x.parent.?.kind == .flex or x.parent.?.kind == .grid;
        var sx, var sy = seen(x.static, x.static_up, cb);
        const left = s.inset[3].get(W);
        const right = s.inset[1].get(W);
        const top = s.inset[0].get(H);
        const bottom = s.inset[2].get(H);
        var in = Space{ .w = W, .h = H, .shrink = true };
        const plain = x.kind != .replaced and x.kind != .table;
        if (s.width.kind == .auto and left != null and right != null and plain and x.kind != .field) {
            in.fix_w = try l.clampW(x, @max(0, W - left.? - right.? - x.m[1] - x.m[3]), W);
        } else if (s.width.kind == .auto and plain and x.kind != .field and s.ratio == 0) {
            const e = x.edges(0);
            const z = try l.inner(x);
            const room = W - (left orelse if (right == null) (if (x.static_up != null and x.static_up.?.style.rtl) 0 else sx) else 0) - (right orelse 0) - x.m[1] - x.m[3];
            in.fix_w = try l.clampW(x, @max(z[0] + e, @min(room, z[1] + e)), W);
        }
        if (s.height.kind == .auto and top != null and bottom != null and plain and x.kind != .field and s.ratio == 0) {
            in.fix_h = try l.clampH(x, @max(0, H - top.? - bottom.? - x.m[0] - x.m[2]), H);
        }
        try l.box(x, in);
        // In a flex box or grid it stands as if it were the only item.
        if (item) sx, sy = seen(flex.standing(x.parent.?, x), x.parent, cb);
        const rtl = x.static_up != null and x.static_up.?.style.rtl;
        const fw = W - x.w;
        const fh = H - x.h;
        if (left != null and right != null) {
            const a = s.margin[3].kind == .auto;
            const b = s.margin[1].kind == .auto;
            const free = fw - left.? - right.? - x.m[1] - x.m[3];
            x.x = left.? + x.m[3] + if (a and b) @max(0, free / 2) else if (a) free else 0;
        } else if (left) |v| {
            x.x = v + x.m[3];
        } else if (right) |v| {
            x.x = fw - v - x.m[1];
        } else {
            x.x = sx + x.m[3];
            if (rtl and !item) x.x = sx + x.static_up.?.innerW() - x.w - x.m[1];
        }
        if (top != null and bottom != null) {
            const a = s.margin[0].kind == .auto;
            const b = s.margin[2].kind == .auto;
            const free = fh - top.? - bottom.? - x.m[0] - x.m[2];
            x.y = top.? + x.m[0] + if (a and b) @max(0, free / 2) else if (a) free else 0;
        } else if (top) |v| {
            x.y = v + x.m[0];
        } else if (bottom) |v| {
            x.y = fh - v - x.m[2];
        } else x.y = sy + x.m[0];
        x.x += cb.r.x;
        x.y += cb.r.y;
        x.up = cb.up;
    }
};

/// How far the content of each box reaches, for scrolling.
fn extent(b: *Box) void {
    b.sw = b.w - b.b[1] - b.b[3];
    b.sh = b.h - b.b[0] - b.b[2];
    if (b.lined or b.kind == .cell) if (b.para) |p| {
        for (p.lines) |q| b.sh = @max(b.sh, q.y + q.h - b.b[0] + b.p[2]);
        for (p.lines) |q| b.sw = @max(b.sw, q.x + q.w - b.b[3] + (if (b.style.overflow_x == .visible) 0 else b.p[1]));
    };
    var c = b.first;
    while (c) |x| : (c = x.next) {
        if (x.kind == .text or x.kind == .br) continue;
        extent(x);
        if (x.kind == .inline_) continue;
        var u = x.up orelse continue;
        var dx: f32 = 0;
        var dy: f32 = 0;
        // (a box that hangs on one further up counts there)
        const s = x.style;
        if (s.moves()) {
            for (s.transform) |t| switch (t) {
                .translate => |v| {
                    dx += v[0].or0(x.w);
                    dy += v[1].or0(x.h);
                },
                else => {},
            };
            if (s.translate) |v| {
                dx += v[0].or0(x.w);
                dy += v[1].or0(x.h);
            }
        }
        var w = x.w;
        var h = x.h;
        if (s.overflow_x == .visible) w = @max(w, x.sw + x.b[3]);
        if (s.overflow_y == .visible) h = @max(h, x.sh + x.b[0]);
        const pr: f32 = if (x.out == .flow and u.style.overflow_x != .visible) u.p[1] + @max(0, x.m[1]) else 0;
        const pb: f32 = if (x.out == .flow and u.style.overflow_y != .visible) u.p[2] + @max(0, x.m[2]) else 0;
        u.sw = @max(u.sw, x.x + dx + w - u.b[3] + pr);
        u.sh = @max(u.sh, x.y + dy + h - u.b[0] + pb);
    }
}
