//! vector/raster — exact-area anti-aliased polygon coverage.
//!
//! Every edge adds, to each pixel cell it crosses, the signed area it
//! covers to the cell's right within that row (and the remaining height to
//! the next cell): a running sum along a row is then the winding number at
//! each pixel, averaged over the pixel's area. Nonzero takes min(|w|, 1);
//! even-odd folds |w| into [0, 1] with period 2. The result is the exact
//! area of the pixel inside the polygon wherever the pixel holds edges of
//! one winding direction, the usual font rasteriser's accuracy.
//!
//! Edges live in the caller's slice; coverage is accumulated a band of rows
//! at a time in a float buffer the caller also gives (a band is as many rows
//! of the shape's width as fit), so a path of any size renders with fixed
//! storage. Each row's coverage goes to a sink: `sink.span(y, x0, cov)`
//! with cov[i] the coverage of pixel (x0 + i, y) in [0, 1], trimmed to the
//! row's first and last covered pixels.

const geom = @import("geom.sig");
const poly_mod = @import("poly.sig");
const Pt = geom.Pt;
const Mat = geom.Mat;
const IRect = geom.IRect;
const Poly = poly_mod.Poly;

pub const Rule = enum { nonzero, even_odd };

/// An edge in pixel space, top to bottom; `w` is +1 for an edge that ran
/// downwards and -1 for one that ran upwards.
pub const Edge = struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    w: f32,
};

pub const Raster = struct {
    edges: []Edge,
    n: u32 = 0,
    overflow: bool = false,
    bx0: f32 = geom.inf,
    by0: f32 = geom.inf,
    bx1: f32 = -geom.inf,
    by1: f32 = -geom.inf,

    pub fn init(edges: []Edge) Raster {
        return .{ .edges = edges };
    }

    pub fn reset(r: *Raster) void {
        r.n = 0;
        r.overflow = false;
        r.bx0 = geom.inf;
        r.by0 = geom.inf;
        r.bx1 = -geom.inf;
        r.by1 = -geom.inf;
    }

    /// The pixels the edges touch.
    pub fn bounds(r: *const Raster) IRect {
        if (r.n == 0) return .{};
        return IRect.around(.{ .x0 = r.bx0, .y0 = r.by0, .x1 = r.bx1, .y1 = r.by1 });
    }

    /// An edge from a to b, in pixels.
    pub fn line(r: *Raster, a: Pt, b: Pt) void {
        if (a.y == b.y) return;
        if (!(a.x == a.x and a.y == a.y and b.x == b.x and b.y == b.y)) return;
        if (@abs(a.x) > 1e7 or @abs(a.y) > 1e7 or @abs(b.x) > 1e7 or @abs(b.y) > 1e7) return;
        if (r.n >= r.edges.len) {
            r.overflow = true;
            return;
        }
        r.edges[r.n] = if (a.y < b.y)
            .{ .x0 = a.x, .y0 = a.y, .x1 = b.x, .y1 = b.y, .w = 1 }
        else
            .{ .x0 = b.x, .y0 = b.y, .x1 = a.x, .y1 = a.y, .w = -1 };
        r.n += 1;
        r.bx0 = @min(r.bx0, @min(a.x, b.x));
        r.bx1 = @max(r.bx1, @max(a.x, b.x));
        r.by0 = @min(r.by0, @min(a.y, b.y));
        r.by1 = @max(r.by1, @max(a.y, b.y));
    }

    /// Every contour of `p` through `m`, each closed.
    pub fn addPoly(r: *Raster, p: *const Poly, m: Mat) void {
        var i: usize = 0;
        while (i < p.ncont) : (i += 1) r.addPolygon(p.contour(i), m, false);
    }

    /// A closed polygon through `m`. With `positive`, its winding is made
    /// positive whichever way round it runs (pieces of a stroke, which must
    /// all add up under the nonzero rule).
    pub fn addPolygon(r: *Raster, pts: []const Pt, m: Mat, positive: bool) void {
        if (pts.len < 2) return;
        var flip = false;
        if (positive) {
            var area: f32 = 0;
            var prev = pts[pts.len - 1];
            for (pts) |q| {
                area += prev.cross(q);
                prev = q;
            }
            // Through m the orientation flips if det < 0.
            if (m.det() < 0) area = -area;
            flip = area < 0;
        }
        var prev = m.apply(pts[pts.len - 1]);
        for (pts) |q| {
            const t = m.apply(q);
            if (flip) r.line(t, prev) else r.line(prev, t);
            prev = t;
        }
    }

    /// Coverage of every pixel in `clip`, by rule, to `sink`. `acc` holds
    /// the band (at least the clipped width + 2 floats).
    pub fn fill(r: *const Raster, rule: Rule, clip: IRect, acc: []f32, sink: anytype) void {
        if (r.n == 0) return;
        const box = r.bounds().meet(clip);
        if (box.empty()) return;
        const bw: usize = @intCast(box.x1 - box.x0);
        const stride = bw + 2;
        if (acc.len < stride) return;
        const total_rows: usize = @intCast(box.y1 - box.y0);
        const band_rows = @min(acc.len / stride, total_rows);
        const fx0: f32 = @floatFromInt(box.x0);
        var y0: i32 = box.y0;
        while (y0 < box.y1) {
            const y1 = @min(box.y1, y0 + @as(i32, @intCast(band_rows)));
            const rows: usize = @intCast(y1 - y0);
            const band = acc[0 .. rows * stride];
            @memset(band, 0);
            const fy0: f32 = @floatFromInt(y0);
            const fy1: f32 = @floatFromInt(y1);
            for (r.edges[0..r.n]) |e| {
                if (e.y1 <= fy0 or e.y0 >= fy1) continue;
                accumulate(band, stride, bw, e, fx0, fy0, fy1);
            }
            var row: usize = 0;
            while (row < rows) : (row += 1) {
                const cells = band[row * stride ..][0..bw];
                var s: f32 = 0;
                var first: usize = bw;
                var last: usize = 0;
                for (cells, 0..) |*c, i| {
                    s += c.*;
                    var v = @abs(s);
                    if (rule == .nonzero) {
                        v = @min(v, 1);
                    } else {
                        v = v - 2 * @floor(v * 0.5);
                        if (v > 1) v = 2 - v;
                    }
                    if (v < 1.0 / 2048.0) v = 0;
                    c.* = v;
                    if (v != 0) {
                        if (first == bw) first = i;
                        last = i;
                    }
                }
                if (first < bw) sink.span(y0 + @as(i32, @intCast(row)), box.x0 + @as(i32, @intCast(first)), cells[first .. last + 1]);
            }
            y0 = y1;
        }
    }
};

/// Adds edge `e`'s area to the band's cells (rows fy0..fy1, columns from fx0,
/// `bw` wide; x outside is clamped to the band's sides, which keeps the
/// winding of every pixel to their right).
fn accumulate(band: []f32, stride: usize, bw: usize, e: Edge, fx0: f32, fy0: f32, fy1: f32) void {
    const dxdy = (e.x1 - e.x0) / (e.y1 - e.y0);
    const ys = @max(e.y0, fy0);
    const ye = @min(e.y1, fy1);
    var x = e.x0 + (ys - e.y0) * dxdy - fx0;
    var y = ys;
    const fbw: f32 = @floatFromInt(bw);
    while (y < ye) {
        const yfl = @floor(y);
        const ynext = @min(yfl + 1, ye);
        const dy = ynext - y;
        const xnext = x + dxdy * dy;
        const d = dy * e.w;
        const row: usize = @intFromFloat(yfl - fy0);
        const line = band[row * stride ..][0..stride];
        var xa = @min(@max(x, 0), fbw);
        var xb = @min(@max(xnext, 0), fbw);
        if (xa > xb) {
            const t = xa;
            xa = xb;
            xb = t;
        }
        const x0f = @floor(xa);
        const x0i: usize = @intFromFloat(x0f);
        const x1c = @ceil(xb);
        const x1i: usize = @intFromFloat(x1c);
        if (x1i <= x0i + 1) {
            // Within one cell: the trapezoid's area left of the mid x.
            const xmf = 0.5 * (xa + xb) - x0f;
            line[x0i] += d - d * xmf;
            line[x0i + 1] += d * xmf;
        } else {
            const s = 1 / (xb - xa);
            const x0r = xa - x0f;
            const a0 = 0.5 * s * (1 - x0r) * (1 - x0r);
            const x1r = xb - x1c + 1;
            const am = 0.5 * s * x1r * x1r;
            line[x0i] += d * a0;
            if (x1i == x0i + 2) {
                line[x0i + 1] += d * (1 - a0 - am);
            } else {
                const a1 = s * (1.5 - x0r);
                line[x0i + 1] += d * (a1 - a0);
                var xi = x0i + 2;
                while (xi < x1i - 1) : (xi += 1) line[xi] += d * s;
                const a2 = a1 + @as(f32, @floatFromInt(x1i - x0i - 3)) * s;
                line[x1i - 1] += d * (1 - a2 - am);
            }
            line[x1i] += d * am;
        }
        x = xnext;
        y = ynext;
    }
}

// ── Tests ──────────────────────────────────────────────────────────

const testing = @import("std").testing;

/// Collects coverage into a small image for tests.
pub const TestSink = struct {
    w: usize,
    h: usize,
    px: []f32,
    pub fn span(s: *TestSink, y: i32, x0: i32, cov: []const f32) void {
        if (y < 0 or y >= s.h) return;
        for (cov, 0..) |c, i| {
            const x = x0 + @as(i32, @intCast(i));
            if (x < 0 or x >= s.w) continue;
            s.px[@as(usize, @intCast(y)) * s.w + @as(usize, @intCast(x))] = c;
        }
    }
    pub fn sum(s: *const TestSink) f64 {
        var t: f64 = 0;
        for (s.px) |v| t += v;
        return t;
    }
};

fn testRaster(comptime n: usize) type {
    return struct {
        edges: [n]Edge = undefined,
        acc: [4096]f32 = undefined,
        px: [64 * 64]f32 = [_]f32{0} ** (64 * 64),
    };
}

test "coverage sums to the polygon's exact area" {
    var st = testRaster(64){};
    var r = Raster.init(&st.edges);
    // A triangle with irrational slopes: area 0.5 * 37.3 * 21.7.
    const tri = [_]Pt{ .{ .x = 3.3, .y = 4.1 }, .{ .x = 40.6, .y = 9.7 }, .{ .x = 17.2, .y = 25.8 } };
    r.addPolygon(&tri, .{}, false);
    var sink = TestSink{ .w = 64, .h = 64, .px = &st.px };
    r.fill(.nonzero, IRect.wh(64, 64), &st.acc, &sink);
    const area = 0.5 * @abs((tri[1].x - tri[0].x) * (tri[2].y - tri[0].y) - (tri[2].x - tri[0].x) * (tri[1].y - tri[0].y));
    try testing.expectApproxEqAbs(@as(f64, area), sink.sum(), 1e-3);
    // A pixel fully inside is 1; a pixel half covered by an axis edge is 0.5.
    try testing.expectApproxEqAbs(@as(f32, 1), st.px[12 * 64 + 20], 1e-5);
}

test "a pixel cut by a straight edge gets the trapezoid's area" {
    var st = testRaster(64){};
    var r = Raster.init(&st.edges);
    // x from 2 to 6.5, y from 1 to 5: the column at x=6 is half covered.
    const box = [_]Pt{ .{ .x = 2, .y = 1 }, .{ .x = 6.5, .y = 1 }, .{ .x = 6.5, .y = 5 }, .{ .x = 2, .y = 5 } };
    r.addPolygon(&box, .{}, false);
    var sink = TestSink{ .w = 64, .h = 64, .px = &st.px };
    r.fill(.nonzero, IRect.wh(64, 64), &st.acc, &sink);
    try testing.expectApproxEqAbs(@as(f32, 0.5), st.px[2 * 64 + 6], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1), st.px[2 * 64 + 5], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0), st.px[2 * 64 + 7], 1e-5);
    // A diagonal through a cell's corners leaves it half covered.
    r.reset();
    @memset(&st.px, 0);
    const tri = [_]Pt{ .{ .x = 0, .y = 0 }, .{ .x = 8, .y = 8 }, .{ .x = 0, .y = 8 } };
    r.addPolygon(&tri, .{}, false);
    r.fill(.nonzero, IRect.wh(64, 64), &st.acc, &sink);
    try testing.expectApproxEqAbs(@as(f32, 0.5), st.px[3 * 64 + 3], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1), st.px[3 * 64 + 2], 1e-5);
}

test "nonzero fills a doubly wound square, even-odd leaves the hole" {
    var st = testRaster(64){};
    var r = Raster.init(&st.edges);
    const outer = [_]Pt{ .{ .x = 0, .y = 0 }, .{ .x = 20, .y = 0 }, .{ .x = 20, .y = 20 }, .{ .x = 0, .y = 20 } };
    const inner = [_]Pt{ .{ .x = 5, .y = 5 }, .{ .x = 15, .y = 5 }, .{ .x = 15, .y = 15 }, .{ .x = 5, .y = 15 } };
    r.addPolygon(&outer, .{}, false);
    r.addPolygon(&inner, .{}, false);
    var sink = TestSink{ .w = 64, .h = 64, .px = &st.px };
    r.fill(.nonzero, IRect.wh(64, 64), &st.acc, &sink);
    try testing.expectApproxEqAbs(@as(f64, 400), sink.sum(), 1e-3);
    @memset(&st.px, 0);
    r.fill(.even_odd, IRect.wh(64, 64), &st.acc, &sink);
    try testing.expectApproxEqAbs(@as(f64, 300), sink.sum(), 1e-3);
}

test "bands of few rows give the same coverage as one band" {
    var st = testRaster(256){};
    var r = Raster.init(&st.edges);
    var pts: [256]Pt = undefined;
    var cs: [2]poly_mod.Contour = undefined;
    var p = Poly.init(&pts, &cs);
    p.tol = 0.02;
    p.ellipse(.{ .x = 20.3, .y = 19.6 }, 15.2, 11.7);
    r.addPoly(&p, .{});
    var sink = TestSink{ .w = 64, .h = 64, .px = &st.px };
    r.fill(.nonzero, IRect.wh(64, 64), st.acc[0..34 * 3], &sink);
    const a = sink.sum();
    @memset(&st.px, 0);
    r.fill(.nonzero, IRect.wh(64, 64), &st.acc, &sink);
    try testing.expectApproxEqAbs(a, sink.sum(), 1e-3);
    // The ellipse's area, less what the chords cut off.
    try testing.expectApproxEqAbs(@as(f64, geom.pi * 15.2 * 11.7), a, 0.6);
}

test "clipping keeps the winding of pixels right of the clip" {
    var st = testRaster(64){};
    var r = Raster.init(&st.edges);
    const box = [_]Pt{ .{ .x = -10, .y = 2 }, .{ .x = 10.5, .y = 2 }, .{ .x = 10.5, .y = 4 }, .{ .x = -10, .y = 4 } };
    r.addPolygon(&box, .{}, false);
    var sink = TestSink{ .w = 64, .h = 64, .px = &st.px };
    r.fill(.nonzero, .{ .x0 = 4, .y0 = 0, .x1 = 64, .y1 = 64 }, &st.acc, &sink);
    try testing.expectApproxEqAbs(@as(f64, 6.5 * 2), sink.sum(), 1e-4);
}
