//! Rendering tests for @zpm/svg: small documents drawn and their pixels
//! checked against values worked out by hand.

const svg = @import("svg.sig");
const testing = @import("std").testing;

var scratch: [6 << 20]u8 = undefined;
var pixels: [64 * 64 * 4]u8 = undefined;

const Img = struct {
    w: u32,
    h: u32,
    fn at(im: Img, x: u32, y: u32) [4]u8 {
        return pixels[(y * im.w + x) * 4 ..][0..4].*;
    }
    /// The sum of alpha over the image, in pixels.
    fn coverage(im: Img) f64 {
        var s: f64 = 0;
        var i: usize = 3;
        while (i < im.w * im.h * 4) : (i += 4) s += @as(f64, @floatFromInt(pixels[i])) / 255.0;
        return s;
    }
};

fn draw(src: []const u8, w: u32, h: u32, opts: svg.Options) !Img {
    @memset(pixels[0 .. w * h * 4], 0);
    const st = try svg.render(src, .{ .px = pixels[0 .. w * h * 4], .width = w, .height = h, .stride = w * 4 }, opts, &scratch);
    try testing.expect(!st.truncated);
    try testing.expectEqual(@as(u32, 0), st.effects_skipped);
    return .{ .w = w, .h = h };
}

fn expectPx(im: Img, x: u32, y: u32, bgra: [4]u8, tol: u8) !void {
    const p = im.at(x, y);
    for (0..4) |i| {
        const d = if (p[i] > bgra[i]) p[i] - bgra[i] else bgra[i] - p[i];
        if (d > tol) {
            @import("std").debug.print("pixel ({d},{d}) = {any}, wanted {any}\n", .{ x, y, p, bgra });
            return error.TestUnexpectedPixel;
        }
    }
}

test "a rect fills exactly its pixels, scaled by the viewBox" {
    const im = try draw(
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 8 8"><rect x="2" y="2" width="4" height="2" fill="#ff0000"/></svg>
    , 32, 32, .{});
    try expectPx(im, 12, 10, .{ 0, 0, 255, 255 }, 0);
    try expectPx(im, 7, 10, .{ 0, 0, 0, 0 }, 0);
    try expectPx(im, 24, 10, .{ 0, 0, 0, 0 }, 0);
    try testing.expectApproxEqAbs(@as(f64, 16 * 8), im.coverage(), 1e-6);
}

test "a circle's coverage is its area; a half-pixel edge is half covered" {
    const im = try draw(
        \\<svg viewBox="0 0 64 64"><circle cx="32" cy="32" r="20" fill="blue"/><rect x="0.5" y="60" width="2" height="1" fill="blue"/></svg>
    , 64, 64, .{});
    try testing.expectApproxEqAbs(@as(f64, 3.14159265 * 400 + 2), im.coverage(), 0.5);
    try expectPx(im, 0, 60, .{ 128, 0, 0, 128 }, 1);
    try expectPx(im, 1, 60, .{ 255, 0, 0, 255 }, 0);
}

test "CSS classes, ids, !important and the style attribute cascade" {
    const im = try draw(
        \\<svg viewBox="0 0 4 1"><style>.a{fill:red} #b{fill:lime} rect{fill:blue !important}
        \\ .c{fill:yellow}</style>
        \\<path class="a" d="M0 0h1v1H0z"/><path id="b" class="a" d="M1 0h1v1H1z"/>
        \\<rect x="2" width="1" height="1" style="fill:black"/><path class="c" style="fill:#00f" d="M3 0h1v1H3z"/></svg>
    , 4, 1, .{});
    try expectPx(im, 0, 0, .{ 0, 0, 255, 255 }, 0);
    try expectPx(im, 1, 0, .{ 0, 255, 0, 255 }, 0);
    try expectPx(im, 2, 0, .{ 255, 0, 0, 255 }, 0);
    try expectPx(im, 3, 0, .{ 255, 0, 0, 255 }, 0);
}

test "group opacity composites the group once" {
    const im = try draw(
        \\<svg viewBox="0 0 4 1"><g opacity="0.5"><rect width="3" height="1" fill="red"/><rect x="1" width="3" height="1" fill="red"/></g></svg>
    , 4, 1, .{});
    // The overlap is as transparent as the rest: one layer at 50%.
    try expectPx(im, 0, 0, .{ 0, 0, 128, 128 }, 1);
    try expectPx(im, 1, 0, .{ 0, 0, 128, 128 }, 1);
    try expectPx(im, 3, 0, .{ 0, 0, 128, 128 }, 1);
}

test "clip-path, clip-rule and objectBoundingBox clips" {
    const im = try draw(
        \\<svg viewBox="0 0 8 8"><defs>
        \\<clipPath id="c"><rect width="4" height="8"/></clipPath>
        \\<clipPath id="o" clipPathUnits="objectBoundingBox"><rect y="0.5" width="1" height="0.5"/></clipPath></defs>
        \\<rect width="8" height="4" fill="red" clip-path="url(#c)"/>
        \\<rect y="4" width="8" height="4" fill="blue" clip-path="url(#o)"/></svg>
    , 8, 8, .{});
    try expectPx(im, 1, 1, .{ 0, 0, 255, 255 }, 0);
    try expectPx(im, 5, 1, .{ 0, 0, 0, 0 }, 0);
    try expectPx(im, 5, 4, .{ 0, 0, 0, 0 }, 0);
    try expectPx(im, 5, 7, .{ 255, 0, 0, 255 }, 0);
}

test "a luminance mask scales alpha by the mask's brightness" {
    const im = try draw(
        \\<svg viewBox="0 0 4 1"><mask id="m" maskUnits="userSpaceOnUse" x="0" y="0" width="4" height="1">
        \\<rect width="2" height="1" fill="white"/><rect x="2" width="1" height="1" fill="#808080"/></mask>
        \\<rect width="4" height="1" fill="red" mask="url(#m)"/></svg>
    , 4, 1, .{});
    try expectPx(im, 0, 0, .{ 0, 0, 255, 255 }, 0);
    try expectPx(im, 2, 0, .{ 0, 0, 128, 128 }, 1);
    try expectPx(im, 3, 0, .{ 0, 0, 0, 0 }, 0);
}

test "linear gradients interpolate between stops, in bbox units by default" {
    const im = try draw(
        \\<svg viewBox="0 0 256 1"><linearGradient id="g"><stop offset="0" stop-color="black"/>
        \\<stop offset="1" stop-color="white"/></linearGradient><rect width="256" height="1" fill="url(#g)"/></svg>
    , 256, 1, .{});
    try expectPx(im, 0, 0, .{ 0, 0, 0, 255 }, 1);
    try expectPx(im, 128, 0, .{ 128, 128, 128, 255 }, 2);
    try expectPx(im, 255, 0, .{ 255, 255, 255, 255 }, 1);
}

test "strokes: width, caps and dashes" {
    const im = try draw(
        \\<svg viewBox="0 0 32 8"><path d="M4 2H28" stroke="red" stroke-width="2" stroke-linecap="square"/>
        \\<path d="M4 6H28" stroke="blue" stroke-width="2" stroke-dasharray="4 4"/></svg>
    , 32, 8, .{});
    try expectPx(im, 3, 1, .{ 0, 0, 255, 255 }, 0);
    try expectPx(im, 3, 2, .{ 0, 0, 255, 255 }, 0);
    try expectPx(im, 2, 2, .{ 0, 0, 0, 0 }, 0);
    try expectPx(im, 5, 5, .{ 255, 0, 0, 255 }, 0);
    try expectPx(im, 9, 5, .{ 0, 0, 0, 0 }, 0);
    try expectPx(im, 13, 6, .{ 255, 0, 0, 255 }, 0);
    // Total: (24+2) x 2 red, 3 dashes of 4 x 2 blue.
    try testing.expectApproxEqAbs(@as(f64, 52 + 24), im.coverage(), 1e-3);
}

test "use, symbol and currentColor" {
    const im = try draw(
        \\<svg viewBox="0 0 8 4" color="lime"><defs><symbol id="s" viewBox="0 0 2 2"><rect width="1" height="2" fill="currentColor"/></symbol>
        \\<rect id="r" width="1" height="1"/></defs>
        \\<use href="#s" width="4" height="4"/><use xlink:href="#r" x="6" y="1" fill="blue"/></svg>
    , 8, 4, .{});
    try expectPx(im, 1, 3, .{ 0, 255, 0, 255 }, 0);
    try expectPx(im, 2, 3, .{ 0, 0, 0, 0 }, 0);
    try expectPx(im, 6, 1, .{ 255, 0, 0, 255 }, 0);
    try expectPx(im, 6, 0, .{ 0, 0, 0, 0 }, 0);
}

test "a symbol SVG fills its layers in the current colour and clears behind" {
    const src =
        \\<svg version="1.1" viewBox="0 0 8 4"><defs><style>.monochrome-1{opacity:0.0;-sfsymbols-clear-behind:true;}</style></defs>
        \\<g id="s"><path class="monochrome-0 multicolor-0:tintColor hierarchical-0:primary" d="M0 0h8v4H0z" fill="none" stroke="black" stroke-width="0.085"/>
        \\<path class="monochrome-1 multicolor-1:tintColor hierarchical-1:primary" d="M2 0h2v4H2z" fill="none" stroke="black" stroke-width="0.085"/>
        \\<path class="monochrome-2 multicolor-2:systemGreenColor hierarchical-2:secondary" d="M6 0h2v4H6z" fill="none"/></g></svg>
    ;
    var im = try draw(src, 8, 4, .{ .current_color = .{ .r = 0, .g = 0, .b = 1 } });
    try expectPx(im, 0, 1, .{ 255, 0, 0, 255 }, 0);
    try expectPx(im, 2, 1, .{ 0, 0, 0, 0 }, 0);
    try expectPx(im, 7, 1, .{ 255, 0, 0, 255 }, 0);
    im = try draw(src, 8, 4, .{ .current_color = .{ .r = 0, .g = 0, .b = 1 }, .symbol_mode = .hierarchical });
    try expectPx(im, 7, 1, .{ 255, 0, 0, 255 }, 0);
    try expectPx(im, 0, 1, .{ 255, 0, 0, 255 }, 0);
    im = try draw(src, 8, 4, .{ .current_color = .{ .r = 0, .g = 0, .b = 1 }, .symbol_mode = .multicolor });
    try expectPx(im, 7, 1, .{ 0x59, 0xC7, 0x34, 255 }, 0);
}

test "a template renders every pixel in the current colour" {
    const im = try draw(
        \\<svg viewBox="0 0 2 1"><rect width="1" height="1" fill="red"/><rect x="1" width="1" height="1" fill="lime" fill-opacity="0.5"/></svg>
    , 2, 1, .{ .template = true, .current_color = .{ .r = 0, .g = 0, .b = 1 } });
    try expectPx(im, 0, 0, .{ 255, 0, 0, 255 }, 0);
    try expectPx(im, 1, 0, .{ 128, 0, 0, 128 }, 1);
}

test "patterns tile their content over the shape" {
    const im = try draw(
        \\<svg viewBox="0 0 8 2"><pattern id="p" patternUnits="userSpaceOnUse" width="2" height="2">
        \\<rect width="1" height="2" fill="red"/></pattern><rect width="8" height="2" fill="url(#p)"/></svg>
    , 8, 2, .{});
    try expectPx(im, 0, 0, .{ 0, 0, 255, 255 }, 0);
    try expectPx(im, 1, 0, .{ 0, 0, 0, 0 }, 0);
    try expectPx(im, 6, 1, .{ 0, 0, 255, 255 }, 0);
    try expectPx(im, 7, 1, .{ 0, 0, 0, 0 }, 0);
}

test "an embedded PNG is decoded and placed" {
    // 2 x 1 RGBA: opaque red, then blue at alpha 128.
    const im = try draw(
        \\<svg viewBox="0 0 2 1"><image width="2" height="1" image-rendering="pixelated" href="data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAADklEQVR4nGP4z8AAQg0AD3oDfnfpf5cAAAAASUVORK5CYII="/></svg>
    , 2, 1, .{});
    try expectPx(im, 0, 0, .{ 0, 0, 255, 255 }, 0);
    try expectPx(im, 1, 0, .{ 128, 0, 0, 128 }, 1);
}

test "intrinsic size from width, height and viewBox" {
    var storage: [4096]u8 = undefined;
    const a = try svg.Document.parse("<svg width=\"88\" height=\"44\" viewBox=\"0 0 8 4\"/>", &storage);
    try testing.expectEqual(svg.Size{ .w = 88, .h = 44 }, a.size());
    const b = try svg.Document.parse("<svg viewBox=\"0 0 14.5 13\"/>", &storage);
    try testing.expectEqual(svg.Size{ .w = 14.5, .h = 13 }, b.size());
    const c = try svg.Document.parse("<svg width=\"30\" viewBox=\"0 0 10 5\"/>", &storage);
    try testing.expectEqual(svg.Size{ .w = 30, .h = 15 }, c.size());
}

test "every prefix of a document renders or fails cleanly" {
    const src =
        \\<?xml version="1.0"?><svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><style>.a{fill:url(#g) red;stroke:#0f0}</style>
        \\<defs><linearGradient id="g" x2="0" y2="1" spreadMethod="reflect"><stop offset="0.2" stop-color="hsl(10,50%,50%)"/><stop offset="80%" stop-color="color(display-p3 0 1 0)"/></linearGradient>
        \\<radialGradient id="r" href="#g" fx="0.2" fr="0.1"/><clipPath id="c"><circle cx="8" cy="8" r="7"/><use href="#p"/></clipPath>
        \\<mask id="m"><rect width="16" height="16" fill="white" opacity=".5"/></mask><pattern id="t" width=".25" height=".25"><rect width="2" height="2" fill="url(#r)"/></pattern></defs>
        \\<g clip-path="url(#c)" mask="url(#m)" opacity="0.7" style="mix-blend-mode:multiply"><path id="p" class="a" d="M1 1c3 -2 6 2 9 0s4 5 4 5q1 1 0 4t-3 3a3 2 30 1 1 -6 -3zM4 4h2v2h-2z" stroke-dasharray="1 .5" stroke-linejoin="round"/>
        \\<rect x="2" y="9" width="10" height="5" rx="2" fill="url(#t)" stroke="url(#r)" stroke-width="0.5" paint-order="stroke"/>
        \\<polyline points="1,15 4,12 7,15 10,12" stroke="currentColor" fill="none" stroke-linecap="round" vector-effect="non-scaling-stroke"/></g></svg>
    ;
    var n: usize = 0;
    while (n <= src.len) : (n += 1) {
        @memset(pixels[0 .. 16 * 16 * 4], 0);
        _ = svg.render(src[0..n], .{ .px = pixels[0 .. 16 * 16 * 4], .width = 16, .height = 16, .stride = 64 }, .{}, &scratch) catch continue;
    }
    // The whole document draws something.
    const im = try draw(src, 16, 16, .{});
    try testing.expect(im.coverage() > 10);
}
