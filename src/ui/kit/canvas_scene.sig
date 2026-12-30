//! Things in space for the canvas: a scene is a camera and a list of beams,
//! each a bar from one point to another with a height and a depth. Boxes,
//! lines, rings and curves are all made of beams. The two back ends share
//! what is written here (where a face lies, how light it is, which of them
//! are seen), so that they show the same picture.
//!
//! Units are the scene's own; x to the right, y up, z to the viewer when the
//! camera looks straight ahead. Nothing allocates.
const std = @import("std");

pub const Vec3 = [3]f32;
pub const Vec4 = [4]f32;

pub const Beam = struct {
    a: Vec3,
    b: Vec3,
    /// Across the beam: up, and towards the viewer.
    high: f32,
    deep: f32,
    color: Vec3,
    /// How far its light reaches around it; 0: it does not shine. A beam
    /// that shines is equally light on all sides.
    glow: f32 = 0,

    /// A box around `at`.
    pub fn box(at: Vec3, size: Vec3, color: Vec3) Beam {
        return .{ .a = .{ at[0] - size[0] / 2, at[1], at[2] }, .b = .{ at[0] + size[0] / 2, at[1], at[2] }, .high = size[1], .deep = size[2], .color = color };
    }
};

pub const Camera = struct {
    /// What it turns round, and from how far.
    at: Vec3 = .{ 0, 0, 0 },
    distance: f32 = 40,
    /// Radians: to the right, and from above.
    yaw: f32 = 0,
    pitch: f32 = 0,

    pub const near = 0.5;
    pub const far = 1200;
    const lens = 2.6; // 1 / tan(half the angle from top to bottom)

    pub fn forward(c: *const Camera) Vec3 {
        const k = @cos(c.pitch);
        return .{ @sin(c.yaw) * k, -@sin(c.pitch), -@cos(c.yaw) * k };
    }
    pub fn right(c: *const Camera) Vec3 {
        return .{ @cos(c.yaw), 0, @sin(c.yaw) };
    }
    pub fn eye(c: *const Camera) Vec3 {
        const f = c.forward();
        return .{ c.at[0] - f[0] * c.distance, c.at[1] - f[1] * c.distance, c.at[2] - f[2] * c.distance };
    }
    pub fn view(c: *const Camera, w: f32, h: f32) View {
        const f = c.forward();
        const r = c.right();
        const u = cross(r, f);
        const e = c.eye();
        const wide = lens * h / @max(w, 1);
        const z = @as(f32, far + near) / (near - far);
        const move = @as(f32, 2 * far * near) / (near - far);
        const ahead = dot(f, e);
        return .{ .eye = e, .m = .{
            .{ r[0] * wide, r[1] * wide, r[2] * wide, -dot(r, e) * wide },
            .{ u[0] * lens, u[1] * lens, u[2] * lens, -dot(u, e) * lens },
            .{ -f[0] * z, -f[1] * z, -f[2] * z, ahead * z + move },
            .{ f[0], f[1], f[2], -ahead },
        } };
    }
};

/// A camera for a window of one size: rows of the matrix to clip space.
pub const View = struct {
    m: [4]Vec4,
    eye: Vec3,

    pub fn clip(v: *const View, p: Vec3) Vec4 {
        var out: Vec4 = undefined;
        for (&out, v.m) |*o, r| o.* = r[0] * p[0] + r[1] * p[1] + r[2] * p[2] + r[3];
        return out;
    }
    /// Where a point shows, from 0 to 1 across and down, and how far off it
    /// is. Null: behind the camera.
    pub fn place(v: *const View, p: Vec3) ?Vec3 {
        const c = v.clip(p);
        if (c[3] < Camera.near) return null;
        return .{ (c[0] / c[3] + 1) / 2, (1 - c[1] / c[3]) / 2, c[3] };
    }
};

pub const Scene = struct {
    view: View,
    ground: Vec3,
    /// How fast things far away fade into the ground.
    fog: f32,
    first: u32,
    count: u32,
};

pub fn dot(a: Vec3, b: Vec3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}
pub fn cross(a: Vec3, b: Vec3) Vec3 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}
fn unit(a: Vec3) Vec3 {
    const k = 1 / @max(@sqrt(dot(a, a)), 1e-6);
    return .{ a[0] * k, a[1] * k, a[2] * k };
}
fn plus(a: Vec3, b: Vec3, k: f32) Vec3 {
    return .{ a[0] + b[0] * k, a[1] + b[1] * k, a[2] + b[2] * k };
}

/// One side of a beam: its corners in clip space, in order, with their colours.
pub const Face = struct { p: [4]Vec4, c: [4]Vec3 };

/// The sides that are seen, three at most.
pub fn faces(s: *const Scene, b: *const Beam, out: *[3]Face) usize {
    const along: Vec3 = .{ b.b[0] - b.a[0], b.b[1] - b.a[1], b.b[2] - b.a[2] };
    const x = unit(along);
    const z = unit(cross(x, if (@abs(x[1]) > 0.9) .{ 1, 0, 0 } else .{ 0, 1, 0 }));
    const y = cross(z, x);
    const e = s.view.eye;
    const mid = plus(b.a, along, 0.5);
    const to: Vec3 = .{ e[0] - mid[0], e[1] - mid[1], e[2] - mid[2] };
    const half = Vec3{ @sqrt(dot(along, along)) / 2, b.high / 2, b.deep / 2 };
    const axes = [3]Vec3{ x, y, z };
    // The light of the ends, of top and bottom, and of front and back.
    const lights = [3][2]f32{ .{ 0.8, 1 }, .{ 0.55, 1.12 }, .{ 0.7, 0.9 } };
    var known: [8]bool = @splat(false);
    var points: [8]Vec4 = undefined;
    var dims: [8]f32 = undefined;
    var n: usize = 0;
    for (0..3) |i| {
        const d = dot(to, axes[i]);
        // (from inside its slab a side shows its edge only)
        if (@abs(d) <= half[i]) continue;
        const up = d > 0;
        const j = (i + 1) % 3;
        const k = (i + 2) % 3;
        const light: f32 = if (b.glow > 0) 1 else lights[i][@intFromBool(up)];
        const f = &out[n];
        n += 1;
        for ([4][2]bool{ .{ false, false }, .{ true, false }, .{ true, true }, .{ false, true } }, 0..) |q, at| {
            var signs: [3]bool = undefined;
            signs[i] = up;
            signs[j] = q[0];
            signs[k] = q[1];
            const id = @as(usize, @intFromBool(signs[0])) | (@as(usize, @intFromBool(signs[1])) << 1) | (@as(usize, @intFromBool(signs[2])) << 2);
            if (!known[id]) {
                known[id] = true;
                var p = mid;
                for (axes, half, signs) |axis, h, sign| p = plus(p, axis, if (sign) h else -h);
                points[id] = s.view.clip(p);
                dims[id] = @exp(-@max(points[id][3], 0) * s.fog);
            }
            f.p[at] = points[id];
            for (&f.c[at], b.color, s.ground) |*o, c, g| o.* = g + (@min(c * light, 1) - g) * dims[id];
        }
    }
    return n;
}

/// The light round a beam on the picture: a strip whose middle line runs
/// from (0, 0) to (`long`, 0) in pixels and that reaches `reach` around it.
/// At the distance d from the line there is (1 - d / reach) squared of `c`,
/// added to what is there; things in front of the beam hide it.
pub const Halo = struct {
    /// Corners in clip space with w = 1.
    p: [4]Vec4,
    /// The same corners along and across the strip.
    at: [4][2]f32,
    long: f32,
    reach: f32,
    c: Vec3,
};

pub fn halo(s: *const Scene, b: *const Beam, w: f32, h: f32) ?Halo {
    if (b.glow <= 0) return null;
    const a = s.view.clip(b.a);
    const z = s.view.clip(b.b);
    if (a[3] < Camera.near or z[3] < Camera.near) return null;
    const far = (a[3] + z[3]) / 2;
    const reach = @min((b.glow + @max(b.high, b.deep) / 2) * s.view.m[1][1] / @sqrt(1 - @min(s.view.m[3][1] * s.view.m[3][1], 0.98)) * h / 2 / far, h / 2);
    if (reach < 0.75) return null;
    const p = [2]f32{ a[0] / a[3] * w / 2, a[1] / a[3] * h / 2 };
    const q = [2]f32{ z[0] / z[3] * w / 2, z[1] / z[3] * h / 2 };
    var d = [2]f32{ q[0] - p[0], q[1] - p[1] };
    const long = @sqrt(d[0] * d[0] + d[1] * d[1]);
    d = if (long > 1e-3) .{ d[0] / long, d[1] / long } else .{ 1, 0 };
    var out: Halo = .{ .p = undefined, .at = .{ .{ -reach, -reach }, .{ long + reach, -reach }, .{ long + reach, reach }, .{ -reach, reach } }, .long = long, .reach = reach, .c = undefined };
    for (&out.p, out.at, 0..) |*o, at, i| {
        const end = i == 1 or i == 2;
        o.* = .{ (p[0] + d[0] * at[0] - d[1] * at[1]) * 2 / w, (p[1] + d[1] * at[0] + d[0] * at[1]) * 2 / h, if (end) z[2] / z[3] else a[2] / a[3], 1 };
    }
    const k = 0.45 * @exp(-far * s.fog);
    for (&out.c, b.color) |*o, c| o.* = @min(c, 1) * k;
    return out;
}

const t = std.testing;
test "what the camera looks at is in the middle; what is behind it is nowhere" {
    const c: Camera = .{ .at = .{ 3, 4, 5 }, .distance = 20, .yaw = 0.7, .pitch = 0.3 };
    const v = c.view(300, 200);
    const mid = v.place(c.at).?;
    try t.expectApproxEqAbs(0.5, mid[0], 1e-4);
    try t.expectApproxEqAbs(0.5, mid[1], 1e-4);
    try t.expectApproxEqAbs(20, mid[2], 1e-3);
    const r = c.right();
    try t.expect(v.place(plus(c.at, r, 2)).?[0] > 0.55);
    try t.expect(v.place(plus(c.at, .{ 0, 1, 0 }, 2)).?[1] < 0.45);
    try t.expect(v.place(plus(c.at, c.forward(), -30)) == null);
}

test "only the sides that are seen, and light fades with distance" {
    const c: Camera = .{ .distance = 10, .yaw = 0.5, .pitch = 0.5 };
    var s: Scene = .{ .view = c.view(100, 100), .ground = .{ 0, 0, 0 }, .fog = 0, .first = 0, .count = 0 };
    var out: [3]Face = undefined;
    const b = Beam.box(.{ 0, 0, 0 }, .{ 2, 2, 2 }, .{ 0.5, 0.5, 0.5 });
    try t.expectEqual(3, faces(&s, &b, &out));
    const front: Camera = .{ .distance = 10 };
    s.view = front.view(100, 100);
    try t.expectEqual(1, faces(&s, &b, &out));
    const bright = out[0].c[0][0];
    s.fog = 0.1;
    _ = faces(&s, &b, &out);
    try t.expect(out[0].c[0][0] < bright and out[0].c[0][0] > 0);
    try t.expect(halo(&s, &b, 100, 100) == null);
    var lit = b;
    lit.glow = 1;
    try t.expect(halo(&s, &lit, 100, 100).?.reach > 5);
}
