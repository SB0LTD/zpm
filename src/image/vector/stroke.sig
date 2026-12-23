//! vector/stroke — strokes as unions of positive pieces.
//!
//! A stroke is built in the path's own space (so a non-uniform transform
//! stretches the pen as SVG and PostScript define it) as a union of
//! pieces, each made positively wound: a quadrilateral per segment, a
//! wedge on the outer side of every join (miter, miter-clip, round or
//! bevel), and the caps (butt, round, square). Filled under the nonzero
//! rule they give the stroke's area; pieces that meet share their edges
//! exactly, so there are no seams. Dashes cut the polylines into runs
//! (restarting at each subpath, as SVG does), each stroked with caps.
//! Nothing is stored: pieces go to the raster as they are made.

const geom = @import("geom.sig");
const poly_mod = @import("poly.sig");
const raster_mod = @import("raster.sig");
const Pt = geom.Pt;
const Mat = geom.Mat;
const Poly = poly_mod.Poly;
const Raster = raster_mod.Raster;

pub const Cap = enum { butt, round, square };
pub const Join = enum { miter, miter_clip, round, bevel };

pub const Style = struct {
    width: f32 = 1,
    cap: Cap = .butt,
    join: Join = .miter,
    miter_limit: f32 = 4,
    /// Dash lengths in the path's units; an odd count repeats twice (SVG).
    dashes: []const f32 = &.{},
    dash_offset: f32 = 0,
};

/// Strokes every contour of `p`, drawn through `m`, into `r`; round parts
/// are traced within `device_tol` pixels.
pub fn stroke(p: *const Poly, st: Style, m: Mat, device_tol: f32, r: *Raster) void {
    if (!(st.width > 0)) return;
    var s = Stroker{ .r = r, .m = m, .hw = st.width / 2, .st = st };
    const dev_r = s.hw * m.maxScale();
    s.round_step = 2 * poly_mod.acos(@max(-1, 1 - device_tol / @max(dev_r, device_tol)));
    if (!(s.round_step > 1e-3)) s.round_step = 1e-3;

    var dash_total: f32 = 0;
    var ndash = st.dashes.len;
    var dashing = ndash > 0;
    for (st.dashes) |d| {
        if (d < 0 or d != d) dashing = false;
        dash_total += d;
    }
    if (ndash % 2 == 1) dash_total *= 2;
    if (!(dash_total > 0)) dashing = false;
    if (ndash % 2 == 1) ndash *= 2;

    var ci: usize = 0;
    while (ci < p.ncont) : (ci += 1) {
        const pts = p.contour(ci);
        const closed = p.contours[ci].closed;
        if (pts.len == 0) continue;
        if (!dashing) {
            s.begin(pts[0]);
            for (pts[1..]) |q| s.to(q);
            if (closed) s.to(pts[0]);
            s.end(closed);
            continue;
        }
        // Dashes: where in the pattern the subpath starts.
        var off = st.dash_offset - dash_total * @floor(st.dash_offset / dash_total);
        var idx: usize = 0;
        while (off >= dashAt(st.dashes, idx)) {
            off -= dashAt(st.dashes, idx);
            idx = (idx + 1) % ndash;
        }
        var rem = dashAt(st.dashes, idx) - off;
        var on = idx % 2 == 0;
        if (on) s.begin(pts[0]);
        const n = if (closed) pts.len + 1 else pts.len;
        var k: usize = 1;
        while (k < n) : (k += 1) {
            const a = pts[k - 1];
            const b = if (k == pts.len) pts[0] else pts[k];
            const seg = b.sub(a);
            const l = seg.len();
            if (l <= 0) continue;
            s.hint = seg.scale(1 / l);
            var t: f32 = 0;
            var guard: u32 = 0;
            while (l - t > rem and guard < 100000) : (guard += 1) {
                t += rem;
                const q = a.lerp(b, t / l);
                if (on) {
                    s.to(q);
                    s.end(false);
                } else {
                    s.begin(q);
                }
                idx = (idx + 1) % ndash;
                rem = dashAt(st.dashes, idx);
                on = !on;
            }
            rem -= l - t;
            if (on) s.to(b);
        }
        if (on) s.end(false);
    }
}

fn dashAt(d: []const f32, i: usize) f32 {
    return d[i % d.len];
}

/// A segment's quadrilateral: start and end corners on its left (+normal)
/// and right sides, and how far its start was cut back on the inside.
const Seg = struct {
    sl: Pt,
    sr: Pt,
    el: Pt,
    er: Pt,
    dir: Pt,
    len: f32,
    cut0: f32 = 0,
};

const Stroker = struct {
    r: *Raster,
    m: Mat,
    hw: f32,
    st: Style,
    round_step: f32 = 0.1,
    first: Pt = .{},
    prev: Pt = .{},
    nseg: u32 = 0,
    /// The newest segment, waiting for the join at its end.
    pending: Seg = undefined,
    /// The first segment, kept until the run ends (a closed run's last join
    /// trims it).
    head: Seg = undefined,
    /// The path's direction where a run has no length of its own (a dash
    /// of zero length still gets caps facing along the path).
    hint: Pt = .{ .x = 1, .y = 0 },

    fn begin(s: *Stroker, p: Pt) void {
        s.first = p;
        s.prev = p;
        s.nseg = 0;
    }

    fn to(s: *Stroker, q: Pt) void {
        const d = q.sub(s.prev);
        const l = d.len();
        if (l <= 1e-9 * (1 + @abs(q.x) + @abs(q.y))) return;
        const dir = d.scale(1 / l);
        const n = dir.perp().scale(s.hw);
        var seg = Seg{ .sl = s.prev.add(n), .sr = s.prev.sub(n), .el = q.add(n), .er = q.sub(n), .dir = dir, .len = l };
        if (s.nseg > 0) {
            s.joinSegs(&s.pending, &seg, s.prev);
            s.flush(s.pending);
        }
        s.pending = seg;
        s.prev = q;
        s.nseg += 1;
    }

    /// A finished segment: drawn, unless it is the run's first (kept).
    fn flush(s: *Stroker, seg: Seg) void {
        if (s.nseg == 1) {
            s.head = seg;
            return;
        }
        s.quad(seg);
    }

    fn quad(s: *Stroker, seg: Seg) void {
        const q = [_]Pt{ seg.sl, seg.el, seg.er, seg.sr };
        s.r.addPolygon(&q, s.m, true);
    }

    fn end(s: *Stroker, closed: bool) void {
        if (s.nseg == 0) {
            // A zero-length subpath: round and square caps make a dot.
            const dir = s.hint;
            switch (s.st.cap) {
                .butt => {},
                .round => s.pie(s.first, s.first, dir.perp(), 2 * geom.pi),
                .square => {
                    const n = dir.perp().scale(s.hw);
                    const f = dir.scale(s.hw);
                    const sq = [_]Pt{ s.first.add(n).add(f), s.first.sub(n).add(f), s.first.sub(n).sub(f), s.first.add(n).sub(f) };
                    s.r.addPolygon(&sq, s.m, true);
                },
            }
            return;
        }
        if (s.nseg == 1) {
            if (closed) return;
            s.quad(s.pending);
            s.cap(s.prev, s.pending.dir);
            s.cap(s.first, s.pending.dir.scale(-1));
            return;
        }
        if (closed) {
            s.joinSegs(&s.pending, &s.head, s.first);
            s.quad(s.pending);
            s.quad(s.head);
            return;
        }
        s.quad(s.pending);
        s.quad(s.head);
        s.cap(s.prev, s.pending.dir);
        s.cap(s.first, s.head.dir.scale(-1));
    }

    /// A cap at p facing along dir (outwards).
    fn cap(s: *Stroker, p: Pt, dir: Pt) void {
        const n = dir.perp().scale(s.hw);
        switch (s.st.cap) {
            .butt => {},
            .square => {
                const f = dir.scale(s.hw);
                const q = [_]Pt{ p.add(n), p.add(n).add(f), p.sub(n).add(f), p.sub(n) };
                s.r.addPolygon(&q, s.m, true);
            },
            .round => s.pie(p, p, dir.perp(), -geom.pi),
        }
    }

    /// The pen's arc around c from direction u (unit) turning by angle,
    /// closed through `pivot` (a pie when pivot is c).
    fn pie(s: *Stroker, pivot: Pt, c: Pt, u: Pt, angle: f32) void {
        var buf: [130]Pt = undefined;
        var n: usize = @intFromFloat(@min(@ceil(@abs(angle) / s.round_step), 128));
        if (n < 1) n = 1;
        const full = @abs(angle) >= 2 * geom.pi - 1e-4;
        var k: usize = 0;
        if (!full) {
            buf[0] = pivot;
            k = 1;
        }
        const a0 = poly_mod.atan2(u.y, u.x);
        const kf = poly_mod.areaFactor(angle / @as(f32, @floatFromInt(n)));
        var i: usize = 0;
        while (i <= n) : (i += 1) {
            if (full and i == n) break;
            const a = a0 + angle * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            // The ends stay on the pen so they meet the segments' edges.
            const rr = if (!full and (i == 0 or i == n)) s.hw else s.hw * kf;
            buf[k] = if (!full and i == 0)
                c.add(u.scale(s.hw))
            else
                .{ .x = c.x + rr * @cos(a), .y = c.y + rr * @sin(a) };
            k += 1;
        }
        s.r.addPolygon(buf[0..k], s.m, true);
    }

    /// The join at v from s0 into s1: the inside corners of both are cut
    /// back to where their inner edges cross (so the pieces tile without
    /// overlapping) when both segments are long enough, and the outer gap
    /// gets its wedge (miter, miter-clip, round or bevel) from that point.
    fn joinSegs(s: *Stroker, s0: *Seg, s1: *Seg, v: Pt) void {
        const d0 = s0.dir;
        const d1 = s1.dir;
        const cr = d0.cross(d1);
        const dt = d0.dot(d1);
        if (@abs(cr) < 1e-7 and dt > 0) return;
        // The outer side: left (+normal) when turning right.
        const side: f32 = if (cr > 0) -1 else 1;
        const n0 = d0.perp().scale(s.hw * side);
        const n1 = d1.perp().scale(s.hw * side);
        const o0 = v.add(n0);
        const o1 = v.add(n1);
        var x = v;
        if (dt > -0.999) {
            const cut = s.hw * @abs(cr) / (1 + dt);
            if (s0.cut0 + cut <= s0.len and cut <= s1.len) {
                x = v.sub(n0).sub(d0.scale(cut));
                if (side > 0) {
                    s0.er = x;
                    s1.sr = x;
                } else {
                    s0.el = x;
                    s1.sl = x;
                }
                s1.cut0 = cut;
            }
        }
        switch (s.st.join) {
            .bevel => s.wedge(x, o0, o1),
            .round => s.pie(x, v, n0.scale(1 / s.hw), poly_mod.atan2(cr, dt)),
            .miter, .miter_clip => {
                // cos of half the angle between the two offset normals.
                const cos_half = @sqrt(@max(0, (1 + n0.dot(n1) / (s.hw * s.hw)) / 2));
                const ratio = if (cos_half > 1e-6) 1 / cos_half else geom.inf;
                if (ratio <= s.st.miter_limit) {
                    const mid = n0.add(n1).unit().scale(s.hw * ratio);
                    const q = [_]Pt{ x, o0, v.add(mid), o1 };
                    s.r.addPolygon(&q, s.m, true);
                } else if (s.st.join == .miter_clip) {
                    // Cut the miter at miter_limit * hw from v.
                    const md = n0.add(n1).unit();
                    const lim = s.st.miter_limit * s.hw;
                    // Where the clip line meets the two offset lines.
                    const t0 = (lim - n0.dot(md)) / @max(d0.dot(md), 1e-6);
                    const t1 = (lim - n1.dot(md)) / @max(-d1.dot(md), 1e-6);
                    const q = [_]Pt{ x, o0, o0.add(d0.scale(t0)), o1.sub(d1.scale(t1)), o1 };
                    s.r.addPolygon(&q, s.m, true);
                } else s.wedge(x, o0, o1);
            },
        }
    }

    fn wedge(s: *Stroker, v: Pt, a: Pt, b: Pt) void {
        const q = [_]Pt{ v, a, b };
        s.r.addPolygon(&q, s.m, true);
    }
};

// ── Tests ──────────────────────────────────────────────────────────

const testing = @import("std").testing;
const IRect = geom.IRect;

const T = struct {
    pts: [512]Pt = undefined,
    cs: [8]poly_mod.Contour = undefined,
    edges: [4096]raster_mod.Edge = undefined,
    acc: [8192]f32 = undefined,
    px: [64 * 64]f32 = [_]f32{0} ** (64 * 64),
};

fn coverage(t: *T, p: *const Poly, st: Style) f64 {
    var r = Raster.init(&t.edges);
    stroke(p, st, .{}, 0.02, &r);
    @memset(&t.px, 0);
    var sink = raster_mod.TestSink{ .w = 64, .h = 64, .px = &t.px };
    r.fill(.nonzero, IRect.wh(64, 64), &t.acc, &sink);
    return sink.sum();
}

test "a butt-capped line covers width times length" {
    var t = T{};
    var p = Poly.init(&t.pts, &t.cs);
    p.moveTo(.{ .x = 10, .y = 10 });
    p.lineTo(.{ .x = 40, .y = 30 });
    const l = @sqrt(@as(f64, 30 * 30 + 20 * 20));
    try testing.expectApproxEqAbs(l * 4, coverage(&t, &p, .{ .width = 4 }), 1e-3);
    // Square caps add width/2 at each end; round caps a whole disc.
    try testing.expectApproxEqAbs(l * 4 + 16, coverage(&t, &p, .{ .width = 4, .cap = .square }), 1e-3);
    try testing.expectApproxEqAbs(l * 4 + geom.pi * 4, coverage(&t, &p, .{ .width = 4, .cap = .round }), 2e-2);
}

test "joins fill the outer corner of a right angle" {
    var t = T{};
    var p = Poly.init(&t.pts, &t.cs);
    p.moveTo(.{ .x = 10, .y = 10 });
    p.lineTo(.{ .x = 40, .y = 10 });
    p.lineTo(.{ .x = 40, .y = 40 });
    // Two 30x4 bars overlapping in a 2x2 corner square, plus the corner:
    // a miter adds the 2x2 outer square, a bevel half of it, round a quarter disc.
    const base: f64 = 30 * 4 * 2 - 4;
    try testing.expectApproxEqAbs(base + 4, coverage(&t, &p, .{ .width = 4 }), 1e-3);
    try testing.expectApproxEqAbs(base + 2, coverage(&t, &p, .{ .width = 4, .join = .bevel }), 1e-3);
    try testing.expectApproxEqAbs(base + geom.pi, coverage(&t, &p, .{ .width = 4, .join = .round }), 1e-2);
    // A miter limit below sqrt(2) turns the right angle's miter to a bevel.
    try testing.expectApproxEqAbs(base + 2, coverage(&t, &p, .{ .width = 4, .miter_limit = 1.2 }), 1e-3);
}

test "a closed square stroke is a frame" {
    var t = T{};
    var p = Poly.init(&t.pts, &t.cs);
    p.rect(10, 10, 20, 20);
    try testing.expectApproxEqAbs(@as(f64, 24 * 24 - 16 * 16), coverage(&t, &p, .{ .width = 4 }), 1e-3);
}

test "dashes cover their share of the line" {
    var t = T{};
    var p = Poly.init(&t.pts, &t.cs);
    p.moveTo(.{ .x = 5, .y = 20 });
    p.lineTo(.{ .x = 45, .y = 20 });
    const d = [_]f32{ 3, 2 };
    // 40 long: 8 dashes of 3 → 24 long, 2 wide.
    try testing.expectApproxEqAbs(@as(f64, 48), coverage(&t, &p, .{ .width = 2, .dashes = &d }), 1e-3);
    // Offset 1 shortens the first dash to 2 and the last one is cut at 45: 2+3*7+... = 2 + 7*3 + 1
    try testing.expectApproxEqAbs(@as(f64, 2 * (2 + 3 * 7 + 1)), coverage(&t, &p, .{ .width = 2, .dashes = &d, .dash_offset = 1 }), 1e-3);
}
