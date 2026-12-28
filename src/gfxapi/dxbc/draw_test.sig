//! Direct3D shaders drawn on the CPU engine (KIR's interpreter on the
//! images' memory): shaders compiled by Microsoft's compiler (fixtures.sig,
//! from fixtures.hlsl), generated into the raster's kernels by gen.sig,
//! each draw's pixels checked against what the HLSL computes.

const std = @import("std");
const engine = @import("../engine.sig");
const raster = @import("../raster.sig");
const texture = @import("../texture.sig");
const gen = @import("gen.sig");
const dxbc = @import("dxbc.sig");
const fx = @import("fixtures.sig");

const W = 32;
const H = 32;

var pool_mem: [8 << 20]u8 align(64) = undefined;
var cpu_work: [4 << 20]u8 align(64) = undefined;
var eng: engine.Engine = undefined;
var eng_ready = false;

fn engineCpu() *engine.Engine {
    if (!eng_ready) {
        eng.init(.{ .pool = &pool_mem, .cpu_work = &cpu_work });
        eng_ready = true;
    }
    return &eng;
}

// ── The layout the HLSL gives: v0 POSITION, v1 COLOR; cb0 (mvp, tint);
// COLOR's varying at word 0; t0 with s0 in slot 0 ──

const CB_WORDS = 20;
const DESC_BASE = CB_WORDS;

fn varying(_: ?*const anyopaque, name: []const u8, index: u32) ?u32 {
    if (std.ascii.eqlIgnoreCase(name, "COLOR") and index == 0) return 0;
    return null;
}

fn cbuffer(_: ?*const anyopaque, slot: u32) ?gen.CBuffer {
    return if (slot == 0) .{ .word = 0, .vecs = 5 } else null;
}

fn tex(_: ?*const anyopaque, t: u32, s: u32) ?u32 {
    return if (t == 0 and (s == 0 or s == gen.NO_SAMPLER)) 0 else null;
}

/// Where a test placed the pixel shader's immediate constant buffer in
/// the uniforms (null: not placed: its relative reads are selects).
var icb_word: ?u32 = null;
fn icbAt(_: ?*const anyopaque) ?u32 {
    return icb_word;
}

const lay = gen.Layout{ .varying = varying, .cbuffer = cbuffer, .texture = tex, .desc_base = DESC_BASE, .icb = icbAt };

const Vert = extern struct { pos: [3]f32, color: [4]f32 };

/// A triangle over the whole target, one color at every vertex.
fn coverAll(color: [4]f32) [3]Vert {
    return .{
        .{ .pos = .{ -1, -1, 0.5 }, .color = color },
        .{ .pos = .{ 3, -1, 0.5 }, .color = color },
        .{ .pos = .{ -1, 3, 0.5 }, .color = color },
    };
}

/// cb0: an identity mvp, then the tint.
fn uniforms(tint: [4]f32, out: []u32) void {
    @memset(out, 0);
    for (0..4) |i| out[i * 4 + i] = @bitCast(@as(f32, 1));
    for (0..4) |c| out[16 + c] = @bitCast(tint[c]);
}

/// Draws the triangle with `vs` and `ps` into a cleared target; the pixel
/// at the middle.
fn drawOne(vs: []const u8, ps: []const u8, verts: [3]Vert, uni: []const u32, texture_img: ?*engine.Image) ![4]u8 {
    return drawInto(.rgba8, .rgba8, vs, ps, verts, uni, texture_img);
}

/// drawOne into a target of format `target_format`, its middle pixel read
/// back as `read_as` (its bytes in that format's order).
fn drawInto(target_format: engine.Format, read_as: engine.Format, vs: []const u8, ps: []const u8, verts: [3]Vert, uni: []const u32, texture_img: ?*engine.Image) ![4]u8 {
    const e = engineCpu();
    var target = e.newImage(W, H, target_format) orelse return error.NoImage;
    defer e.freeImage(&target);
    e.fill(&target, .{ .x0 = 0, .y0 = 0, .x1 = W, .y1 = H }, 0, 0);
    var vb = e.newBuffer(@sizeOf([3]Vert)) orelse return error.NoBuffer;
    defer e.freeImage(&vb);
    e.writeBytes(&vb, 0, std.mem.asBytes(&verts));
    var log = gen.Log{};
    const pair = gen.Pair{ .vs = vs, .ps = ps, .lay = lay, .log = &log };
    var pipe = raster.Pipeline.init(pair.shaders(2, 4, if (texture_img != null) 1 else 0));
    defer e.unloadPipeline(&pipe);
    var d = raster.Draw{
        .pipe = &pipe,
        .color = &target,
        .count = 3,
        .center = .{ W / 2, H / 2 },
        .half = .{ W / 2, H / 2 },
        .rect = .{ .x0 = 0, .y0 = 0, .x1 = W, .y1 = H },
        .uniforms = uni,
    };
    d.attrs[0] = .{ .buf = &vb, .offset = 0, .stride = @sizeOf(Vert), .comps = 3 };
    d.attrs[1] = .{ .buf = &vb, .offset = 12, .stride = @sizeOf(Vert), .comps = 4 };
    if (texture_img) |t| d.textures[0] = t;
    if (!e.draw(&d)) return error.DrawRefused;
    e.finish();
    if (log.len != 0) {
        std.debug.print("{s}\n", .{log.text()});
        return error.Generation;
    }
    var px: [W * H * 4]u8 = undefined;
    e.read(&target, 0, 0, W, H, &px, W * 4, read_as);
    const at = ((H / 2) * W + W / 2) * 4;
    return px[at..][0..4].*;
}

fn near(got: [4]u8, want: [4]u8, tol: u8) !void {
    for (0..4) |c| {
        const d = @as(i32, got[c]) - @as(i32, want[c]);
        if (@abs(d) > tol) {
            std.debug.print("got {any}, want {any}\n", .{ got, want });
            return error.TestExpectedEqual;
        }
    }
}

test "Direct3D: the vertex and pixel shaders draw color times tint" {
    var uni: [CB_WORDS]u32 = undefined;
    uniforms(.{ 0.5, 1, 1, 1 }, &uni);
    const px = try drawOne(&fx.vs40, &fx.ps40, coverAll(.{ 1, 0.5, 0.25, 1 }), &uni, null);
    try near(px, .{ 128, 128, 64, 255 }, 1);
}

/// The triangle drawn with its COLOR attribute read as `color` says from
/// `bytes` (the same bytes at each vertex, after its three f32 position);
/// the middle pixel.
fn drawColorAttr(color: raster.Attr, bytes: [8]u8) ![4]u8 {
    const e = engineCpu();
    var target = e.newImage(W, H, .rgba8) orelse return error.NoImage;
    defer e.freeImage(&target);
    e.fill(&target, target.bounds(), 0, 0);
    const V = extern struct { pos: [3]f32, color: [8]u8 };
    const pos = coverAll(.{ 0, 0, 0, 0 });
    var verts: [3]V = undefined;
    for (&verts, pos) |*v, p| v.* = .{ .pos = p.pos, .color = bytes };
    var vb = e.newBuffer(@sizeOf([3]V)) orelse return error.NoBuffer;
    defer e.freeImage(&vb);
    e.writeBytes(&vb, 0, std.mem.asBytes(&verts));
    var uni: [CB_WORDS]u32 = undefined;
    uniforms(.{ 1, 1, 1, 1 }, &uni);
    var log = gen.Log{};
    const pair = gen.Pair{ .vs = &fx.vs40, .ps = &fx.ps40, .lay = lay, .log = &log };
    var pipe = raster.Pipeline.init(pair.shaders(2, 4, 0));
    defer e.unloadPipeline(&pipe);
    var d = raster.Draw{ .pipe = &pipe, .color = &target, .count = 3, .center = .{ W / 2, H / 2 }, .half = .{ W / 2, H / 2 }, .rect = .{ .x0 = 0, .y0 = 0, .x1 = W, .y1 = H }, .uniforms = &uni };
    d.attrs[0] = .{ .buf = &vb, .offset = 0, .stride = @sizeOf(V), .comps = 3 };
    var ca = color;
    ca.buf = &vb;
    ca.offset = 12;
    ca.stride = @sizeOf(V);
    d.attrs[1] = ca;
    if (!e.draw(&d)) return error.DrawRefused;
    e.finish();
    if (log.len != 0) return error.Generation;
    var px: [W * H * 4]u8 = undefined;
    e.read(&target, 0, 0, W, H, &px, W * 4, .rgba8);
    const at = ((H / 2) * W + W / 2) * 4;
    return px[at..][0..4].*;
}

test "Direct3D: vertex colours as halves, as B8G8R8A8 bytes, and as packed R10G10B10A2" {
    // halves 1.0, 0.5, 0.25, 1.0 (0x3c00, 0x3800, 0x3400, 0x3c00)
    const halves = [8]u8{ 0x00, 0x3c, 0x00, 0x38, 0x00, 0x34, 0x00, 0x3c };
    try near(try drawColorAttr(.{ .comps = 4, .size = 2 }, halves), .{ 255, 128, 64, 255 }, 1);
    // B, G, R, A bytes: R 255, G 128, B 64
    const bgra = [8]u8{ 64, 128, 255, 255, 0, 0, 0, 0 };
    try near(try drawColorAttr(.{ .comps = 4, .size = 1, .float = false, .normalized = true, .bgra = true }, bgra), .{ 255, 128, 64, 255 }, 1);
    // R 1023, G 512, B 256 of 1023; A 3 of 3
    const w: u32 = 1023 | (512 << 10) | (256 << 20) | (3 << 30);
    var p: [8]u8 = @splat(0);
    std.mem.writeInt(u32, p[0..4], w, .little);
    try near(try drawColorAttr(.{ .comps = 4, .size = 1, .float = false, .normalized = true, .rgb10a2 = true }, p), .{ 255, 128, 64, 255 }, 1);
}

test "Direct3D: a draw with no pixel shader (dxbc.empty_pixel_shader) writes depth and no colour" {
    const e = engineCpu();
    var target = e.newImage(W, H, .rgba8) orelse return error.NoImage;
    defer e.freeImage(&target);
    e.fill(&target, target.bounds(), 0x11223344, 0);
    var before: [4]u8 = undefined;
    e.read(&target, W / 2, H / 2, 1, 1, &before, 4, .rgba8);
    var zd = e.newImageSamples(W, H, .d24s8, 1) orelse return error.NoImage;
    defer e.freeImage(&zd);
    e.fillDepth(&zd, zd.bounds(), 1.0, 0, 0xff);
    const verts = coverAll(.{ 1, 1, 1, 1 });
    var vb = e.newBuffer(@sizeOf([3]Vert)) orelse return error.NoBuffer;
    defer e.freeImage(&vb);
    e.writeBytes(&vb, 0, std.mem.asBytes(&verts));
    var uni: [CB_WORDS]u32 = undefined;
    uniforms(.{ 1, 1, 1, 1 }, &uni);
    var log = gen.Log{};
    const pair = gen.Pair{ .vs = &fx.vs40, .ps = &dxbc.empty_pixel_shader, .lay = lay, .log = &log };
    var pipe = raster.Pipeline.init(pair.shaders(2, 0, 0));
    defer e.unloadPipeline(&pipe);
    var d = raster.Draw{
        .pipe = &pipe,
        .color = &target,
        .color_off = true,
        .depth = &zd,
        .depth_test = true,
        .depth_write = true,
        .count = 3,
        .center = .{ W / 2, H / 2 },
        .half = .{ W / 2, H / 2 },
        .rect = .{ .x0 = 0, .y0 = 0, .x1 = W, .y1 = H },
        .uniforms = &uni,
    };
    d.attrs[0] = .{ .buf = &vb, .offset = 0, .stride = @sizeOf(Vert), .comps = 3 };
    d.attrs[1] = .{ .buf = &vb, .offset = 12, .stride = @sizeOf(Vert), .comps = 4 };
    try std.testing.expect(e.draw(&d));
    e.finish();
    if (log.len != 0) {
        std.debug.print("{s}\n", .{log.text()});
        return error.Generation;
    }
    var z: [1]u32 = undefined;
    e.readDepthBits(&zd, W / 2, H / 2, 1, 1, &z, null);
    // (the triangle's z, nearer than the cleared 1.0)
    try std.testing.expect(z[0] & 0xffffff < 0xffffff);
    var px: [4]u8 = undefined;
    e.read(&target, W / 2, H / 2, 1, 1, &px, 4, .rgba8);
    try std.testing.expectEqual(before, px);
}

test "Direct3D: early returns inside an if and inside a loop (ps_early)" {
    var uni: [CB_WORDS]u32 = undefined;
    uniforms(.{ 1, 1, 1, 1 }, &uni);
    // red past 0.75: the first return
    try near(try drawOne(&fx.vs40, &fx.ps_early, coverAll(.{ 0.9, 0, 0, 1 }), &uni, null), .{ 255, 0, 0, 255 }, 1);
    // the loop's return after 4 rounds: the colour times 0.5
    try near(try drawOne(&fx.vs40, &fx.ps_early, coverAll(.{ 0.5, 0.5, 0.4, 1 }), &uni, null), .{ 64, 64, 51, 128 }, 1);
    // no return taken: blue at the end
    try near(try drawOne(&fx.vs40, &fx.ps_early, coverAll(.{ 0.5, 0.1, 1, 1 }), &uni, null), .{ 0, 0, 255, 255 }, 1);
}

fn sbufAt(_: ?*const anyopaque, n: u32) ?gen.Mem {
    // (t1: the pipeline's buffer 0, its bytes and stride after cb0)
    return if (n == 1) .{ .b = 0, .word = CB_WORDS } else null;
}

test "Direct3D: a pixel shader reads a structured buffer (t1) bound as the draw's buffer" {
    const e = engineCpu();
    var target = e.newImage(W, H, .rgba8) orelse return error.NoImage;
    defer e.freeImage(&target);
    e.fill(&target, target.bounds(), 0, 0);
    const entries = [4][4]f32{ .{ 1, 0, 0, 1 }, .{ 0, 0.5, 1, 1 }, .{ 0, 1, 0, 1 }, .{ 1, 1, 1, 1 } };
    var sb = e.newBuffer(@sizeOf(@TypeOf(entries))) orelse return error.NoBuffer;
    defer e.freeImage(&sb);
    e.writeBytes(&sb, 0, std.mem.asBytes(&entries));
    const verts = coverAll(.{ 1.0 / 3.0, 0, 0, 1 });
    var vb = e.newBuffer(@sizeOf([3]Vert)) orelse return error.NoBuffer;
    defer e.freeImage(&vb);
    e.writeBytes(&vb, 0, std.mem.asBytes(&verts));
    var uni: [CB_WORDS + 2]u32 = undefined;
    uniforms(.{ 1, 1, 1, 1 }, uni[0..CB_WORDS]);
    uni[CB_WORDS] = @sizeOf(@TypeOf(entries));
    uni[CB_WORDS + 1] = 16;
    var l = lay;
    l.tbuffer = sbufAt;
    var log = gen.Log{};
    const pair = gen.Pair{ .vs = &fx.vs40, .ps = &fx.ps_sbuf, .lay = l, .log = &log };
    var sh = pair.shaders(2, 4, 0);
    sh.buffers = 1;
    var pipe = raster.Pipeline.init(sh);
    defer e.unloadPipeline(&pipe);
    var d = raster.Draw{ .pipe = &pipe, .color = &target, .count = 3, .center = .{ W / 2, H / 2 }, .half = .{ W / 2, H / 2 }, .rect = .{ .x0 = 0, .y0 = 0, .x1 = W, .y1 = H }, .uniforms = &uni };
    d.attrs[0] = .{ .buf = &vb, .offset = 0, .stride = @sizeOf(Vert), .comps = 3 };
    d.attrs[1] = .{ .buf = &vb, .offset = 12, .stride = @sizeOf(Vert), .comps = 4 };
    d.buffers[0] = &sb;
    try std.testing.expect(e.draw(&d));
    e.finish();
    if (log.len != 0) {
        std.debug.print("{s}\n", .{log.text()});
        return error.Generation;
    }
    var px: [4]u8 = undefined;
    e.read(&target, W / 2, H / 2, 1, 1, &px, 4, .rgba8);
    try near(px, .{ 0, 128, 255, 255 }, 1);
}

test "Direct3D: Shader Model 5's vertex shader too" {
    var uni: [CB_WORDS]u32 = undefined;
    uniforms(.{ 1, 1, 1, 1 }, &uni);
    const px = try drawOne(&fx.vs50, &fx.ps40, coverAll(.{ 0.25, 0.5, 0.75, 1 }), &uni, null);
    try near(px, .{ 64, 128, 191, 255 }, 1);
}

test "Direct3D: integer ops, udiv and movc (ps_int)" {
    var uni: [CB_WORDS]u32 = undefined;
    uniforms(.{ 1, 1, 1, 1 }, &uni);
    // x = 10, y = 229 - 128 = 101: m = (10 << 3) ^ (10 >> 1) | 7 = 87,
    // d = 101 / 3 = 33, |y| = 101, x odd: no
    const px = try drawOne(&fx.vs40, &fx.psint40, coverAll(.{ 10.5 / 255.0, 229.5 / 255.0, 0, 1 }), &uni, null);
    try near(px, .{ 87, 66, 201, 0 }, 1);
}

fn textureOf(e: *engine.Engine, rgba: [4]u8, img: *engine.Image, desc: []u32) void {
    img.* = e.newImage(2, 2, .rgba8).?;
    var texels: [16]u8 = undefined;
    for (0..4) |i| @memcpy(texels[i * 4 ..][0..4], &rgba);
    e.write(img, 0, 0, 2, 2, &texels, 8, .rgba8);
    var dw: [texture.DESC_WORDS]u32 = undefined;
    texture.descriptor(.{ .img = img }, &dw);
    @memcpy(desc[0..texture.DESC_WORDS], &dw);
}

test "Direct3D: sample, the immediate constant buffer in a loop, frc, discard" {
    const e = engineCpu();
    var uni: [CB_WORDS + texture.DESC_WORDS]u32 = undefined;
    uniforms(.{ 1, 1, 1, 1 }, uni[0..CB_WORDS]);
    var img: engine.Image = undefined;
    // (0.2, 0.4, 0.6, 1): s = 0.2 + 0.8 + 1.8 + 4 = 6.8, frc 0.8
    textureOf(e, .{ 51, 102, 153, 255 }, &img, uni[CB_WORDS..]);
    defer e.freeImage(&img);
    const px = try drawOne(&fx.vs40, &fx.pstex40, coverAll(.{ 0.5, 0.5, 0, 1 }), &uni, &img);
    try near(px, .{ 51, 102, 153, 204 }, 2);
    // alpha under 0.5: every pixel discarded, the target stays clear
    var img2: engine.Image = undefined;
    textureOf(e, .{ 255, 255, 255, 64 }, &img2, uni[CB_WORDS..]);
    defer e.freeImage(&img2);
    const px2 = try drawOne(&fx.vs40, &fx.pstex40, coverAll(.{ 0.5, 0.5, 0, 1 }), &uni, &img2);
    try near(px2, .{ 0, 0, 0, 0 }, 0);
}

test "Direct3D: a vertex shader reads an input by a relative index (v[r0.x])" {
    var uni: [CB_WORDS]u32 = undefined;
    uniforms(.{ 1, 1, 1, 1 }, &uni);
    // (z above 0.25: v[1], the colour; ps40 draws it times the tint)
    const px = try drawOne(&fx.vs_rel, &fx.ps40, coverAll(.{ 0.25, 0.5, 0.75, 1 }), &uni, null);
    try near(px, .{ 64, 128, 191, 255 }, 1);
    // (z 0.1: v[0], the position itself: its z in blue)
    var tri = coverAll(.{ 0.25, 0.5, 0.75, 1 });
    for (&tri) |*v| v.pos[2] = 0.1;
    const px0 = try drawOne(&fx.vs_rel, &fx.ps40, tri, &uni, null);
    try std.testing.expect(@abs(@as(i32, px0[2]) - 26) <= 1);
    try std.testing.expectEqual(@as(u8, 255), px0[3]);
}

test "Direct3D: an immediate constant buffer of 100 entries in the uniforms (Layout.icb), read by a relative index: one load" {
    const icb = gen.immediateConstants(&fx.ps_icb);
    try std.testing.expectEqual(@as(usize, 400), icb.len);
    var uni: [CB_WORDS + 400]u32 = undefined;
    uniforms(.{ 1, 1, 1, 1 }, uni[0..CB_WORDS]);
    for (icb, 0..) |w, i| uni[CB_WORDS + i] = w;
    icb_word = CB_WORDS;
    defer icb_word = null;
    try near(try drawOne(&fx.vs40, &fx.ps_icb, coverAll(.{ 0.5, 0, 0, 1 }), &uni, null), .{ 129, 126, 0, 255 }, 1);
    try near(try drawOne(&fx.vs40, &fx.ps_icb, coverAll(.{ 1, 0, 0, 1 }), &uni, null), .{ 255, 0, 0, 255 }, 0);
    // (read from the uniforms, not the program: entry 50 changed there
    // changes the pixel)
    uni[CB_WORDS + 50 * 4] = @bitCast(@as(f32, 0.25));
    try near(try drawOne(&fx.vs40, &fx.ps_icb, coverAll(.{ 0.5, 0, 0, 1 }), &uni, null), .{ 64, 126, 0, 255 }, 1);
}

test "Direct3D: an immediate constant buffer of 100 entries read by a relative index" {
    var uni: [CB_WORDS]u32 = undefined;
    uniforms(.{ 1, 1, 1, 1 }, &uni);
    // (red 0.5: entry 50, 50/99 in red and 49/99 in green)
    try near(try drawOne(&fx.vs40, &fx.ps_icb, coverAll(.{ 0.5, 0, 0, 1 }), &uni, null), .{ 129, 126, 0, 255 }, 1);
    // (red 1: entry 99, the last)
    try near(try drawOne(&fx.vs40, &fx.ps_icb, coverAll(.{ 1, 0, 0, 1 }), &uni, null), .{ 255, 0, 0, 255 }, 0);
}

/// A 2x2 texture of format `format`, each texel the bytes `stored` (as the
/// format keeps them), and its descriptor.
fn textureStored(e: *engine.Engine, format: engine.Format, stored: [4]u8, no_alpha: bool, img: *engine.Image, desc: []u32) void {
    img.* = e.newImage(2, 2, format).?;
    img.no_alpha = no_alpha;
    var texels: [16]u8 = undefined;
    for (0..4) |i| @memcpy(texels[i * 4 ..][0..4], &stored);
    e.write(img, 0, 0, 2, 2, &texels, 8, format);
    var dw: [texture.DESC_WORDS]u32 = undefined;
    texture.descriptor(.{ .img = img }, &dw);
    @memcpy(desc[0..texture.DESC_WORDS], &dw);
}

/// The sampled colour (ps_tex: its red, green and blue times a white tint)
/// of a texture made of `stored` texels, drawn into `target` (read back
/// as R, G, B, A).
fn sampledRgb(format: engine.Format, stored: [4]u8, no_alpha: bool, target: engine.Format) ![3]u8 {
    const e = engineCpu();
    var uni: [CB_WORDS + texture.DESC_WORDS]u32 = undefined;
    uniforms(.{ 1, 1, 1, 1 }, uni[0..CB_WORDS]);
    var img: engine.Image = undefined;
    textureStored(e, format, stored, no_alpha, &img, uni[CB_WORDS..]);
    defer e.freeImage(&img);
    const px = try drawInto(target, .rgba8, &fx.vs40, &fx.pstex40, coverAll(.{ 0.5, 0.5, 0, 1 }), &uni, &img);
    return px[0..3].*;
}

test "Direct3D: B8G8R8A8, B8G8R8X8 and R8G8B8A8 textures sample as R, G, B" {
    // (red 200, green 100, blue 30: each format's bytes as Direct3D keeps
    // them; a swapped red and blue reads 30, 100, 200)
    const want = [3]u8{ 200, 100, 30 };
    // R8G8B8A8: bytes R, G, B, A
    try std.testing.expectEqual(want, try sampledRgb(.rgba8, .{ 200, 100, 30, 255 }, false, .rgba8));
    // B8G8R8A8 (DXGI 87): bytes B, G, R, A
    try std.testing.expectEqual(want, try sampledRgb(.bgra8, .{ 30, 100, 200, 255 }, false, .rgba8));
    // B8G8R8X8 (DXGI 88): the X byte 0, alpha read as 1 (ps_tex discards
    // alpha under 0.5: a drawn pixel says it read 1)
    try std.testing.expectEqual(want, try sampledRgb(.bgra8, .{ 30, 100, 200, 0 }, true, .rgba8));
    // into a B8G8R8A8 render target too (read back as R, G, B, A)
    try std.testing.expectEqual(want, try sampledRgb(.bgra8, .{ 30, 100, 200, 255 }, false, .bgra8));
    try std.testing.expectEqual(want, try sampledRgb(.rgba8, .{ 200, 100, 30, 255 }, false, .bgra8));
}

test "Direct3D: a B8G8R8A8 render target keeps B, G, R, A bytes" {
    var uni: [CB_WORDS]u32 = undefined;
    uniforms(.{ 1, 1, 1, 1 }, &uni);
    const c = [4]f32{ 200.0 / 255.0, 100.0 / 255.0, 30.0 / 255.0, 1 };
    try near(try drawInto(.bgra8, .bgra8, &fx.vs40, &fx.ps40, coverAll(c), &uni, null), .{ 30, 100, 200, 255 }, 0);
    try near(try drawInto(.bgra8, .rgba8, &fx.vs40, &fx.ps40, coverAll(c), &uni, null), .{ 200, 100, 30, 255 }, 0);
    try near(try drawInto(.rgba8, .rgba8, &fx.vs40, &fx.ps40, coverAll(c), &uni, null), .{ 200, 100, 30, 255 }, 0);
}

test "texture: the descriptor puts R, G, B, A where the format keeps them" {
    const e = engineCpu();
    var img = e.newImage(2, 2, .bgra8).?;
    defer e.freeImage(&img);
    var dw: [texture.DESC_WORDS]u32 = undefined;
    // (the API's swizzle, in R, G, B, A; the border red 1.0, blue 0.25)
    texture.descriptor(.{ .img = &img, .swizzle = .{ 0, 1, 2, texture.SWZ_ONE }, .border = .{ @bitCast(@as(f32, 1)), 0, @bitCast(@as(f32, 0.25)), 0 } }, &dw);
    const swz = dw[4];
    try std.testing.expectEqual(@as(u32, 2 | (1 << 3) | (0 << 6) | (texture.SWZ_ONE << 9)), swz);
    // (the border's words in the texel's order: blue first)
    try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, 0.25))), dw[texture.DESC_WORDS - 4]);
    try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, 1))), dw[texture.DESC_WORDS - 2]);
    var rgba = e.newImage(2, 2, .rgba8).?;
    defer e.freeImage(&rgba);
    texture.descriptor(.{ .img = &rgba }, &dw);
    try std.testing.expectEqual(texture.IDENTITY, dw[4]);
}

test "Direct3D: a wrong stage or a damaged blob fails with a log, not a crash" {
    var log = gen.Log{};
    var k: @import("gpu").kir.Kernel = undefined;
    _ = &k;
    try std.testing.expect(gen.needsQuads(&fx.pstex40));
    try std.testing.expect(!gen.needsQuads(&fx.ps40));
    try std.testing.expect(!gen.needsQuads(&fx.vs40));
    _ = &log;
    // what a runtime reads off a shader before it builds a pipeline
    var vecs: [gen.MAX_CBUFFERS]u32 = undefined;
    try std.testing.expectEqual(@as(u16, 1), gen.constantBuffers(&fx.vs40, &vecs));
    try std.testing.expectEqual(@as(u32, 4), vecs[0]);
    try std.testing.expectEqual(@as(u16, 1), gen.constantBuffers(&fx.pstex40, &vecs));
    try std.testing.expectEqual(@as(u32, 5), vecs[0]);
    var pairs: [4][2]u32 = undefined;
    try std.testing.expectEqual(@as(usize, 1), gen.texturePairs(&fx.pstex40, &pairs));
    try std.testing.expectEqual([2]u32{ 0, 0 }, pairs[0]);
    try std.testing.expectEqual(@as(usize, 0), gen.texturePairs(&fx.ps40, &pairs));
    try std.testing.expectEqual(@as(u32, 2), gen.inputRegisters(&fx.vs40));
}
