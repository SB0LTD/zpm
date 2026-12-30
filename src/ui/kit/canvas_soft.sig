//! The canvas's software back end: replays a display list into an RGBA
//! buffer the caller owns (tests, pictures, and windows without a usable
//! graphics driver). It is the reference for canvas_gl.sig, whose shader
//! computes the same formulas (see canvas.Kind).

const std = @import("std");
const canvas = @import("canvas.sig");
const space = canvas.space;
const png_encode = @import("png_encode");

const Rect = canvas.Rect;
const Cmd = canvas.Cmd;
const V4 = @Vector(4, f32);

pub const Error = canvas.Error || error{
    /// The buffer is not width * height * 4 bytes, or not the list's size.
    BadTarget,
    /// A glyph's atlas page was emptied since the list was recorded: a list
    /// is drawn before the next frame begins.
    StaleGlyphs,
};

/// Premultiplied RGBA8, rows top to bottom.
pub const Target = struct {
    pixels: []u8,
    width: u32,
    height: u32,

    pub fn init(pixels: []u8, width: u32, height: u32) Error!Target {
        if (pixels.len != @as(usize, width) * height * 4) return error.BadTarget;
        return .{ .pixels = pixels, .width = width, .height = height };
    }

    pub fn clear(t: Target, c: canvas.Color) void {
        const p: [4]f32 = premul(c);
        var px: [4]u8 = undefined;
        for (&px, 0..) |*o, i| o.* = byte(p[i]);
        var i: usize = 0;
        while (i < t.pixels.len) : (i += 4) t.pixels[i..][0..4].* = px;
    }

    pub fn at(t: Target, x: u32, y: u32) [4]u8 {
        return t.pixels[(@as(usize, y) * t.width + x) * 4 ..][0..4].*;
    }

    /// Encode as a PNG into `out` (png_encode.maxSize bytes always do);
    /// returns the file's bytes. The picture is opaque if the frame was
    /// cleared with an opaque colour.
    pub fn png(t: Target, out: []u8) png_encode.PngEncodeError![]const u8 {
        return out[0..try png_encode.encodeRGBA(t.pixels, t.width, t.height, out)];
    }
};

/// Draw `l` over what the target holds.
pub fn render(l: *const canvas.List, images: *const canvas.Images, atlas: *const canvas.Atlas, t: Target) Error!void {
    if (t.width != l.width or t.height != l.height) return error.BadTarget;
    for (l.commands()) |*cmd| {
        const clip = l.clips[cmd.clip];
        switch (cmd.kind) {
            .glyphs => for (l.glyphs[cmd.first..][0..cmd.count]) |g| try glyph(t, atlas, clip, cmd, g),
            .polyline => {
                const pts = l.points[cmd.first..][0..cmd.count];
                for (0..pts.len - 1) |i| segment(t, clip, cmd, pts, i);
            },
            .triangle => triangle(t, clip, cmd, l.points[cmd.first..][0..3].*),
            .image => {
                const im = try images.get(cmd.image);
                box(t, clip, cmd, 0, im);
            },
            .scene => scene(t, clip, cmd, &l.scenes[cmd.first], l.beams),
            .shadow, .glow => box(t, clip, cmd, cmd.soft, null),
            else => box(t, clip, cmd, 0, null),
        }
    }
}

// ── The formulas ────────────────────────────────────────────────────────────

pub fn premul(c: canvas.Color) V4 {
    return .{ c[0] * c[3], c[1] * c[3], c[2] * c[3], c[3] };
}

fn clamp01(v: f32) f32 {
    return @min(@max(v, 0), 1);
}

fn smooth(v: f32) f32 {
    const t = clamp01(v);
    return t * t * (3 - 2 * t);
}

/// Signed distance from (px, py) to a rounded box.
fn distance(px: f32, py: f32, b: Rect, radii: canvas.Radii) f32 {
    const hx = b.w / 2;
    const hy = b.h / 2;
    const x = px - (b.x + hx);
    const y = py - (b.y + hy);
    const r = if (y < 0) (if (x < 0) radii[0] else radii[1]) else (if (x < 0) radii[3] else radii[2]);
    const qx = @abs(x) - hx + r;
    const qy = @abs(y) - hy + r;
    const ox = @max(qx, 0);
    const oy = @max(qy, 0);
    return @min(@max(qx, qy), 0) + @sqrt(ox * ox + oy * oy) - r;
}

/// How much of the pixel around (px, py) a rounded box covers.
fn cover(px: f32, py: f32, b: Rect, radii: canvas.Radii) f32 {
    const ox = clamp01(@min(px + 0.5, b.x + b.w) - @max(px - 0.5, b.x));
    const oy = clamp01(@min(py + 0.5, b.y + b.h) - @max(py - 0.5, b.y));
    const plain = ox * oy;
    if (radii[0] + radii[1] + radii[2] + radii[3] <= 0) return plain;
    return @min(plain, clamp01(0.5 - distance(px, py, b, radii)));
}

/// Half a step of 255 up or down, spread evenly over every few pixels, so
/// that dark gradients do not band. (Whole numbers: the same on any card.)
fn dither(px: f32, py: f32) f32 {
    const v = @floor(px) * 49 + @floor(py) * 37;
    return (v - @floor(v / 64) * 64 - 31.5) / (64 * 255);
}

fn blend(t: Target, x: i32, y: i32, src: V4, noise: f32) void {
    const o = t.pixels[(@as(usize, @intCast(y)) * t.width + @as(usize, @intCast(x))) * 4 ..][0..4];
    const s: [4]f32 = src;
    const inv = 1 - s[3];
    for (o, 0..) |*d, i| {
        // (never below zero, where a graphics card would cut it off)
        const n = if (i < 3) noise * @min(s[i] * 510, 1) else 0;
        d.* = byte(s[i] + n + @as(f32, @floatFromInt(d.*)) / 255 * inv);
    }
}

fn byte(v: f32) u8 {
    return @intFromFloat(@min(@max(v, 0), 1) * 255 + 0.5);
}

pub const Area = struct { x0: i32, y0: i32, x1: i32, y1: i32 };

/// The pixels a command can touch, inside its clip.
pub fn area(width: u32, height: u32, clip: canvas.Clip, b: Rect, spill: f32) Area {
    return .{
        .x0 = @max(@max(0, clip.x0), @as(i32, @intFromFloat(@floor(b.x - spill)))),
        .y0 = @max(@max(0, clip.y0), @as(i32, @intFromFloat(@floor(b.y - spill)))),
        .x1 = @min(@min(@as(i32, @intCast(width)), clip.x1), @as(i32, @intFromFloat(@ceil(b.x + b.w + spill)))),
        .y1 = @min(@min(@as(i32, @intCast(height)), clip.y1), @as(i32, @intFromFloat(@ceil(b.y + b.h + spill)))),
    };
}

fn clipCover(clip: canvas.Clip, px: f32, py: f32) f32 {
    if (clip.radius <= 0) return 1;
    return cover(px, py, clip.round, canvas.same(clip.radius));
}

fn scaled(v: V4, k: f32) V4 {
    return v * @as(V4, @splat(k));
}

fn box(t: Target, clip: canvas.Clip, cmd: *const Cmd, spill: f32, im: ?*const canvas.Image) void {
    const a = area(t.width, t.height, clip, cmd.box, spill + 1);
    const c0 = premul(cmd.c0);
    const c1 = premul(cmd.c1);
    const b = cmd.box;
    var y = a.y0;
    while (y < a.y1) : (y += 1) {
        const py = @as(f32, @floatFromInt(y)) + 0.5;
        var x = a.x0;
        while (x < a.x1) : (x += 1) {
            const px = @as(f32, @floatFromInt(x)) + 0.5;
            var color = c0;
            var cov: f32 = 0;
            var noise: f32 = 0;
            switch (cmd.kind) {
                .fill => {
                    cov = cover(px, py, b, cmd.radii);
                    if (cmd.gradient) {
                        const dx = cmd.axis[2] - cmd.axis[0];
                        const dy = cmd.axis[3] - cmd.axis[1];
                        const k = clamp01(((px - cmd.axis[0]) * dx + (py - cmd.axis[1]) * dy) / @max(dx * dx + dy * dy, 1e-6));
                        color = c0 + scaled(c1 - c0, k);
                        noise = dither(px, py);
                    }
                },
                .outline => {
                    const w = cmd.width;
                    const inner = Rect{ .x = b.x + w, .y = b.y + w, .w = b.w - 2 * w, .h = b.h - 2 * w };
                    var ri = cmd.radii;
                    for (&ri) |*r| r.* = @max(r.* - w, 0);
                    cov = cover(px, py, b, cmd.radii);
                    if (inner.w > 0 and inner.h > 0) cov -= cover(px, py, inner, ri);
                    cov = @max(cov, 0);
                },
                .shadow => {
                    const caster = Rect{ .x = cmd.axis[0], .y = cmd.axis[1], .w = cmd.axis[2] - cmd.axis[0], .h = cmd.axis[3] - cmd.axis[1] };
                    cov = smooth(0.5 - distance(px, py, b, cmd.radii) / (2 * cmd.soft)) * (1 - cover(px, py, caster, canvas.same(cmd.width)));
                    noise = dither(px, py);
                },
                .glow => {
                    const d = distance(px, py, b, cmd.radii);
                    const k = clamp01(1 - d / cmd.soft);
                    cov = k * k * clamp01(d + 0.5);
                    noise = dither(px, py);
                },
                .radial => {
                    const hx = @max(b.w / 2, 1e-3);
                    const hy = @max(b.h / 2, 1e-3);
                    const nx = (px - (b.x + hx)) / hx;
                    const ny = (py - (b.y + hy)) / hy;
                    const len = @sqrt(nx * nx + ny * ny);
                    cov = clamp01((1 - len) * @min(hx, hy) + 0.5);
                    color = c0 + scaled(c1 - c0, smooth(len));
                    noise = dither(px, py);
                },
                .image => {
                    cov = cover(px, py, b, cmd.radii);
                    const u = cmd.axis[0] + (cmd.axis[2] - cmd.axis[0]) * clamp01((px - b.x) / @max(b.w, 1e-3));
                    const v = cmd.axis[1] + (cmd.axis[3] - cmd.axis[1]) * clamp01((py - b.y) / @max(b.h, 1e-3));
                    const p = sample(im.?, u, v);
                    color = .{ p[0] * c0[0], p[1] * c0[1], p[2] * c0[2], p[3] * c0[3] };
                },
                else => unreachable,
            }
            cov *= clipCover(clip, px, py) * cmd.alpha;
            if (cov > 0) blend(t, x, y, scaled(color, cov), noise);
        }
    }
}

/// The image at (u, v), bilinear, premultiplied.
fn sample(im: *const canvas.Image, u: f32, v: f32) V4 {
    const w: f32 = @floatFromInt(im.w);
    const h: f32 = @floatFromInt(im.h);
    const x = u * w - 0.5;
    const y = v * h - 0.5;
    const x0 = @floor(x);
    const y0 = @floor(y);
    const fx = x - x0;
    const fy = y - y0;
    const a = texel(im, x0, y0);
    const b = texel(im, x0 + 1, y0);
    const c = texel(im, x0, y0 + 1);
    const d = texel(im, x0 + 1, y0 + 1);
    const top = a + scaled(b - a, fx);
    const low = c + scaled(d - c, fx);
    return top + scaled(low - top, fy);
}

fn texel(im: *const canvas.Image, x: f32, y: f32) V4 {
    const ix: usize = @intFromFloat(@min(@max(x, 0), @as(f32, @floatFromInt(im.w - 1))));
    const iy: usize = @intFromFloat(@min(@max(y, 0), @as(f32, @floatFromInt(im.h - 1))));
    const p = im.pixels[(iy * im.w + ix) * 4 ..][0..4];
    const f = V4{ @floatFromInt(p[0]), @floatFromInt(p[1]), @floatFromInt(p[2]), @floatFromInt(p[3]) } / @as(V4, @splat(255));
    if (im.premultiplied) return f;
    return .{ f[0] * f[3], f[1] * f[3], f[2] * f[3], f[3] };
}

/// Distance from p to the segment a-b.
fn toSegment(px: f32, py: f32, a: canvas.Vec2, b: canvas.Vec2) f32 {
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    const k = clamp01(((px - a.x) * dx + (py - a.y) * dy) / @max(dx * dx + dy * dy, 1e-6));
    const ex = px - (a.x + dx * k);
    const ey = py - (a.y + dy * k);
    return @sqrt(ex * ex + ey * ey);
}

fn segment(t: Target, clip: canvas.Clip, cmd: *const Cmd, pts: []const canvas.Vec2, i: usize) void {
    const p = pts[i];
    const q = pts[i + 1];
    const half = cmd.width / 2;
    const b = Rect{ .x = @min(p.x, q.x), .y = @min(p.y, q.y), .w = @abs(p.x - q.x), .h = @abs(p.y - q.y) };
    const a = area(t.width, t.height, clip, b, half + 1);
    const color = premul(cmd.c0);
    var y = a.y0;
    while (y < a.y1) : (y += 1) {
        const py = @as(f32, @floatFromInt(y)) + 0.5;
        var x = a.x0;
        while (x < a.x1) : (x += 1) {
            const px = @as(f32, @floatFromInt(x)) + 0.5;
            const d = toSegment(px, py, p, q);
            var cov = clamp01(half + 0.5 - d);
            if (cov <= 0) continue;
            // The neighbour that is nearer draws this pixel.
            if (i > 0 and toSegment(px, py, pts[i - 1], p) <= d) continue;
            if (i + 2 < pts.len and toSegment(px, py, q, pts[i + 2]) < d) continue;
            cov *= clipCover(clip, px, py) * cmd.alpha;
            blend(t, x, y, scaled(color, cov), 0);
        }
    }
}

fn triangle(t: Target, clip: canvas.Clip, cmd: *const Cmd, p: [3]canvas.Vec2) void {
    const a = area(t.width, t.height, clip, cmd.box, 1);
    const color = premul(cmd.c0);
    const twice = (p[1].x - p[0].x) * (p[2].y - p[0].y) - (p[1].y - p[0].y) * (p[2].x - p[0].x);
    const turn: f32 = if (twice < 0) -1 else 1;
    var y = a.y0;
    while (y < a.y1) : (y += 1) {
        const py = @as(f32, @floatFromInt(y)) + 0.5;
        var x = a.x0;
        while (x < a.x1) : (x += 1) {
            const px = @as(f32, @floatFromInt(x)) + 0.5;
            var cov: f32 = 1;
            for (0..3) |i| {
                const u = p[i];
                const v = p[(i + 1) % 3];
                const dx = v.x - u.x;
                const dy = v.y - u.y;
                const side = turn * (dx * (py - u.y) - dy * (px - u.x)) / @max(@sqrt(dx * dx + dy * dy), 1e-3);
                cov = @min(cov, clamp01(side + 0.5));
            }
            if (cov <= 0) continue;
            cov *= clipCover(clip, px, py) * cmd.alpha;
            blend(t, x, y, scaled(color, cov), 0);
        }
    }
}

fn glyph(t: Target, atlas: *const canvas.Atlas, clip: canvas.Clip, cmd: *const Cmd, g: canvas.Glyph) Error!void {
    if (!atlas.alive(g.color, g.page, g.gen)) return error.StaleGlyphs;
    const color = premul(cmd.c0);
    const x0 = @max(@max(0, clip.x0), g.x);
    const y0 = @max(@max(0, clip.y0), g.y);
    const x1 = @min(@min(@as(i32, @intCast(t.width)), clip.x1), g.x + g.w);
    const y1 = @min(@min(@as(i32, @intCast(t.height)), clip.y1), g.y + g.h);
    var y = y0;
    while (y < y1) : (y += 1) {
        const row = (@as(usize, g.v) + @as(usize, @intCast(y - g.y))) * canvas.PAGE + g.u;
        var x = x0;
        while (x < x1) : (x += 1) {
            const i = row + @as(usize, @intCast(x - g.x));
            const k = clipCover(clip, @as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5) * cmd.alpha;
            if (g.color) {
                const p = atlas.color[g.page][i * 4 ..][0..4];
                if (p[3] == 0) continue;
                const f = V4{ @floatFromInt(p[0]), @floatFromInt(p[1]), @floatFromInt(p[2]), @floatFromInt(p[3]) } / @as(V4, @splat(255));
                blend(t, x, y, scaled(f, k * cmd.c0[3]), 0);
            } else {
                const m = atlas.mask[g.page][i];
                if (m == 0) continue;
                blend(t, x, y, scaled(color, k * @as(f32, @floatFromInt(m)) / 255), 0);
            }
        }
    }
}

// ── Things in space ─────────────────────────────────────────────────────────

/// Points of a pixel that are looked at, as graphics cards have them.
const spots = [4][2]f32{ .{ 0.375, 0.875 }, .{ 0.875, 0.625 }, .{ 0.125, 0.375 }, .{ 0.625, 0.125 } };
const widest = 4096;
const rows_at_once = 16;
/// A strip of the picture: how far off each point is, and its colour.
const Strip = struct {
    var busy: std.atomic.Value(bool) = .init(false);
    var depth: [widest * rows_at_once * 4]f32 = undefined;
    var color: [widest * rows_at_once * 4][3]f32 = undefined;
};
const Window = struct { w: usize, h: f32, y0: usize, rows: usize };

/// The scene alone into `out`, a picture of its own size, or over `t`.
pub fn scene(t: Target, clip: canvas.Clip, cmd: *const Cmd, s: *const space.Scene, beams: []const space.Beam) void {
    const w: usize = @intFromFloat(@min(cmd.box.w, widest));
    const h: usize = @intFromFloat(cmd.box.h);
    const left: i32 = @intFromFloat(cmd.box.x);
    const top: i32 = @intFromFloat(cmd.box.y);
    const seen = area(t.width, t.height, clip, cmd.box, 0);
    if (seen.x1 <= seen.x0 or seen.y1 <= seen.y0) return;
    while (Strip.busy.swap(true, .acquire)) std.atomic.spinLoopHint();
    defer Strip.busy.store(false, .release);
    var y0: usize = @intCast(@max(0, seen.y0 - top));
    const y1: usize = @intCast(@max(0, seen.y1 - top));
    while (y0 < y1) : (y0 += rows_at_once) {
        const part: Window = .{ .w = w, .h = @floatFromInt(h), .y0 = y0, .rows = @min(rows_at_once, y1 - y0) };
        const n = w * part.rows * 4;
        @memset(Strip.depth[0..n], 1);
        @memset(Strip.color[0..n], s.ground);
        const mine = beams[s.first..][0..s.count];
        for (mine) |*b| {
            if (!touches(s, b, part)) continue;
            var f: [3]space.Face = undefined;
            for (f[0..space.faces(s, b, &f)]) |*one| face(part, one);
        }
        for (mine) |*b| {
            if (b.glow <= 0 or !touches(s, b, part)) continue;
            if (space.halo(s, b, @floatFromInt(w), part.h)) |x| light(part, &x);
        }
        for (0..part.rows) |row| {
            const y = top + @as(i32, @intCast(y0 + row));
            var x = seen.x0;
            while (x < seen.x1) : (x += 1) {
                const at = (row * w + @min(w - 1, @as(usize, @intCast(x - left)))) * 4;
                var sum: V4 = .{ 0, 0, 0, 4 };
                for (Strip.color[at..][0..4]) |c| sum += V4{ @min(c[0], 1), @min(c[1], 1), @min(c[2], 1), 0 };
                const px = @as(f32, @floatFromInt(x)) + 0.5;
                const py = @as(f32, @floatFromInt(y)) + 0.5;
                const cov = cover(px, py, cmd.box, cmd.radii) * clipCover(clip, px, py) * cmd.alpha;
                if (cov > 0) blend(t, x, y, scaled(sum, cov / 4), 0);
            }
        }
    }
}

/// Whether a beam can reach into the strip: by the ball around it.
fn touches(s: *const space.Scene, b: *const space.Beam, part: Window) bool {
    const mid: space.Vec3 = .{ (b.a[0] + b.b[0]) / 2, (b.a[1] + b.b[1]) / 2, (b.a[2] + b.b[2]) / 2 };
    const d: space.Vec3 = .{ b.a[0] - mid[0], b.a[1] - mid[1], b.a[2] - mid[2] };
    const r = @sqrt(space.dot(d, d)) + b.high + b.deep + b.glow;
    const c = s.view.clip(mid);
    if (c[3] + r < space.Camera.near) return false;
    if (c[3] - r < space.Camera.near) return true;
    // (the farthest a ball can show from its middle, and a little more)
    const reach = r * 3.2 / (c[3] - r) * part.h / 2 + 1;
    const y = (1 - c[1] / c[3]) / 2 * part.h;
    const y0: f32 = @floatFromInt(part.y0);
    const y1: f32 = @floatFromInt(part.y0 + part.rows);
    return y + reach >= y0 and y - reach <= y1;
}

const Corner = struct { x: f32, y: f32, z: f32, k: f32, c: [3]f32 };

fn face(part: Window, f: *const space.Face) void {
    // Cut off what is nearer than the camera sees.
    var p: [5]Corner = undefined;
    var n: usize = 0;
    for (0..4) |i| {
        const j = (i + 1) % 4;
        const a = f.p[i];
        const b = f.p[j];
        const da = a[2] + a[3];
        const db = b[2] + b[3];
        if (da > 0) {
            p[n] = corner(part, a, f.c[i]);
            n += 1;
        }
        if ((da > 0) != (db > 0) and n < p.len) {
            const k = da / (da - db);
            var q: space.Vec4 = undefined;
            for (&q, a, b) |*o, u, v| o.* = u + (v - u) * k;
            var c: space.Vec3 = undefined;
            for (&c, f.c[i], f.c[j]) |*o, u, v| o.* = u + (v - u) * k;
            p[n] = corner(part, q, c);
            n += 1;
        }
    }
    if (n < 3) return;
    for (1..n - 1) |i| corners(part, p[0], p[i], p[i + 1]);
}
fn corner(part: Window, p: space.Vec4, c: space.Vec3) Corner {
    const k = 1 / @max(p[3], 1e-6);
    return .{ .x = (p[0] * k + 1) / 2 * @as(f32, @floatFromInt(part.w)), .y = (1 - p[1] * k) / 2 * part.h, .z = p[2] * k, .k = k, .c = .{ c[0] * k, c[1] * k, c[2] * k } };
}
fn span(lo: f32, hi: f32, from: usize, to: usize) [2]usize {
    const a: f32 = @floatFromInt(from);
    const b: f32 = @floatFromInt(to);
    return .{ @intFromFloat(std.math.clamp(@floor(lo), a, b)), @intFromFloat(std.math.clamp(@ceil(hi), a, b)) };
}
fn corners(part: Window, a: Corner, b: Corner, c: Corner) void {
    const twice = (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x);
    if (@abs(twice) < 1e-6) return;
    const xs = span(@min(a.x, @min(b.x, c.x)), @max(a.x, @max(b.x, c.x)), 0, part.w);
    const ys = span(@min(a.y, @min(b.y, c.y)), @max(a.y, @max(b.y, c.y)), part.y0, part.y0 + part.rows);
    for (ys[0]..ys[1]) |y| for (xs[0]..xs[1]) |x| for (spots, 0..) |spot, i| {
        const px = @as(f32, @floatFromInt(x)) + spot[0];
        const py = @as(f32, @floatFromInt(y)) + spot[1];
        const u = ((b.x - px) * (c.y - py) - (b.y - py) * (c.x - px)) / twice;
        const v = ((c.x - px) * (a.y - py) - (c.y - py) * (a.x - px)) / twice;
        const q = 1 - u - v;
        if (u < 0 or v < 0 or q < 0) continue;
        const z = a.z * u + b.z * v + c.z * q;
        const at = ((y - part.y0) * part.w + x) * 4 + i;
        if (z >= Strip.depth[at] or z < -1) continue;
        Strip.depth[at] = z;
        const k = 1 / (a.k * u + b.k * v + c.k * q);
        for (&Strip.color[at], a.c, b.c, c.c) |*o, l, m, r| o.* = (l * u + m * v + r * q) * k;
    };
}
fn light(part: Window, x: *const space.Halo) void {
    var p: [4]Corner = undefined;
    for (&p, x.p) |*o, q| o.* = corner(part, q, .{ 0, 0, 0 });
    const xs = span(@min(@min(p[0].x, p[1].x), @min(p[2].x, p[3].x)), @max(@max(p[0].x, p[1].x), @max(p[2].x, p[3].x)), 0, part.w);
    const ys = span(@min(@min(p[0].y, p[1].y), @min(p[2].y, p[3].y)), @max(@max(p[0].y, p[1].y), @max(p[2].y, p[3].y)), part.y0, part.y0 + part.rows);
    const wide = x.long + 2 * x.reach;
    const ax = (p[1].x - p[0].x) / wide;
    const ay = (p[1].y - p[0].y) / wide;
    for (ys[0]..ys[1]) |y| for (xs[0]..xs[1]) |at_x| {
        // (one value for a pixel, as the card has it)
        const mx = @as(f32, @floatFromInt(at_x)) + 0.5 - p[0].x;
        const my = @as(f32, @floatFromInt(y)) + 0.5 - p[0].y;
        const along = mx * ax + my * ay - x.reach;
        const side = @abs(my * ax - mx * ay) - x.reach;
        const out = @max(@max(-along, along - x.long), 0);
        const away = @sqrt(out * out + side * side);
        // (`side` counts from the edge of the strip, its middle is `reach` off)
        const k = clamp01(1 - away / x.reach);
        if (k <= 0) continue;
        const z = p[0].z + (p[1].z - p[0].z) * clamp01((along + x.reach) / wide);
        const first = ((y - part.y0) * part.w + at_x) * 4;
        for (Strip.depth[first..][0..4], Strip.color[first..][0..4]) |d, *o| if (z < d) {
            for (o, x.c) |*v, c| v.* += c * k * k;
        };
    };
}

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;
const white = canvas.Color{ 1, 1, 1, 1 };
const black = canvas.Color{ 0, 0, 0, 1 };

const S = struct {
    var st: canvas.Storage(.{ .cmds = 64, .glyphs = 16, .points = 64, .clips = 16 }) = .{};
    var images: canvas.Images = .{};
    var atlas: canvas.Atlas = .{};
    var px: [40 * 30 * 4]u8 = undefined;
};

fn begin(l: *canvas.List) !Target {
    const t = try Target.init(&S.px, 40, 30);
    t.clear(black);
    try l.begin(40, 30, 1);
    return t;
}

test "a rectangle fills exactly its pixels; the clip cuts it" {
    var l = S.st.list();
    const t = try begin(&l);
    try l.pushClip(Rect.init(0, 0, 12, 30));
    try l.rect(Rect.init(5, 6, 10, 4), white);
    try l.popClip();
    try render(&l, &S.images, &S.atlas, t);
    var n: usize = 0;
    for (0..30) |y| for (0..40) |x| {
        const lit = t.at(@intCast(x), @intCast(y))[0] == 255;
        try testing.expectEqual(x >= 5 and x < 12 and y >= 6 and y < 10, lit);
        n += @intFromBool(lit);
    };
    try testing.expectEqual(@as(usize, 28), n);
}

test "translucent joints of a polyline are drawn once" {
    var l = S.st.list();
    const t = try begin(&l);
    try l.polyline(&.{ .{ .x = 5, .y = 15 }, .{ .x = 20, .y = 15 }, .{ .x = 20, .y = 25 } }, 6, canvas.withAlpha(white, 0.5));
    try render(&l, &S.images, &S.atlas, t);
    var most: u8 = 0;
    for (0..30) |y| for (0..40) |x| {
        most = @max(most, t.at(@intCast(x), @intCast(y))[0]);
    };
    try testing.expectEqual(@as(u8, 128), most);
    try testing.expectEqual(@as(u8, 128), t.at(19, 15)[0]);
}

test "an outline leaves its inside alone; a shadow its caster" {
    var l = S.st.list();
    const t = try begin(&l);
    try l.outline(Rect.init(4, 4, 30, 20), 6, 1, white);
    try l.shadow(Rect.init(4, 4, 30, 20), 6, 4, 0, 2, white);
    try render(&l, &S.images, &S.atlas, t);
    try testing.expectEqual(@as(u8, 0), t.at(18, 14)[0]);
    try testing.expectEqual(@as(u8, 255), t.at(18, 4)[0]);
    try testing.expect(t.at(18, 25)[0] > 60);
    try testing.expect(t.at(4, 4)[0] < 80);
}

test "in a scene the near thing hides the far one, and light reaches past its beam" {
    var l = S.st.list();
    const t = try begin(&l);
    try l.beam(.box(.{ 0, 0, 0 }, .{ 4, 4, 0.1 }, .{ 0, 1, 0 }));
    try l.beam(.box(.{ 0, 0, -3 }, .{ 8, 8, 0.1 }, .{ 1, 0, 0 }));
    try l.scene(Rect.init(5, 5, 30, 20), 0, .{ .distance = 20 }, .{ 0, 0, 1, 1 }, 0);
    try render(&l, &S.images, &S.atlas, t);
    try testing.expectEqual(@as(u8, 0), t.at(20, 15)[0]);
    try testing.expect(t.at(20, 15)[1] > 200);
    try testing.expect(t.at(20, 11)[0] > 150 and t.at(20, 11)[1] == 0);
    try testing.expectEqual([4]u8{ 0, 0, 255, 255 }, t.at(6, 6));
    try testing.expectEqual([4]u8{ 0, 0, 0, 255 }, t.at(3, 15));
    // A second scene has only its own beams.
    try l.begin(40, 30, 1);
    try l.beam(.box(.{ 0, 0, 0 }, .{ 9, 9, 9 }, .{ 1, 1, 1 }));
    try l.scene(Rect.init(0, 0, 5, 5), 0, .{ .distance = 20 }, black, 0);
    try l.beam(.{ .a = .{ -1, 0, 0 }, .b = .{ 1, 0, 0 }, .high = 1, .deep = 1, .color = .{ 1, 1, 1 }, .glow = 3 });
    try l.scene(Rect.init(5, 5, 30, 20), 0, .{ .distance = 20 }, black, 0);
    try render(&l, &S.images, &S.atlas, t);
    try testing.expect(@max(t.at(20, 15)[0], t.at(20, 14)[0]) > 120);
    try testing.expect(t.at(20, 17)[0] > 20 and t.at(20, 17)[0] < 200);
    try testing.expectEqual(@as(u8, 0), t.at(8, 7)[0]);
    try testing.expectEqual(@as(usize, 1), l.scenes[1].count);
}

test "an image is sampled where it belongs; a stale glyph is an error" {
    var l = S.st.list();
    const t = try begin(&l);
    const pixels = [_]u8{ 255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255 };
    const id = try S.images.add(&pixels, 2, 2, false);
    defer S.images.remove(id) catch {};
    try l.image(id, Rect.init(0, 0, 20, 20), .{});
    try render(&l, &S.images, &S.atlas, t);
    try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, t.at(1, 1));
    try testing.expectEqual([4]u8{ 0, 255, 0, 255 }, t.at(18, 1));
    try testing.expectEqual([4]u8{ 0, 0, 255, 255 }, t.at(1, 18));
    try l.begin(40, 30, 1);
    try l.glyphRun(&.{.{ .x = 0, .y = 0, .u = 0, .v = 0, .w = 4, .h = 4, .gen = 99, .page = 0, .color = false }}, white);
    try testing.expectError(error.StaleGlyphs, render(&l, &S.images, &S.atlas, t));
}
