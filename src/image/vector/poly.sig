//! vector/poly — paths flattened to polylines in the caller's storage.
//!
//! A `Poly` takes move/line/quadratic/cubic/arc commands and keeps only
//! straight segments: curves are cut into as many uniform pieces as keep
//! every piece within `tol` of the curve (the second-difference bound), so
//! the error is the same at every scale when `tol` is set from the
//! transform the path will be drawn through (`setTolerance`). Points and
//! contours live in slices the caller gives; once they are full, further
//! points are dropped and `overflow` says so.

const geom = @import("geom.sig");
const Pt = geom.Pt;
const Mat = geom.Mat;
const Rect = geom.Rect;

pub const Contour = struct {
    start: u32,
    len: u32,
    closed: bool,
};

pub const Poly = struct {
    pts: []Pt,
    contours: []Contour,
    npts: u32 = 0,
    ncont: u32 = 0,
    /// Flatness in the path's own units.
    tol: f32 = 0.25,
    overflow: bool = false,
    /// A contour is being built (its entry is contours[ncont - 1]).
    open: bool = false,
    cur: Pt = .{},
    start: Pt = .{},

    pub fn init(pts: []Pt, contours: []Contour) Poly {
        return .{ .pts = pts, .contours = contours };
    }

    pub fn reset(p: *Poly) void {
        p.npts = 0;
        p.ncont = 0;
        p.overflow = false;
        p.open = false;
        p.cur = .{};
        p.start = .{};
    }

    /// Sets the flatness so curves are within `device_tol` pixels once
    /// drawn through `m`.
    pub fn setTolerance(p: *Poly, m: Mat, device_tol: f32) void {
        p.tol = device_tol / m.maxScale();
    }

    pub fn contour(p: *const Poly, i: usize) []const Pt {
        const c = p.contours[i];
        return p.pts[c.start..][0..c.len];
    }

    pub fn moveTo(p: *Poly, q: Pt) void {
        p.open = false;
        p.cur = q;
        p.start = q;
    }

    fn begin(p: *Poly) bool {
        if (p.open) return true;
        if (p.ncont >= p.contours.len or p.npts >= p.pts.len) {
            p.overflow = true;
            return false;
        }
        p.contours[p.ncont] = .{ .start = p.npts, .len = 1, .closed = false };
        p.ncont += 1;
        p.pts[p.npts] = p.cur;
        p.npts += 1;
        p.open = true;
        return true;
    }

    fn push(p: *Poly, q: Pt) void {
        if (p.npts >= p.pts.len) {
            p.overflow = true;
            return;
        }
        p.pts[p.npts] = q;
        p.npts += 1;
        p.contours[p.ncont - 1].len += 1;
    }

    pub fn lineTo(p: *Poly, q: Pt) void {
        if (!p.begin()) return;
        p.push(q);
        p.cur = q;
    }

    pub fn quadTo(p: *Poly, c: Pt, q: Pt) void {
        if (!p.begin()) return;
        const p0 = p.cur;
        const ddx = p0.x - 2 * c.x + q.x;
        const ddy = p0.y - 2 * c.y + q.y;
        const dd = @sqrt(ddx * ddx + ddy * ddy);
        const n = pieces(@sqrt(dd / (4 * p.tol)));
        var i: u32 = 1;
        const step = 1 / @as(f32, @floatFromInt(n));
        while (i < n) : (i += 1) {
            const t = step * @as(f32, @floatFromInt(i));
            const mt = 1 - t;
            p.push(.{
                .x = mt * mt * p0.x + 2 * mt * t * c.x + t * t * q.x,
                .y = mt * mt * p0.y + 2 * mt * t * c.y + t * t * q.y,
            });
        }
        p.push(q);
        p.cur = q;
    }

    pub fn cubicTo(p: *Poly, c1: Pt, c2: Pt, q: Pt) void {
        if (!p.begin()) return;
        const p0 = p.cur;
        const ax = p0.x - 2 * c1.x + c2.x;
        const ay = p0.y - 2 * c1.y + c2.y;
        const bx = c1.x - 2 * c2.x + q.x;
        const by = c1.y - 2 * c2.y + q.y;
        const l = @max(@sqrt(ax * ax + ay * ay), @sqrt(bx * bx + by * by));
        const n = pieces(@sqrt(0.75 * l / p.tol));
        const step = 1 / @as(f32, @floatFromInt(n));
        var i: u32 = 1;
        while (i < n) : (i += 1) {
            const t = step * @as(f32, @floatFromInt(i));
            const mt = 1 - t;
            const k0 = mt * mt * mt;
            const k1 = 3 * mt * mt * t;
            const k2 = 3 * mt * t * t;
            const k3 = t * t * t;
            p.push(.{
                .x = k0 * p0.x + k1 * c1.x + k2 * c2.x + k3 * q.x,
                .y = k0 * p0.y + k1 * c1.y + k2 * c2.y + k3 * q.y,
            });
        }
        p.push(q);
        p.cur = q;
    }

    /// SVG's elliptical arc from the current point to `q` (radii, x-axis
    /// rotation in degrees, large-arc and sweep flags), with the spec's
    /// out-of-range corrections: zero radii draw a line, radii too small
    /// to reach `q` are scaled up.
    pub fn arcTo(p: *Poly, rx_in: f32, ry_in: f32, rot_deg: f32, large: bool, sweep: bool, q: Pt) void {
        const p0 = p.cur;
        if (p0.x == q.x and p0.y == q.y) return;
        var rx = @abs(rx_in);
        var ry = @abs(ry_in);
        if (rx < 1e-9 or ry < 1e-9) return p.lineTo(q);
        const phi = rot_deg * (geom.pi / 180.0);
        const cphi = @cos(phi);
        const sphi = @sin(phi);
        const dx2 = (p0.x - q.x) / 2;
        const dy2 = (p0.y - q.y) / 2;
        const x1p = cphi * dx2 + sphi * dy2;
        const y1p = -sphi * dx2 + cphi * dy2;
        const lam = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry);
        if (lam > 1) {
            const s = @sqrt(lam);
            rx *= s;
            ry *= s;
        }
        const rx2 = rx * rx;
        const ry2 = ry * ry;
        var num = rx2 * ry2 - rx2 * y1p * y1p - ry2 * x1p * x1p;
        if (num < 0) num = 0;
        const den = rx2 * y1p * y1p + ry2 * x1p * x1p;
        var co = if (den > 0) @sqrt(num / den) else 0;
        if (large == sweep) co = -co;
        const cxp = co * rx * y1p / ry;
        const cyp = -co * ry * x1p / rx;
        const cx = cphi * cxp - sphi * cyp + (p0.x + q.x) / 2;
        const cy = sphi * cxp + cphi * cyp + (p0.y + q.y) / 2;
        const ux = (x1p - cxp) / rx;
        const uy = (y1p - cyp) / ry;
        const vx = (-x1p - cxp) / rx;
        const vy = (-y1p - cyp) / ry;
        const th1 = atan2(uy, ux);
        var dth = atan2(vy, vx) - th1;
        if (sweep and dth < 0) dth += 2 * geom.pi;
        if (!sweep and dth > 0) dth -= 2 * geom.pi;
        p.ellipseArc(.{ .x = cx, .y = cy }, rx, ry, phi, th1, dth);
        // The end point exactly, whatever rounding did.
        if (p.open and p.npts > 0) p.pts[p.npts - 1] = q;
        p.cur = q;
    }

    /// An arc of the ellipse centred on `c` (radii rx, ry, rotated by phi
    /// radians) from angle th0 through dth, from the current point.
    pub fn ellipseArc(p: *Poly, c: Pt, rx: f32, ry: f32, phi: f32, th0: f32, dth: f32) void {
        if (!p.begin()) return;
        const n = arcPieces(@max(rx, ry), @abs(dth), p.tol);
        const cphi = @cos(phi);
        const sphi = @sin(phi);
        const k = areaFactor(dth / @as(f32, @floatFromInt(n)));
        var i: u32 = 1;
        while (i <= n) : (i += 1) {
            const t = th0 + dth * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            const kk = if (i == n) 1 else k;
            const ex = kk * rx * @cos(t);
            const ey = kk * ry * @sin(t);
            p.push(.{ .x = c.x + cphi * ex - sphi * ey, .y = c.y + sphi * ex + cphi * ey });
        }
        p.cur = p.pts[p.npts - 1];
    }

    /// A whole ellipse as its own closed contour.
    pub fn ellipse(p: *Poly, c: Pt, rx: f32, ry: f32) void {
        p.moveTo(.{ .x = c.x + rx, .y = c.y });
        p.ellipseArc(c, rx, ry, 0, 0, 2 * geom.pi);
        p.close();
    }

    pub fn rect(p: *Poly, x: f32, y: f32, w: f32, h: f32) void {
        p.moveTo(.{ .x = x, .y = y });
        p.lineTo(.{ .x = x + w, .y = y });
        p.lineTo(.{ .x = x + w, .y = y + h });
        p.lineTo(.{ .x = x, .y = y + h });
        p.close();
    }

    pub fn close(p: *Poly) void {
        if (p.open) {
            p.contours[p.ncont - 1].closed = true;
            p.open = false;
        }
        p.cur = p.start;
    }

    /// The bounds of every point (curves are within `tol` of theirs).
    pub fn bounds(p: *const Poly) Rect {
        var r = Rect{};
        for (p.pts[0..p.npts]) |q| r.addPt(q);
        return r;
    }
};

fn pieces(v: f32) u32 {
    if (!(v == v) or v <= 1) return 1;
    if (v >= 4096) return 4096;
    return @intFromFloat(@ceil(v));
}

/// How far out of the curve to put the inner vertices of an arc cut into
/// chords of `step` radians so the polygon keeps the arc's area: each chord
/// cuts off a segment of 2/3 its sagitta times its length, so the vertices
/// go out by 2/3 of the sagitta (the chords then straddle the curve).
pub fn areaFactor(step: f32) f32 {
    const sag = 1 - @cos(@abs(step) * 0.5);
    return 1 + sag * (2.0 / 3.0);
}

/// How many chords keep an arc of radius r within tol.
pub fn arcPieces(r: f32, angle: f32, tol: f32) u32 {
    if (!(r > tol)) return @max(1, pieces(angle / (geom.pi / 2)));
    const step = 2 * acos(1 - tol / r);
    return pieces(angle / @max(step, 1e-4));
}

pub fn acos(x: f32) f32 {
    return atan2(@sqrt(@max(0, 1 - x * x)), x);
}

/// atan2 by a minimax polynomial on [0, 1] (error under 1e-5 radians).
pub fn atan2(y: f32, x: f32) f32 {
    const ax = @abs(x);
    const ay = @abs(y);
    if (ax == 0 and ay == 0) return 0;
    const swap = ay > ax;
    const t = if (swap) ax / ay else ay / ax;
    const s = t * t;
    var r = ((((-0.0040540580 * s + 0.0218612288) * s - 0.0559098861) * s + 0.0964200441) * s - 0.1390853351) * s;
    r = ((r + 0.1994653599) * s - 0.3332985605) * s * t + t;
    if (swap) r = geom.pi / 2 - r;
    if (x < 0) r = geom.pi - r;
    if (y < 0) r = -r;
    return r;
}

const testing = @import("std").testing;

test "atan2 and acos agree with the reference to 1e-5" {
    const std = @import("std");
    var i: i32 = -20;
    while (i <= 20) : (i += 1) {
        const a = @as(f32, @floatFromInt(i)) * 0.157;
        const x = @cos(a) * 3.5;
        const y = @sin(a) * 3.5;
        try testing.expectApproxEqAbs(std.math.atan2(y, x), atan2(y, x), 2e-5);
    }
    try testing.expectApproxEqAbs(@as(f32, geom.pi / 3.0), acos(0.5), 2e-5);
}

test "curves are flattened within tolerance" {
    var pts: [4096]Pt = undefined;
    var cs: [8]Contour = undefined;
    var p = Poly.init(&pts, &cs);
    p.tol = 0.01;
    p.moveTo(.{ .x = 0, .y = 0 });
    p.quadTo(.{ .x = 50, .y = 100 }, .{ .x = 100, .y = 0 });
    // Every point on the quad's curve: y = 2x(1 - x/100) for x = 100t.
    for (p.contour(0)) |q| {
        const t = q.x / 100;
        try testing.expectApproxEqAbs(2 * 100 * t * (1 - t) * 0.5 * 2, q.y, 1e-3);
    }
    p.reset();
    p.tol = 0.05;
    p.ellipse(.{ .x = 0, .y = 0 }, 10, 10);
    try testing.expect(p.contours[0].closed);
    // The vertices sit just outside and the chords' middles just inside,
    // both within tol.
    const c = p.contour(0);
    for (c) |q| try testing.expect(@abs(q.len() - 10) <= 0.05);
    const mid = c[1].lerp(c[2], 0.5);
    try testing.expect(@abs(10 - mid.len()) <= 0.05);
}

test "an arc's centre and sweep follow the SVG flags" {
    var pts: [1024]Pt = undefined;
    var cs: [4]Contour = undefined;
    var p = Poly.init(&pts, &cs);
    p.tol = 0.01;
    // A half circle of radius 5 from (0,0) to (10,0), sweeping through y<0
    // (sweep=1 is the positive-angle direction: clockwise on screen).
    p.moveTo(.{ .x = 0, .y = 0 });
    p.arcTo(5, 5, 0, false, true, .{ .x = 10, .y = 0 });
    var miny: f32 = 0;
    for (p.contour(0)) |q| {
        try testing.expectApproxEqAbs(@as(f32, 5), q.sub(.{ .x = 5, .y = 0 }).len(), 0.01);
        miny = @min(miny, q.y);
    }
    try testing.expectApproxEqAbs(@as(f32, -5), miny, 1e-2);
    // Radii too small are scaled up to reach the end point.
    p.reset();
    p.moveTo(.{ .x = 0, .y = 0 });
    p.arcTo(1, 1, 0, false, false, .{ .x = 10, .y = 0 });
    var maxy: f32 = 0;
    for (p.contour(0)) |q| maxy = @max(maxy, q.y);
    try testing.expectApproxEqAbs(@as(f32, 5), maxy, 1e-2);
}
