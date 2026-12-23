//! vector/paint — paints, blending and masks over premultiplied BGRA8.
//!
//! A `Canvas` is the caller's pixels: 8-bit B, G, R, A per pixel,
//! premultiplied, rows `stride` bytes apart. A `Painter` is the raster's
//! sink: each covered pixel gets the paint (a solid colour, a linear or
//! radial gradient through a 256-entry ramp with pad/reflect/repeat, or an
//! image sampled bilinearly), times coverage, opacity and an optional A8
//! mask, blended in by a blend mode (source-over, destination-out, plus,
//! and the separable modes of Compositing and Blending Level 1). Colours
//! are float vectors in B, G, R, A order, premultiplied, 0..1.

const geom = @import("geom.sig");
const Mat = geom.Mat;
const Pt = geom.Pt;
const IRect = geom.IRect;

pub const Color = @Vector(4, f32);

/// A straight (unpremultiplied) RGBA colour, 0..1, as a premultiplied Color.
pub fn rgba(r: f32, g: f32, b: f32, a: f32) Color {
    return .{ b * a, g * a, r * a, a };
}

pub const transparent: Color = .{ 0, 0, 0, 0 };

pub const Canvas = struct {
    px: [*]u8,
    w: u32,
    h: u32,
    stride: usize,
    /// The pixels painted so far (for compositing only what changed).
    dirty: IRect = .{},

    pub fn init(px: []u8, w: u32, h: u32, stride: usize) Canvas {
        return .{ .px = px.ptr, .w = w, .h = h, .stride = stride };
    }
    pub fn bounds(c: *const Canvas) IRect {
        return IRect.wh(c.w, c.h);
    }
    pub fn clear(c: *Canvas) void {
        var y: usize = 0;
        while (y < c.h) : (y += 1) @memset(c.px[y * c.stride ..][0 .. c.w * 4], 0);
        c.dirty = .{};
    }
    pub fn at(c: *const Canvas, x: usize, y: usize) Color {
        return load(c.px + y * c.stride + x * 4);
    }
};

/// 8-bit coverage, one byte a pixel, rows `stride` bytes apart.
pub const Mask = struct {
    px: [*]u8,
    w: u32,
    h: u32,
    stride: usize,

    pub fn init(px: []u8, w: u32, h: u32) Mask {
        return .{ .px = px.ptr, .w = w, .h = h, .stride = w };
    }
    pub fn clear(m: *Mask, v: u8) void {
        @memset(m.px[0 .. m.stride * m.h], v);
    }
    /// m = m * o (pixelwise): one clip inside another.
    pub fn intersect(m: *Mask, o: *const Mask) void {
        var y: usize = 0;
        while (y < m.h) : (y += 1) {
            const a = m.px[y * m.stride ..][0..m.w];
            const b = o.px[y * o.stride ..][0..m.w];
            for (a, b) |*p, q| p.* = mul8(p.*, q);
        }
    }
};

inline fn mul8(a: u8, b: u8) u8 {
    const t: u32 = @as(u32, a) * b + 128;
    return @intCast((t + (t >> 8)) >> 8);
}

pub const Spread = enum { pad, reflect, repeat };

pub const Stop = struct {
    offset: f32,
    /// Straight RGBA, 0..1.
    r: f32,
    g: f32,
    b: f32,
    a: f32,
};

pub const Gradient = struct {
    kind: enum { linear, radial } = .linear,
    spread: Spread = .pad,
    /// Pixel space to the gradient's own space.
    inv: Mat = .{},
    // linear: t = (q - p0) . dv
    p0: Pt = .{},
    dv: Pt = .{},
    // radial: the circle (f, fr) at t = 0 grows to (c, r) at t = 1
    f: Pt = .{},
    fr: f32 = 0,
    cd: Pt = .{},
    dr: f32 = 0,
    qa: f32 = 0,
    lut: [256]Color = undefined,

    /// A linear gradient from p0 to p1 (gradient space), drawn through
    /// `to_px` (gradient space to pixels). Null when it cannot be drawn
    /// (the caller paints the last stop's colour, as SVG says).
    pub fn linear(g: *Gradient, p0: Pt, p1: Pt, to_px: Mat) bool {
        const d = p1.sub(p0);
        const dd = d.dot(d);
        g.inv = to_px.invert() orelse return false;
        if (!(dd > 1e-20)) return false;
        g.kind = .linear;
        g.p0 = p0;
        g.dv = d.scale(1 / dd);
        return true;
    }

    /// A radial gradient: centre c, radius r, focal point f with focal
    /// radius fr. A focal point outside the end circle is moved just inside
    /// it (SVG 1.1).
    pub fn radial(g: *Gradient, c: Pt, r: f32, f_in: Pt, fr: f32, to_px: Mat) bool {
        g.inv = to_px.invert() orelse return false;
        if (!(r > 0)) return false;
        var f = f_in;
        const fd = f.sub(c);
        const fl = fd.len();
        if (fl > r * 0.999) f = c.add(fd.scale(r * 0.999 / fl));
        g.kind = .radial;
        g.f = f;
        g.fr = @max(0, @min(fr, r));
        g.cd = c.sub(f);
        g.dr = r - g.fr;
        g.qa = g.cd.dot(g.cd) - g.dr * g.dr;
        return true;
    }

    /// The ramp: stops interpolated in straight sRGB, then premultiplied.
    pub fn setStops(g: *Gradient, stops: []const Stop, opacity: f32) void {
        var i: usize = 0;
        var k: usize = 0;
        while (i < 256) : (i += 1) {
            const t = @as(f32, @floatFromInt(i)) / 255.0;
            while (k + 1 < stops.len and stops[k + 1].offset < t) k += 1;
            var s: Stop = undefined;
            if (stops.len == 0) {
                s = .{ .offset = 0, .r = 0, .g = 0, .b = 0, .a = 0 };
            } else if (t <= stops[0].offset) {
                s = stops[0];
            } else if (k + 1 >= stops.len) {
                s = stops[stops.len - 1];
            } else {
                const a = stops[k];
                const b = stops[k + 1];
                const span = b.offset - a.offset;
                const u = if (span > 1e-9) (t - a.offset) / span else 1;
                s = .{
                    .offset = t,
                    .r = a.r + (b.r - a.r) * u,
                    .g = a.g + (b.g - a.g) * u,
                    .b = a.b + (b.b - a.b) * u,
                    .a = a.a + (b.a - a.a) * u,
                };
            }
            g.lut[i] = rgba(s.r, s.g, s.b, s.a * opacity);
        }
    }

    /// The colour at pixel centre (x, y).
    inline fn at(g: *const Gradient, x: f32, y: f32) Color {
        const q = g.inv.apply(.{ .x = x, .y = y });
        var t: f32 = undefined;
        if (g.kind == .linear) {
            t = q.sub(g.p0).dot(g.dv);
        } else {
            const pd = q.sub(g.f);
            const b = pd.dot(g.cd) + g.fr * g.dr;
            const c = pd.dot(pd) - g.fr * g.fr;
            if (@abs(g.qa) < 1e-9) {
                if (@abs(b) < 1e-12) return transparent;
                t = c / (2 * b);
            } else {
                const disc = b * b - g.qa * c;
                if (disc < 0) return transparent;
                const sq = @sqrt(disc);
                t = (b + sq) / g.qa;
                if (g.fr + t * g.dr < 0) {
                    t = (b - sq) / g.qa;
                    if (g.fr + t * g.dr < 0) return transparent;
                }
            }
        }
        switch (g.spread) {
            .pad => t = @min(@max(t, 0), 1),
            .repeat => t = t - @floor(t),
            .reflect => {
                t = @abs(t);
                t = t - 2 * @floor(t * 0.5);
                if (t > 1) t = 2 - t;
            },
        }
        if (!(t == t)) t = 0;
        return g.lut[@intFromFloat(t * 255 + 0.5)];
    }
};

/// An RGBA8 image (straight alpha unless `premultiplied`) and where it
/// lies: `inv` maps pixels of the canvas to pixels of the image.
pub const Image = struct {
    px: []const u8,
    w: u32,
    h: u32,
    stride: usize,
    premultiplied: bool = false,
    inv: Mat = .{},
    /// Nearest neighbour instead of bilinear (image-rendering: pixelated).
    nearest: bool = false,

    fn texel(im: *const Image, x: i32, y: i32) Color {
        const cx: usize = @intCast(@min(@max(x, 0), @as(i32, @intCast(im.w)) - 1));
        const cy: usize = @intCast(@min(@max(y, 0), @as(i32, @intCast(im.h)) - 1));
        const p = im.px[cy * im.stride + cx * 4 ..][0..4];
        const r: f32 = @as(f32, @floatFromInt(p[0])) / 255.0;
        const g: f32 = @as(f32, @floatFromInt(p[1])) / 255.0;
        const b: f32 = @as(f32, @floatFromInt(p[2])) / 255.0;
        const a: f32 = @as(f32, @floatFromInt(p[3])) / 255.0;
        if (im.premultiplied) return .{ b, g, r, a };
        return .{ b * a, g * a, r * a, a };
    }

    inline fn at(im: *const Image, x: f32, y: f32) Color {
        const q = im.inv.apply(.{ .x = x, .y = y });
        if (im.nearest) return im.texel(geom.toInt(@floor(q.x)), geom.toInt(@floor(q.y)));
        const fx = q.x - 0.5;
        const fy = q.y - 0.5;
        const x0 = @floor(fx);
        const y0 = @floor(fy);
        const tx = fx - x0;
        const ty = fy - y0;
        const ix = geom.toInt(x0);
        const iy = geom.toInt(y0);
        const c00 = im.texel(ix, iy);
        const c10 = im.texel(ix + 1, iy);
        const c01 = im.texel(ix, iy + 1);
        const c11 = im.texel(ix + 1, iy + 1);
        const top = c00 + (c10 - c00) * @as(Color, @splat(tx));
        const bot = c01 + (c11 - c01) * @as(Color, @splat(tx));
        return top + (bot - top) * @as(Color, @splat(ty));
    }
};

pub const Paint = union(enum) {
    solid: Color,
    gradient: *const Gradient,
    image: *const Image,
};

pub const Blend = enum {
    normal,
    multiply,
    screen,
    overlay,
    darken,
    lighten,
    color_dodge,
    color_burn,
    hard_light,
    soft_light,
    difference,
    exclusion,
    /// Erase by the source's alpha (destination-out).
    dst_out,
    /// Add (plus-lighter).
    plus,
};

inline fn load(p: [*]const u8) Color {
    const v: @Vector(4, u8) = p[0..4].*;
    return @as(Color, @floatFromInt(v)) * @as(Color, @splat(1.0 / 255.0));
}

inline fn store(p: [*]u8, c: Color) void {
    const lo: Color = @splat(0);
    const hi: Color = @splat(255);
    const v = @min(@max(c * hi + @as(Color, @splat(0.5)), lo), hi);
    const b: @Vector(4, u8) = @intFromFloat(v);
    p[0..4].* = b;
}

/// d under s by mode (both premultiplied).
pub inline fn blend(d: Color, s: Color, mode: Blend) Color {
    const sa = s[3];
    const da = d[3];
    switch (mode) {
        .normal => return s + d * @as(Color, @splat(1 - sa)),
        .dst_out => return d * @as(Color, @splat(1 - sa)),
        .plus => return @min(s + d, @as(Color, @splat(1))),
        else => {},
    }
    const one: Color = @splat(1);
    const vsa: Color = @splat(sa);
    const vda: Color = @splat(da);
    const base = s * (one - vda) + d * (one - vsa);
    var mix: Color = undefined;
    switch (mode) {
        .multiply => mix = s * d,
        .screen => mix = s * vda + d * vsa - s * d,
        .darken => mix = @min(s * vda, d * vsa),
        .lighten => mix = @max(s * vda, d * vsa),
        .difference => mix = @abs(s * vda - d * vsa),
        .exclusion => mix = s * vda + d * vsa - @as(Color, @splat(2)) * s * d,
        else => {
            inline for (0..3) |i| mix[i] = sa * da * sepMix(mode, if (sa > 0) s[i] / sa else 0, if (da > 0) d[i] / da else 0);
            mix[3] = 0;
        },
    }
    var o = base + mix;
    o[3] = sa + da - sa * da;
    return o;
}

/// B(cs, cd) for the separable modes not written premultiplied above.
fn sepMix(mode: Blend, cs: f32, cd: f32) f32 {
    return switch (mode) {
        .hard_light => hardLight(cs, cd),
        .overlay => hardLight(cd, cs),
        .color_dodge => if (cd == 0) 0 else if (cs >= 1) 1 else @min(1, cd / (1 - cs)),
        .color_burn => if (cd >= 1) 1 else if (cs <= 0) 0 else 1 - @min(1, (1 - cd) / cs),
        .soft_light => blk: {
            if (cs <= 0.5) break :blk cd - (1 - 2 * cs) * cd * (1 - cd);
            const dd = if (cd <= 0.25) ((16 * cd - 12) * cd + 4) * cd else @sqrt(cd);
            break :blk cd + (2 * cs - 1) * (dd - cd);
        },
        else => cs,
    };
}

fn hardLight(cs: f32, cd: f32) f32 {
    if (cs <= 0.5) return cd * 2 * cs;
    const t = 2 * cs - 1;
    return cd + t - cd * t;
}

/// The raster's sink that paints: see the module comment.
pub const Painter = struct {
    canvas: *Canvas,
    paint: Paint,
    opacity: f32 = 1,
    mask: ?*const Mask = null,
    mode: Blend = .normal,

    pub fn span(p: *Painter, y: i32, x0: i32, cov: []const f32) void {
        const c = p.canvas;
        if (y < 0 or y >= c.h) return;
        var lo: i32 = @max(x0, 0);
        const hi: i32 = @min(x0 + @as(i32, @intCast(cov.len)), @as(i32, @intCast(c.w)));
        if (lo >= hi) return;
        c.dirty = c.dirty.join(.{ .x0 = lo, .y0 = y, .x1 = hi, .y1 = y + 1 });
        const uy: usize = @intCast(y);
        const row = c.px + uy * c.stride;
        const mrow: ?[*]const u8 = if (p.mask) |m| m.px + uy * m.stride else null;
        const fy = @as(f32, @floatFromInt(y)) + 0.5;
        const solid = p.paint == .solid;
        const sc: Color = if (solid) p.paint.solid else transparent;
        const opaque_fast = solid and sc[3] >= 1 and p.mode == .normal and p.opacity >= 1;
        while (lo < hi) : (lo += 1) {
            const x: usize = @intCast(lo);
            var a = cov[@intCast(lo - x0)] * p.opacity;
            if (mrow) |mr| a *= @as(f32, @floatFromInt(mr[x])) * (1.0 / 255.0);
            if (a <= 0) continue;
            const px = row + x * 4;
            if (opaque_fast and a >= 0.999) {
                store(px, sc);
                continue;
            }
            const s: Color = switch (p.paint) {
                .solid => sc,
                .gradient => |g| g.at(@as(f32, @floatFromInt(lo)) + 0.5, fy),
                .image => |im| im.at(@as(f32, @floatFromInt(lo)) + 0.5, fy),
            };
            store(px, blend(load(px), s * @as(Color, @splat(a)), p.mode));
        }
    }
};

/// The raster's sink that adds coverage to a mask (a union: m + c - m*c).
pub const MaskWriter = struct {
    mask: *Mask,

    pub fn span(w: *MaskWriter, y: i32, x0: i32, cov: []const f32) void {
        const m = w.mask;
        if (y < 0 or y >= m.h) return;
        const row = m.px + @as(usize, @intCast(y)) * m.stride;
        var x = @max(x0, 0);
        const hi = @min(x0 + @as(i32, @intCast(cov.len)), @as(i32, @intCast(m.w)));
        while (x < hi) : (x += 1) {
            const c = cov[@intCast(x - x0)];
            const ux: usize = @intCast(x);
            const old: f32 = @as(f32, @floatFromInt(row[ux])) * (1.0 / 255.0);
            const v = c + old - c * old;
            row[ux] = @intFromFloat(@min(v, 1) * 255 + 0.5);
        }
    }
};

/// src over dst inside `area`, times opacity and an optional mask, by mode.
pub fn composite(dst: *Canvas, src: *const Canvas, opacity: f32, mask: ?*const Mask, mode: Blend, area: IRect) void {
    const r = area.meet(dst.bounds()).meet(src.bounds());
    if (r.empty()) return;
    dst.dirty = dst.dirty.join(r);
    var y: usize = @intCast(r.y0);
    while (y < r.y1) : (y += 1) {
        const drow = dst.px + y * dst.stride;
        const srow = src.px + y * src.stride;
        const mrow: ?[*]const u8 = if (mask) |m| m.px + y * m.stride else null;
        var x: usize = @intCast(r.x0);
        while (x < r.x1) : (x += 1) {
            if (srow[x * 4 + 3] == 0 and mode != .plus) continue;
            var a = opacity;
            if (mrow) |mr| a *= @as(f32, @floatFromInt(mr[x])) * (1.0 / 255.0);
            if (a <= 0) continue;
            const s = load(srow + x * 4) * @as(Color, @splat(a));
            store(drow + x * 4, blend(load(drow + x * 4), s, mode));
        }
    }
}

/// A luminance mask from premultiplied pixels (sRGB coefficients on the
/// premultiplied values: luminance times alpha), inside `area`; zero
/// elsewhere.
pub fn luminance(src: *const Canvas, out: *Mask, area: IRect) void {
    out.clear(0);
    const r = area.meet(src.bounds());
    if (r.empty()) return;
    var y: usize = @intCast(r.y0);
    while (y < r.y1) : (y += 1) {
        const srow = src.px + y * src.stride;
        const orow = out.px + y * out.stride;
        var x: usize = @intCast(r.x0);
        while (x < r.x1) : (x += 1) {
            const p = srow + x * 4;
            const l = 0.0721 * @as(f32, @floatFromInt(p[0])) + 0.7154 * @as(f32, @floatFromInt(p[1])) + 0.2125 * @as(f32, @floatFromInt(p[2]));
            orow[x] = @intFromFloat(@min(l + 0.5, 255));
        }
    }
}

/// An alpha mask from pixels (mask-type: alpha).
pub fn alphaMask(src: *const Canvas, out: *Mask, area: IRect) void {
    out.clear(0);
    const r = area.meet(src.bounds());
    if (r.empty()) return;
    var y: usize = @intCast(r.y0);
    while (y < r.y1) : (y += 1) {
        const srow = src.px + y * src.stride;
        const orow = out.px + y * out.stride;
        var x: usize = @intCast(r.x0);
        while (x < r.x1) : (x += 1) orow[x] = srow[x * 4 + 3];
    }
}

/// Every pixel recoloured to `c` (straight RGB, 0..1) keeping its alpha:
/// how template images take their tint.
pub fn tint(cv: *Canvas, r: f32, g: f32, b: f32) void {
    var y: usize = 0;
    while (y < cv.h) : (y += 1) {
        const row = cv.px + y * cv.stride;
        var x: usize = 0;
        while (x < cv.w) : (x += 1) {
            const p = row + x * 4;
            const a: f32 = @as(f32, @floatFromInt(p[3])) / 255.0;
            store(p, rgba(r, g, b, a));
        }
    }
}

// ── Tests ──────────────────────────────────────────────────────────

const testing = @import("std").testing;

test "source-over a half-covered pixel of opaque red onto blue" {
    var px = [_]u8{ 255, 0, 0, 255 } ** 4;
    var cv = Canvas.init(&px, 4, 1, 16);
    var p = Painter{ .canvas = &cv, .paint = .{ .solid = rgba(1, 0, 0, 1) } };
    const cov = [_]f32{ 1, 0.5, 0 };
    p.span(0, 0, &cov);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, px[0..4]);
    try testing.expectEqualSlices(u8, &.{ 128, 0, 128, 255 }, px[4..8]);
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, px[8..12]);
}

test "blend modes follow Compositing Level 1 on opaque pixels" {
    const d = rgba(0.5, 0.25, 1, 1);
    const s = rgba(0.5, 1, 0, 1);
    const m = blend(d, s, .multiply);
    try testing.expectApproxEqAbs(@as(f32, 0.25), m[2], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.25), m[1], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0), m[0], 1e-6);
    const sc = blend(d, s, .screen);
    try testing.expectApproxEqAbs(@as(f32, 0.75), sc[2], 1e-6);
    const o = blend(d, rgba(0, 0, 0, 0.5), .dst_out);
    try testing.expectApproxEqAbs(@as(f32, 0.5), o[3], 1e-6);
}

test "a linear ramp pads, repeats and reflects" {
    var g = Gradient{};
    try testing.expect(g.linear(.{ .x = 0, .y = 0 }, .{ .x = 10, .y = 0 }, .{}));
    const stops = [_]Stop{ .{ .offset = 0, .r = 0, .g = 0, .b = 0, .a = 1 }, .{ .offset = 1, .r = 1, .g = 1, .b = 1, .a = 1 } };
    g.setStops(&stops, 1);
    try testing.expectApproxEqAbs(@as(f32, 0.25), g.at(2.5, 0)[0], 0.003);
    try testing.expectApproxEqAbs(@as(f32, 1), g.at(15, 0)[0], 1e-6);
    g.spread = .repeat;
    try testing.expectApproxEqAbs(@as(f32, 0.5), g.at(15, 0)[0], 0.003);
    g.spread = .reflect;
    try testing.expectApproxEqAbs(@as(f32, 0.75), g.at(12.5, 0)[0], 0.003);
}

test "a radial gradient is 0 at the focus and 1 on the circle" {
    var g = Gradient{};
    try testing.expect(g.radial(.{ .x = 0, .y = 0 }, 10, .{ .x = 0, .y = 0 }, 0, .{}));
    const stops = [_]Stop{ .{ .offset = 0, .r = 0, .g = 0, .b = 0, .a = 1 }, .{ .offset = 1, .r = 1, .g = 1, .b = 1, .a = 1 } };
    g.setStops(&stops, 1);
    try testing.expectApproxEqAbs(@as(f32, 0), g.at(0, 0)[0], 0.003);
    try testing.expectApproxEqAbs(@as(f32, 0.5), g.at(3, 4)[0], 0.003);
    try testing.expectApproxEqAbs(@as(f32, 1), g.at(0, 12)[0], 0.003);
    // Off-centre focus: points between the focus and the edge.
    try testing.expect(g.radial(.{ .x = 0, .y = 0 }, 10, .{ .x = 5, .y = 0 }, 0, .{}));
    try testing.expectApproxEqAbs(@as(f32, 0.5), g.at(7.5, 0)[0], 0.003);
    try testing.expectApproxEqAbs(@as(f32, 0.5), g.at(-2.5, 0)[0], 0.003);
}
