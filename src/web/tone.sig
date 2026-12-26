//! The four blend modes that look at a colour as a whole.
const std = @import("std");
const v = @import("vector");

pub const Tone = enum { hue, saturation, color, luminosity };
const V = @Vector(3, f32);

fn lum(c: V) f32 {
    return @reduce(.Add, c * V{ 0.11, 0.59, 0.3 }); // blue, green, red
}
fn sat(c: V) f32 {
    return @reduce(.Max, c) - @reduce(.Min, c);
}
fn withLum(c0: V, l: f32) V {
    const c = c0 + @as(V, @splat(l - lum(c0)));
    const at: V = @splat(l);
    const lo = @reduce(.Min, c);
    const hi = @reduce(.Max, c);
    if (lo < 0) return at + (c - at) * @as(V, @splat(l / (l - lo)));
    if (hi > 1) return at + (c - at) * @as(V, @splat((1 - l) / (hi - l)));
    return c;
}
fn withSat(c: V, s: f32) V {
    const lo = @reduce(.Min, c);
    const n = sat(c);
    return if (n <= 0) @splat(0) else (c - @as(V, @splat(lo))) * @as(V, @splat(s / n));
}
fn join(b: V, s: V, how: Tone) V {
    return switch (how) {
        .hue => withLum(withSat(s, sat(b)), lum(b)),
        .saturation => withLum(withSat(b, sat(s)), lum(b)),
        .color => withLum(s, lum(b)),
        .luminosity => withLum(b, lum(s)),
    };
}
/// src over dst inside `area`; pixels are premultiplied.
pub fn lay(dst: *v.Canvas, src: *const v.Canvas, opacity: f32, mask: ?*const v.Mask, how: Tone, area: v.IRect) void {
    const r = area.meet(dst.bounds()).meet(src.bounds());
    if (r.empty()) return;
    for (@intCast(r.y0)..@intCast(r.y1)) |y| for (@intCast(r.x0)..@intCast(r.x1)) |x| {
        const from = src.px + y * src.stride + x * 4;
        if (from[3] == 0) continue;
        var k = opacity;
        if (mask) |m| k *= @as(f32, @floatFromInt(m.px[y * m.stride + x])) / 255;
        const to = dst.px + y * dst.stride + x * 4;
        const s = @as(v.Color, @floatFromInt(@as(@Vector(4, u8), from[0..4].*))) * @as(v.Color, @splat(k / 255));
        const d = @as(v.Color, @floatFromInt(@as(@Vector(4, u8), to[0..4].*))) * @as(v.Color, @splat(1.0 / 255.0));
        if (s[3] <= 0) continue;
        const sc = V{ s[0], s[1], s[2] };
        const dc = V{ d[0], d[1], d[2] };
        const both = if (d[3] <= 0) sc else join(dc / @as(V, @splat(d[3])), sc / @as(V, @splat(s[3])), how) * @as(V, @splat(s[3] * d[3])) + sc * @as(V, @splat(1 - d[3])) + dc * @as(V, @splat(1 - s[3]));
        const o = v.Color{ both[0], both[1], both[2], s[3] + d[3] * (1 - s[3]) };
        to[0..4].* = @as(@Vector(4, u8), @intFromFloat(std.math.clamp(o, @as(v.Color, @splat(0)), @as(v.Color, @splat(1))) * @as(v.Color, @splat(255)) + @as(v.Color, @splat(0.5))));
    };
}

test "tones" {
    const t = std.testing;
    const red = V{ 0, 0, 1 };
    const grey: V = @splat(0.5);
    try t.expectApproxEqAbs(@as(f32, 0.5), lum(join(grey, red, .color)), 1e-3);
    try t.expectEqual(@as(V, @splat(0.5)), join(grey, red, .hue));
    try t.expectApproxEqAbs(lum(red), lum(join(grey, red, .luminosity)), 1e-3);
}
