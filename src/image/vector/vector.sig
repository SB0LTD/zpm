//! @zpm/vector — an allocator-free 2-D vector rasteriser.
//!
//! Layer 0: pure computation, no allocator, no platform dependencies.
//!
//! - `Poly`: paths (lines, quadratic and cubic Béziers, SVG arcs, ellipses)
//!   flattened to polylines within a tolerance, in the caller's storage.
//! - `Raster`: exact-area anti-aliased coverage of polygons, nonzero and
//!   even-odd, banded through a fixed float buffer.
//! - `stroke`: strokes with butt/round/square caps, miter/miter-clip/
//!   round/bevel joins, a miter limit and dashes, as nonzero pieces.
//! - `Painter`, `composite`, `Mask`: solid, linear and radial gradient and
//!   image paints, opacity, A8 clip masks, luminance masks and blend modes
//!   into premultiplied BGRA8.
//!
//! Drawing a path: flatten it into a `Poly` (with `setTolerance` for the
//! transform it will be drawn through), add it to a `Raster` (`addPoly`,
//! or `stroke`), then `fill` with a `Painter` as the sink.

pub const geom = @import("geom.sig");
pub const poly = @import("poly.sig");
pub const raster = @import("raster.sig");
pub const stroke_mod = @import("stroke.sig");
pub const paint = @import("paint.sig");

pub const Pt = geom.Pt;
pub const Mat = geom.Mat;
pub const Rect = geom.Rect;
pub const IRect = geom.IRect;
pub const Poly = poly.Poly;
pub const Contour = poly.Contour;
pub const Raster = raster.Raster;
pub const Edge = raster.Edge;
pub const Rule = raster.Rule;
pub const Stroke = stroke_mod.Style;
pub const Cap = stroke_mod.Cap;
pub const Join = stroke_mod.Join;
pub const stroke = stroke_mod.stroke;
pub const Color = paint.Color;
pub const rgba = paint.rgba;
pub const Canvas = paint.Canvas;
pub const Mask = paint.Mask;
pub const Gradient = paint.Gradient;
pub const Stop = paint.Stop;
pub const Spread = paint.Spread;
pub const Image = paint.Image;
pub const Paint = paint.Paint;
pub const Blend = paint.Blend;
pub const Painter = paint.Painter;
pub const MaskWriter = paint.MaskWriter;
pub const composite = paint.composite;
pub const luminance = paint.luminance;
pub const alphaMask = paint.alphaMask;
pub const tint = paint.tint;

test {
    _ = geom;
    _ = poly;
    _ = raster;
    _ = stroke_mod;
    _ = paint;
}

const testing = @import("std").testing;

test "a filled and stroked circle lands in premultiplied BGRA pixels" {
    var pts: [1024]Pt = undefined;
    var cs: [4]Contour = undefined;
    var edges: [2048]Edge = undefined;
    var acc: [1024]f32 = undefined;
    var px = [_]u8{0} ** (32 * 32 * 4);
    var cv = Canvas.init(&px, 32, 32, 32 * 4);
    var p = Poly.init(&pts, &cs);
    const m = Mat.scaling(2, 2);
    p.setTolerance(m, 0.1);
    p.ellipse(.{ .x = 8, .y = 8 }, 6, 6);
    var r = Raster.init(&edges);
    r.addPoly(&p, m);
    var painter = Painter{ .canvas = &cv, .paint = .{ .solid = rgba(0, 0, 1, 1) } };
    r.fill(.nonzero, cv.bounds(), &acc, &painter);
    // The centre is opaque blue; a corner is untouched.
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, px[(16 * 32 + 16) * 4 ..][0..4]);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, px[0..4]);
    // The total alpha is the disc's area (radius 12 pixels).
    var sum: f64 = 0;
    var i: usize = 3;
    while (i < px.len) : (i += 4) sum += @as(f64, @floatFromInt(px[i])) / 255.0;
    try testing.expectApproxEqAbs(@as(f64, geom.pi * 144), sum, 1.0);
    // A 2-unit red stroke around it (4 px once scaled): ring area 2*pi*12*4.
    @memset(&px, 0);
    r.reset();
    stroke(&p, .{ .width = 2 }, m, 0.1, &r);
    painter.paint = .{ .solid = rgba(1, 0, 0, 1) };
    r.fill(.nonzero, cv.bounds(), &acc, &painter);
    sum = 0;
    i = 3;
    while (i < px.len) : (i += 4) sum += @as(f64, @floatFromInt(px[i])) / 255.0;
    // Joins tile without overlap: within 0.2% (chords and 8-bit alpha).
    try testing.expectApproxEqAbs(@as(f64, 2 * geom.pi * 12 * 4), sum, 0.6);
}
