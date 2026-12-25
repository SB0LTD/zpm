//! Path rasterizer for the kit's glyphs and icons: exact-area coverage
//! accumulation (font-rs method), ported from Galaxy's raster.sig.
//!
//! Paths are flattened to line segments (quadratic and cubic beziers
//! subdivided to sub-pixel flatness); each segment adds signed area to a
//! float accumulation buffer, and a running sum per row gives the coverage
//! (non-zero fill for outlines whose parts wind one way). Fixed capacity, no
//! allocation, no globals: the caller owns a `Raster`. A path with too many
//! segments, or too large a mask, is an error, never a partial picture.

const std = @import("std");

pub const MAX_SEGMENTS = 16384;
/// The largest mask, in pixels.
pub const MAX_W = 768;
pub const MAX_H = 768;

pub const Error = error{ PathTooComplex, MaskTooLarge };

pub const Point = struct { x: f32, y: f32 };

pub const Transform = struct {
    a: f32 = 1,
    b: f32 = 0,
    c: f32 = 0,
    d: f32 = 1,
    tx: f32 = 0,
    ty: f32 = 0,

    pub fn apply(t: Transform, x: f32, y: f32) Point {
        return .{ .x = t.a * x + t.c * y + t.tx, .y = t.b * x + t.d * y + t.ty };
    }
    pub fn translate(x: f32, y: f32) Transform {
        return .{ .tx = x, .ty = y };
    }
    pub fn scaleXY(sx: f32, sy: f32) Transform {
        return .{ .a = sx, .d = sy };
    }
    pub fn rotate(rad: f32) Transform {
        const cs = @cos(rad);
        const sn = @sin(rad);
        return .{ .a = cs, .b = sn, .c = -sn, .d = cs };
    }
    /// self ∘ other (apply `other` first, then `self`).
    pub fn mul(s: Transform, o: Transform) Transform {
        return .{
            .a = s.a * o.a + s.c * o.b,
            .b = s.b * o.a + s.d * o.b,
            .c = s.a * o.c + s.c * o.d,
            .d = s.b * o.c + s.d * o.d,
            .tx = s.a * o.tx + s.c * o.ty + s.tx,
            .ty = s.b * o.tx + s.d * o.ty + s.ty,
        };
    }
};

const Segment = struct { x0: f32, y0: f32, x1: f32, y1: f32 };

pub const Path = struct {
    segs: [MAX_SEGMENTS]Segment = undefined,
    count: usize = 0,
    /// Set when a segment did not fit: `Raster.mask` then fails.
    overflow: bool = false,
    xform: Transform = .{},
    cur: Point = .{ .x = 0, .y = 0 },
    start: Point = .{ .x = 0, .y = 0 },
    tol: f32 = 0.2,

    pub fn reset(p: *Path) void {
        p.count = 0;
        p.overflow = false;
        p.xform = .{};
    }

    fn addLine(p: *Path, a: Point, b: Point) void {
        if (p.count == MAX_SEGMENTS) {
            p.overflow = true;
            return;
        }
        p.segs[p.count] = .{ .x0 = a.x, .y0 = a.y, .x1 = b.x, .y1 = b.y };
        p.count += 1;
    }

    pub fn moveTo(p: *Path, x: f32, y: f32) void {
        p.cur = p.xform.apply(x, y);
        p.start = p.cur;
    }
    pub fn lineTo(p: *Path, x: f32, y: f32) void {
        const n = p.xform.apply(x, y);
        p.addLine(p.cur, n);
        p.cur = n;
    }
    pub fn close(p: *Path) void {
        if (p.cur.x != p.start.x or p.cur.y != p.start.y) p.addLine(p.cur, p.start);
        p.cur = p.start;
    }
    pub fn quadTo(p: *Path, cx: f32, cy: f32, x: f32, y: f32) void {
        const p0 = p.cur;
        const p1 = p.xform.apply(cx, cy);
        const p2 = p.xform.apply(x, y);
        const dd = @abs(p0.x - 2 * p1.x + p2.x) + @abs(p0.y - 2 * p1.y + p2.y);
        const n: u32 = @intFromFloat(std.math.clamp(@ceil(@sqrt(dd / p.tol) * 0.7), 1, 64));
        var prev = p0;
        var i: u32 = 1;
        while (i <= n) : (i += 1) {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            const mt = 1 - t;
            const q = Point{
                .x = mt * mt * p0.x + 2 * mt * t * p1.x + t * t * p2.x,
                .y = mt * mt * p0.y + 2 * mt * t * p1.y + t * t * p2.y,
            };
            p.addLine(prev, q);
            prev = q;
        }
        p.cur = p2;
    }
    pub fn cubicTo(p: *Path, c1x: f32, c1y: f32, c2x: f32, c2y: f32, x: f32, y: f32) void {
        const p0 = p.cur;
        const p1 = p.xform.apply(c1x, c1y);
        const p2 = p.xform.apply(c2x, c2y);
        const p3 = p.xform.apply(x, y);
        const dd = @max(@abs(p0.x - 2 * p1.x + p2.x) + @abs(p0.y - 2 * p1.y + p2.y), @abs(p1.x - 2 * p2.x + p3.x) + @abs(p1.y - 2 * p2.y + p3.y));
        const n: u32 = @intFromFloat(std.math.clamp(@ceil(@sqrt(dd / p.tol)), 1, 96));
        var prev = p0;
        var i: u32 = 1;
        while (i <= n) : (i += 1) {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            const mt = 1 - t;
            const a = mt * mt * mt;
            const b = 3 * mt * mt * t;
            const c = 3 * mt * t * t;
            const d = t * t * t;
            const q = Point{
                .x = a * p0.x + b * p1.x + c * p2.x + d * p3.x,
                .y = a * p0.y + b * p1.y + c * p2.y + d * p3.y,
            };
            p.addLine(prev, q);
            prev = q;
        }
        p.cur = p3;
    }
    /// Ellipse as four cubic arcs.
    pub fn ellipse(p: *Path, cx: f32, cy: f32, rx: f32, ry: f32) void {
        const k: f32 = 0.5522847;
        p.moveTo(cx + rx, cy);
        p.cubicTo(cx + rx, cy + ry * k, cx + rx * k, cy + ry, cx, cy + ry);
        p.cubicTo(cx - rx * k, cy + ry, cx - rx, cy + ry * k, cx - rx, cy);
        p.cubicTo(cx - rx, cy - ry * k, cx - rx * k, cy - ry, cx, cy - ry);
        p.cubicTo(cx + rx * k, cy - ry, cx + rx, cy - ry * k, cx + rx, cy);
        p.close();
    }
    pub fn roundRect(p: *Path, x: f32, y: f32, w: f32, h: f32, r: f32) void {
        const k: f32 = 0.5522847 * r;
        p.moveTo(x + r, y);
        p.lineTo(x + w - r, y);
        p.cubicTo(x + w - r + k, y, x + w, y + r - k, x + w, y + r);
        p.lineTo(x + w, y + h - r);
        p.cubicTo(x + w, y + h - r + k, x + w - r + k, y + h, x + w - r, y + h);
        p.lineTo(x + r, y + h);
        p.cubicTo(x + r - k, y + h, x, y + h - r + k, x, y + h - r);
        p.lineTo(x, y + r);
        p.cubicTo(x, y + r - k, x + r - k, y, x + r, y);
        p.close();
    }
};

/// A path and the accumulation buffer it is filled with (about 2.6 MB: keep
/// it in static storage).
pub const Raster = struct {
    path: Path = .{},
    accum: [(MAX_W + 2) * MAX_H]f32 = undefined,

    /// The coverage of `path` (already in mask pixels) into out[0 .. w * h],
    /// 255 = covered.
    pub fn mask(r: *Raster, out: []u8, w: u32, h: u32) Error!void {
        if (r.path.overflow) return error.PathTooComplex;
        if (w > MAX_W or h > MAX_H or out.len < @as(usize, w) * h) return error.MaskTooLarge;
        const stride = w + 2;
        const accum = r.accum[0 .. @as(usize, stride) * h];
        @memset(accum, 0);
        for (r.path.segs[0..r.path.count]) |g| segment(accum, g, stride, h);
        var y: u32 = 0;
        while (y < h) : (y += 1) {
            var acc: f32 = 0;
            const row = accum[@as(usize, y) * stride ..][0..w];
            for (row, out[@as(usize, y) * w ..][0..w]) |a, *o| {
                acc += a;
                o.* = @intFromFloat(@min(@abs(acc), 1.0) * 255 + 0.5);
            }
        }
    }
};

fn segment(accum: []f32, g: Segment, stride: u32, h: u32) void {
    const ax = g.x0;
    const ay = g.y0;
    const bx = g.x1;
    const by = g.y1;
    if (ay == by) return;
    const dir: f32 = if (ay < by) 1 else -1;
    const p0x = if (ay < by) ax else bx;
    const p0y = if (ay < by) ay else by;
    const p1x = if (ay < by) bx else ax;
    const p1y = if (ay < by) by else ay;
    const dxdy = (p1x - p0x) / (p1y - p0y);
    // (a segment too flat for its slope to be a number, or absurdly far away, covers nothing)
    if (!std.math.isFinite(dxdy) or !(@abs(p0x) < 1e7 and @abs(p1x) < 1e7 and @abs(p0y) < 1e7 and @abs(p1y) < 1e7)) return;
    var x = p0x;
    var y0: i32 = @intFromFloat(@floor(p0y));
    if (p0y < 0) {
        x -= p0y * dxdy;
        y0 = 0;
    }
    const y_end: i32 = @min(@as(i32, @intCast(h)), @as(i32, @intFromFloat(@ceil(p1y))));
    const wmax: i32 = @intCast(stride - 1);
    var yi = y0;
    while (yi < y_end) : (yi += 1) {
        const fy: f32 = @floatFromInt(yi);
        const line_start: usize = @as(usize, @intCast(yi)) * stride;
        const dy = @min(fy + 1, p1y) - @max(fy, p0y);
        const xnext = x + dxdy * dy;
        const d = dy * dir;
        const x0 = @max(@min(x, xnext), 0);
        const x1 = @max(@max(x, xnext), 0);
        const x0floor = @floor(x0);
        const x0i: i32 = @intFromFloat(x0floor);
        const x1ceil = @ceil(x1);
        const x1i: i32 = @intFromFloat(x1ceil);
        if (x0i >= wmax) {
            x = xnext;
            continue;
        }
        if (x1i <= x0i + 1) {
            const xmf = 0.5 * (x0 + x1) - x0floor;
            accum[line_start + @as(usize, @intCast(x0i))] += d - d * xmf;
            if (x0i + 1 <= wmax) accum[line_start + @as(usize, @intCast(x0i + 1))] += d * xmf;
        } else {
            const s = 1 / (x1 - x0);
            const x0f = x0 - x0floor;
            const a0 = 0.5 * s * (1 - x0f) * (1 - x0f);
            const x1f = x1 - x1ceil + 1;
            const am = 0.5 * s * x1f * x1f;
            accum[line_start + @as(usize, @intCast(x0i))] += d * a0;
            if (x1i == x0i + 2) {
                if (x0i + 1 <= wmax) accum[line_start + @as(usize, @intCast(x0i + 1))] += d * (1 - a0 - am);
            } else {
                const a1 = s * (1.5 - x0f);
                if (x0i + 1 <= wmax) accum[line_start + @as(usize, @intCast(x0i + 1))] += d * (a1 - a0);
                var xi = x0i + 2;
                while (xi < x1i - 1 and xi <= wmax) : (xi += 1) accum[line_start + @as(usize, @intCast(xi))] += d * s;
                const a2 = a1 + @as(f32, @floatFromInt(x1i - x0i - 3)) * s;
                if (x1i - 1 <= wmax) accum[line_start + @as(usize, @intCast(x1i - 1))] += d * (1 - a2 - am);
            }
            if (x1i <= wmax) accum[line_start + @as(usize, @intCast(x1i))] += d * am;
        }
        x = xnext;
    }
}

// ── Tests ───────────────────────────────────────────────────────────────────

var test_raster: Raster = .{};

test "a rectangle on pixel edges covers exactly its pixels; half pixels half" {
    const r = &test_raster;
    r.path.reset();
    r.path.moveTo(1, 1);
    r.path.lineTo(3.5, 1);
    r.path.lineTo(3.5, 3);
    r.path.lineTo(1, 3);
    r.path.close();
    var out: [5 * 4]u8 = undefined;
    try r.mask(&out, 5, 4);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 0, 0 }, out[0..5]);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 255, 255, 128, 0 }, out[5..10]);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 255, 255, 128, 0 }, out[10..15]);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 0, 0 }, out[15..20]);
}

test "too many segments and too large a mask are errors" {
    const r = &test_raster;
    r.path.reset();
    r.path.moveTo(0, 0);
    for (0..MAX_SEGMENTS + 1) |i| r.path.lineTo(@floatFromInt(i % 7), @floatFromInt(i % 5));
    var out: [64]u8 = undefined;
    try std.testing.expectError(error.PathTooComplex, r.mask(&out, 8, 8));
    r.path.reset();
    try std.testing.expectError(error.MaskTooLarge, r.mask(&out, 9, 8));
}
