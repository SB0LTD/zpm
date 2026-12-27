//! Turning in space: matrices of 4 by 4, and what becomes of a flat picture
//! that is turned and seen by an eye.
const std = @import("std");
const v = @import("vector");
const Pt = v.Pt;
const Mat = v.Mat;

/// Columns one after another, as matrix3d() has them.
pub const Space = struct {
    m: [16]f32 = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 },

    /// First b, then a.
    pub fn mul(a: Space, b: Space) Space {
        var r: Space = undefined;
        for (0..4) |c| for (0..4) |l| {
            var s: f32 = 0;
            for (0..4) |k| s += a.m[k * 4 + l] * b.m[c * 4 + k];
            r.m[c * 4 + l] = s;
        };
        return r;
    }
    pub fn of(m: Mat) Space {
        return .{ .m = .{ m.a, m.b, 0, 0, m.c, m.d, 0, 0, 0, 0, 1, 0, m.e, m.f, 0, 1 } };
    }
    pub fn translate(x: f32, y: f32, z: f32) Space {
        return .{ .m = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, x, y, z, 1 } };
    }
    pub fn scaling(x: f32, y: f32, z: f32) Space {
        return .{ .m = .{ x, 0, 0, 0, 0, y, 0, 0, 0, 0, z, 0, 0, 0, 0, 1 } };
    }
    /// About an axis, by degrees.
    pub fn rotate(x0: f32, y0: f32, z0: f32, deg: f32) Space {
        const n = @sqrt(x0 * x0 + y0 * y0 + z0 * z0);
        if (n < 1e-9) return .{};
        const x = x0 / n;
        const y = y0 / n;
        const z = z0 / n;
        const a = @mod(deg, 360) * std.math.pi / 180;
        const s = if (@mod(deg, 180) == 0) 0 else @sin(a);
        const c = if (@mod(deg, 360) == 90 or @mod(deg, 360) == 270) 0 else @cos(a);
        const t = 1 - c;
        return .{ .m = .{ t * x * x + c, t * x * y + s * z, t * x * z - s * y, 0, t * x * y - s * z, t * y * y + c, t * y * z + s * x, 0, t * x * z + s * y, t * y * z - s * x, t * z * z + c, 0, 0, 0, 0, 1 } };
    }
    /// An eye at a distance; 0: none.
    pub fn eye(d: f32) Space {
        var r = Space{};
        if (d > 0) r.m[11] = -1 / @max(d, 1);
        return r;
    }
    /// About a point instead of 0.
    pub fn about(a: Space, x: f32, y: f32, z: f32) Space {
        return translate(x, y, z).mul(a).mul(translate(-x, -y, -z));
    }
    /// How near the eye a point of the plane comes.
    pub fn depth(a: Space, x: f32, y: f32) f32 {
        const w = a.m[3] * x + a.m[7] * y + a.m[15];
        return (a.m[2] * x + a.m[6] * y + a.m[14]) / if (@abs(w) < 1e-6) 1e-6 else w;
    }
    /// What the plane looks like.
    pub fn flat(a: Space) Plane {
        const m = &a.m;
        return .{ .m = .{ m[0], m[4], m[12], m[1], m[5], m[13], m[3], m[7], m[15] } };
    }
};

/// A plane seen from somewhere: 3 by 3, line by line.
pub const Plane = struct {
    m: [9]f32 = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1 },

    pub fn of(m: Mat) Plane {
        return .{ .m = .{ m.a, m.c, m.e, m.b, m.d, m.f, 0, 0, 1 } };
    }
    /// First b, then a.
    pub fn mul(a: Plane, b: Plane) Plane {
        var r: Plane = undefined;
        for (0..3) |l| for (0..3) |c| {
            r.m[l * 3 + c] = a.m[l * 3] * b.m[c] + a.m[l * 3 + 1] * b.m[3 + c] + a.m[l * 3 + 2] * b.m[6 + c];
        };
        return r;
    }
    /// As a matrix when there is no perspective in it.
    pub fn plain(a: Plane) ?Mat {
        const m = &a.m;
        if (@abs(m[6]) > 1e-7 or @abs(m[7]) > 1e-7 or @abs(m[8]) < 1e-6) return null;
        const k = 1 / m[8];
        return .{ .a = m[0] * k, .c = m[1] * k, .e = m[2] * k, .b = m[3] * k, .d = m[4] * k, .f = m[5] * k };
    }
    pub fn apply(a: Plane, p: Pt) ?Pt {
        const m = &a.m;
        const w = m[6] * p.x + m[7] * p.y + m[8];
        if (w < 1e-4) return null;
        return .{ .x = (m[0] * p.x + m[1] * p.y + m[2]) / w, .y = (m[3] * p.x + m[4] * p.y + m[5]) / w };
    }
    /// What it does close to a point.
    pub fn near(a: Plane, p: Pt) Mat {
        if (a.plain()) |q| return q;
        const m = &a.m;
        const w = @max(1e-4, m[6] * p.x + m[7] * p.y + m[8]);
        const x = (m[0] * p.x + m[1] * p.y + m[2]) / w;
        const y = (m[3] * p.x + m[4] * p.y + m[5]) / w;
        var r = Mat{ .a = (m[0] - x * m[6]) / w, .c = (m[1] - x * m[7]) / w, .b = (m[3] - y * m[6]) / w, .d = (m[4] - y * m[7]) / w };
        r.e = x - r.a * p.x - r.c * p.y;
        r.f = y - r.b * p.x - r.d * p.y;
        return r;
    }
    pub fn det(a: Plane) f32 {
        const m = &a.m;
        return m[0] * (m[4] * m[8] - m[5] * m[7]) - m[1] * (m[3] * m[8] - m[5] * m[6]) + m[2] * (m[3] * m[7] - m[4] * m[6]);
    }
    pub fn invert(a: Plane) ?Plane {
        const d = a.det();
        if (!(@abs(d) > 1e-12)) return null;
        const m = &a.m;
        const k = 1 / d;
        return .{ .m = .{ (m[4] * m[8] - m[5] * m[7]) * k, (m[2] * m[7] - m[1] * m[8]) * k, (m[1] * m[5] - m[2] * m[4]) * k, (m[5] * m[6] - m[3] * m[8]) * k, (m[0] * m[8] - m[2] * m[6]) * k, (m[2] * m[3] - m[0] * m[5]) * k, (m[3] * m[7] - m[4] * m[6]) * k, (m[1] * m[6] - m[0] * m[7]) * k, (m[0] * m[4] - m[1] * m[3]) * k } };
    }
    /// Whether its back is seen. The base keeps its side, so a mirror in
    /// the plane counts too, as it does for browsers.
    pub fn back(a: Plane, p: Pt) bool {
        const m = &a.m;
        const w = m[6] * p.x + m[7] * p.y + m[8];
        return (if (w < 0) -a.det() else a.det()) < 0;
    }
    /// The box around what a rectangle becomes; null: part of it lies
    /// behind the eye.
    pub fn around(a: Plane, r: v.Rect) ?v.Rect {
        var o = v.Rect.none;
        for ([_]Pt{ .{ .x = r.x0, .y = r.y0 }, .{ .x = r.x1, .y = r.y0 }, .{ .x = r.x1, .y = r.y1 }, .{ .x = r.x0, .y = r.y1 } }) |c| o.addPt(a.apply(c) orelse return null);
        return o;
    }
};

test "space" {
    const t = std.testing;
    // Half a turn about the y axis shows the back, mirrored.
    const h = Space.rotate(0, 1, 0, 180).about(50, 50, 0).flat();
    try t.expect(h.back(.{ .x = 50, .y = 50 }));
    const a = h.apply(.{ .x = 10, .y = 20 }).?;
    try t.expectApproxEqAbs(@as(f32, 90), a.x, 1e-3);
    try t.expectApproxEqAbs(@as(f32, 20), a.y, 1e-3);
    // Twice as near to an eye is twice as large.
    const e = Space.eye(100).mul(Space.translate(0, 0, 50)).flat();
    try t.expectApproxEqAbs(@as(f32, 20), e.apply(.{ .x = 10, .y = 0 }).?.x, 1e-3);
    const k = Space.eye(300).mul(Space.rotate(1, 1, 0, 40)).flat();
    const p = Pt{ .x = 30, .y = -12 };
    const q = k.invert().?.apply(k.apply(p).?).?;
    try t.expectApproxEqAbs(p.x, q.x, 1e-2);
    try t.expectApproxEqAbs(p.y, q.y, 1e-2);
    const n = k.near(p).apply(p);
    try t.expectApproxEqAbs(k.apply(p).?.x, n.x, 1e-3);
}
