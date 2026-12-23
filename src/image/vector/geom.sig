//! vector/geom — points, affine transforms and rectangles.
//!
//! Transforms use SVG's convention: a matrix (a, b, c, d, e, f) maps
//! (x, y) to (a*x + c*y + e, b*x + d*y + f). `m.mul(n)` applies n first,
//! then m (a parent's transform times its child's).

pub const Pt = struct {
    x: f32 = 0,
    y: f32 = 0,

    pub fn add(p: Pt, q: Pt) Pt {
        return .{ .x = p.x + q.x, .y = p.y + q.y };
    }
    pub fn sub(p: Pt, q: Pt) Pt {
        return .{ .x = p.x - q.x, .y = p.y - q.y };
    }
    pub fn scale(p: Pt, s: f32) Pt {
        return .{ .x = p.x * s, .y = p.y * s };
    }
    pub fn dot(p: Pt, q: Pt) f32 {
        return p.x * q.x + p.y * q.y;
    }
    pub fn cross(p: Pt, q: Pt) f32 {
        return p.x * q.y - p.y * q.x;
    }
    pub fn len(p: Pt) f32 {
        return @sqrt(p.x * p.x + p.y * p.y);
    }
    pub fn lerp(p: Pt, q: Pt, t: f32) Pt {
        return .{ .x = p.x + (q.x - p.x) * t, .y = p.y + (q.y - p.y) * t };
    }
    /// The unit vector along p, or (0, 0) for a zero vector.
    pub fn unit(p: Pt) Pt {
        const l = p.len();
        if (l <= 1e-12) return .{};
        return .{ .x = p.x / l, .y = p.y / l };
    }
    /// p turned a quarter: (-y, x).
    pub fn perp(p: Pt) Pt {
        return .{ .x = -p.y, .y = p.x };
    }
};

pub const Mat = struct {
    a: f32 = 1,
    b: f32 = 0,
    c: f32 = 0,
    d: f32 = 1,
    e: f32 = 0,
    f: f32 = 0,

    pub const identity = Mat{};

    pub fn apply(m: Mat, p: Pt) Pt {
        return .{ .x = m.a * p.x + m.c * p.y + m.e, .y = m.b * p.x + m.d * p.y + m.f };
    }
    /// A direction through m (no translation).
    pub fn applyVec(m: Mat, p: Pt) Pt {
        return .{ .x = m.a * p.x + m.c * p.y, .y = m.b * p.x + m.d * p.y };
    }
    /// n first, then m.
    pub fn mul(m: Mat, n: Mat) Mat {
        return .{
            .a = m.a * n.a + m.c * n.b,
            .b = m.b * n.a + m.d * n.b,
            .c = m.a * n.c + m.c * n.d,
            .d = m.b * n.c + m.d * n.d,
            .e = m.a * n.e + m.c * n.f + m.e,
            .f = m.b * n.e + m.d * n.f + m.f,
        };
    }
    pub fn det(m: Mat) f32 {
        return m.a * m.d - m.b * m.c;
    }
    pub fn invert(m: Mat) ?Mat {
        const dt = m.det();
        if (@abs(dt) < 1e-20 or dt != dt) return null;
        const r = 1 / dt;
        return .{
            .a = m.d * r,
            .b = -m.b * r,
            .c = -m.c * r,
            .d = m.a * r,
            .e = (m.c * m.f - m.d * m.e) * r,
            .f = (m.b * m.e - m.a * m.f) * r,
        };
    }
    pub fn translate(x: f32, y: f32) Mat {
        return .{ .e = x, .f = y };
    }
    pub fn scaling(x: f32, y: f32) Mat {
        return .{ .a = x, .d = y };
    }
    /// A rotation by `deg` degrees (clockwise on a y-down screen).
    pub fn rotate(deg: f32) Mat {
        const r = deg * (pi / 180.0);
        const s = @sin(r);
        const co = @cos(r);
        return .{ .a = co, .b = s, .c = -s, .d = co };
    }
    pub fn skewX(deg: f32) Mat {
        return .{ .c = @tan(deg * (pi / 180.0)) };
    }
    pub fn skewY(deg: f32) Mat {
        return .{ .b = @tan(deg * (pi / 180.0)) };
    }
    /// The largest factor by which m stretches a length (the larger
    /// singular value): how finely curves must be traced.
    pub fn maxScale(m: Mat) f32 {
        const p = m.a * m.a + m.b * m.b;
        const q = m.c * m.c + m.d * m.d;
        const r = m.a * m.c + m.b * m.d;
        const h = 0.5 * (p + q);
        const k = @sqrt(@max(0, 0.25 * (p - q) * (p - q) + r * r));
        return @max(@sqrt(h + k), 1e-6);
    }
    /// sqrt(|det|): the factor m scales a stroke width by on average.
    pub fn meanScale(m: Mat) f32 {
        return @sqrt(@abs(m.det()));
    }
};

pub const pi: f32 = 3.14159265358979323846;

/// A floating rectangle as its two corners; empty when x1 <= x0 or y1 <= y0.
pub const Rect = struct {
    x0: f32 = inf,
    y0: f32 = inf,
    x1: f32 = -inf,
    y1: f32 = -inf,

    pub const none = Rect{};

    pub fn xywh(x: f32, y: f32, width: f32, height: f32) Rect {
        return .{ .x0 = x, .y0 = y, .x1 = x + width, .y1 = y + height };
    }
    pub fn empty(r: Rect) bool {
        return !(r.x1 > r.x0 and r.y1 > r.y0);
    }
    /// No points have been added (a degenerate rectangle is not void).
    pub fn isVoid(r: Rect) bool {
        return r.x0 > r.x1 or r.y0 > r.y1;
    }
    pub fn w(r: Rect) f32 {
        return r.x1 - r.x0;
    }
    pub fn h(r: Rect) f32 {
        return r.y1 - r.y0;
    }
    pub fn addPt(r: *Rect, p: Pt) void {
        r.x0 = @min(r.x0, p.x);
        r.y0 = @min(r.y0, p.y);
        r.x1 = @max(r.x1, p.x);
        r.y1 = @max(r.y1, p.y);
    }
    pub fn join(a: Rect, b: Rect) Rect {
        return .{ .x0 = @min(a.x0, b.x0), .y0 = @min(a.y0, b.y0), .x1 = @max(a.x1, b.x1), .y1 = @max(a.y1, b.y1) };
    }
    /// The bounds of r's four corners through m.
    pub fn transform(r: Rect, m: Mat) Rect {
        if (r.isVoid()) return r;
        var o = Rect{};
        o.addPt(m.apply(.{ .x = r.x0, .y = r.y0 }));
        o.addPt(m.apply(.{ .x = r.x1, .y = r.y0 }));
        o.addPt(m.apply(.{ .x = r.x0, .y = r.y1 }));
        o.addPt(m.apply(.{ .x = r.x1, .y = r.y1 }));
        return o;
    }
};

pub const inf = @as(f32, 3.0e38);

/// An integer pixel rectangle [x0, x1) x [y0, y1).
pub const IRect = struct {
    x0: i32 = 0,
    y0: i32 = 0,
    x1: i32 = 0,
    y1: i32 = 0,

    pub fn wh(width: u32, height: u32) IRect {
        return .{ .x1 = @intCast(width), .y1 = @intCast(height) };
    }
    pub fn empty(r: IRect) bool {
        return r.x1 <= r.x0 or r.y1 <= r.y0;
    }
    pub fn meet(a: IRect, b: IRect) IRect {
        return .{ .x0 = @max(a.x0, b.x0), .y0 = @max(a.y0, b.y0), .x1 = @min(a.x1, b.x1), .y1 = @min(a.y1, b.y1) };
    }
    pub fn join(a: IRect, b: IRect) IRect {
        if (a.empty()) return b;
        if (b.empty()) return a;
        return .{ .x0 = @min(a.x0, b.x0), .y0 = @min(a.y0, b.y0), .x1 = @max(a.x1, b.x1), .y1 = @max(a.y1, b.y1) };
    }
    /// The pixels a float rectangle touches.
    pub fn around(r: Rect) IRect {
        if (r.isVoid()) return .{};
        return .{ .x0 = toInt(@floor(r.x0)), .y0 = toInt(@floor(r.y0)), .x1 = toInt(@ceil(r.x1)), .y1 = toInt(@ceil(r.y1)) };
    }
};

/// f32 to i32, saturating (and NaN to 0).
pub fn toInt(v: f32) i32 {
    if (!(v == v)) return 0;
    if (v >= 2.0e9) return 2000000000;
    if (v <= -2.0e9) return -2000000000;
    return @intFromFloat(v);
}

const testing = @import("std").testing;

test "transforms compose child first and invert" {
    const m = Mat.translate(10, 5).mul(Mat.scaling(2, 3));
    const p = m.apply(.{ .x = 1, .y = 1 });
    try testing.expectApproxEqAbs(@as(f32, 12), p.x, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 8), p.y, 1e-6);
    const inv = m.invert().?;
    const q = inv.apply(p);
    try testing.expectApproxEqAbs(@as(f32, 1), q.x, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1), q.y, 1e-6);
    const r = Mat.rotate(90).apply(.{ .x = 1, .y = 0 });
    try testing.expectApproxEqAbs(@as(f32, 0), r.x, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1), r.y, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 3), Mat.scaling(2, 3).maxScale(), 1e-5);
}
