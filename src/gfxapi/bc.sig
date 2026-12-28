//! @zpm/gfxapi bc — Direct3D's block-compressed texture formats (BC1 to
//! BC5: DXT1, DXT3, DXT5, ATI1/RGTC1 and ATI2/RGTC2; GL's S3TC and RGTC)
//! decoded on the CPU into texels the engine stores and samples:
//!
//! - BC1, BC2, BC3: RGBA8 (an sRGB format's bytes as they are: the
//!   texture reads them as sRGB);
//! - BC4 and BC5 unsigned: R8 and RG8;
//! - BC4 and BC5 signed: R32F and RG32F (-1 to 1).
//!
//! A block is 4x4 texels: 8 bytes (BC1, BC4) or 16. Decoding follows the
//! Direct3D 11 functional specification's interpolation (each 8-bit
//! endpoint interpolated, rounded down as its reference decoder does).
//!
//! BC7 (BPTC unorm): decodeBc7, a block to RGBA8 (Galaxy's Direct3D
//! decodes BC7 textures so as a program writes them). Its partition and
//! anchor tables are the BPTC specification's, as bimg and
//! texture2ddecoder (MIT) have them; checked against texture2ddecoder's
//! decodes (bc7_vectors.bin).
//!
//! Not yet: BC6H.

const std = @import("std");

pub const Kind = enum {
    bc1,
    bc2,
    bc3,
    bc4u,
    bc4s,
    bc5u,
    bc5s,

    /// A block's bytes.
    pub fn blockBytes(k: Kind) u32 {
        return switch (k) {
            .bc1, .bc4u, .bc4s => 8,
            else => 16,
        };
    }

    /// A decoded texel's bytes (RGBA8 4, R8 1, RG8 2, R32F 4, RG32F 8).
    pub fn texelBytes(k: Kind) u32 {
        return switch (k) {
            .bc1, .bc2, .bc3 => 4,
            .bc4u => 1,
            .bc5u => 2,
            .bc4s => 4,
            .bc5s => 8,
        };
    }
};

/// Blocks across `w` texels (or down `h`).
pub fn blocks(n: u32) u32 {
    return (n + 3) / 4;
}

/// One block's 16 texels into `out`, rows `stride` bytes apart; only the
/// first `w` columns and `h` rows are written (a level smaller than a
/// block, or a texture's right and bottom edge).
pub fn decode(k: Kind, block: []const u8, out: []u8, stride: usize, w: u32, h: u32) void {
    var px: [16][4]u8 = undefined;
    var fl: [16][2]f32 = undefined;
    switch (k) {
        .bc1 => color(block[0..8], &px, true),
        .bc2 => {
            color(block[8..16], &px, false);
            const a = std.mem.readInt(u64, block[0..8], .little);
            for (0..16) |i| {
                const v: u8 = @truncate((a >> @intCast(4 * i)) & 0xf);
                px[i][3] = (v << 4) | v;
            }
        },
        .bc3 => {
            color(block[8..16], &px, false);
            var a: [16]u8 = undefined;
            alphaU(block[0..8], &a);
            for (0..16) |i| px[i][3] = a[i];
        },
        .bc4u, .bc5u => {
            var r: [16]u8 = undefined;
            alphaU(block[0..8], &r);
            for (0..16) |i| px[i][0] = r[i];
            if (k == .bc5u) {
                alphaU(block[8..16], &r);
                for (0..16) |i| px[i][1] = r[i];
            }
        },
        .bc4s, .bc5s => {
            var r: [16]f32 = undefined;
            alphaS(block[0..8], &r);
            for (0..16) |i| fl[i][0] = r[i];
            if (k == .bc5s) {
                alphaS(block[8..16], &r);
                for (0..16) |i| fl[i][1] = r[i];
            }
        },
    }
    const tb = k.texelBytes();
    for (0..@min(h, 4)) |y| {
        for (0..@min(w, 4)) |x| {
            const i = y * 4 + x;
            const d = out[y * stride + x * tb ..][0..tb];
            switch (k) {
                .bc1, .bc2, .bc3 => d[0..4].* = px[i],
                .bc4u => d[0] = px[i][0],
                .bc5u => d[0..2].* = .{ px[i][0], px[i][1] },
                .bc4s => std.mem.writeInt(u32, d[0..4], @bitCast(fl[i][0]), .little),
                .bc5s => {
                    std.mem.writeInt(u32, d[0..4], @bitCast(fl[i][0]), .little);
                    std.mem.writeInt(u32, d[4..8], @bitCast(fl[i][1]), .little);
                },
            }
        }
    }
}

/// A 5-, 6-bit channel to 8 bits (the top bits repeated).
fn expand(v: u32, bits: u5) u32 {
    return (v << @intCast(8 - bits)) | (v >> @intCast(2 * bits - 8));
}

fn rgb565(v: u16) [3]u32 {
    return .{ expand(v >> 11, 5), expand((v >> 5) & 0x3f, 6), expand(v & 0x1f, 5) };
}

/// A BC1 colour block (BC2's and BC3's colours: always four colours).
fn color(b: *const [8]u8, out: *[16][4]u8, bc1: bool) void {
    const c0 = std.mem.readInt(u16, b[0..2], .little);
    const c1 = std.mem.readInt(u16, b[2..4], .little);
    const e0 = rgb565(c0);
    const e1 = rgb565(c1);
    var pal: [4][4]u8 = undefined;
    for (0..3) |c| {
        pal[0][c] = @intCast(e0[c]);
        pal[1][c] = @intCast(e1[c]);
    }
    pal[0][3] = 255;
    pal[1][3] = 255;
    if (c0 > c1 or !bc1) {
        for (0..3) |c| {
            pal[2][c] = @intCast((2 * e0[c] + e1[c]) / 3);
            pal[3][c] = @intCast((e0[c] + 2 * e1[c]) / 3);
        }
        pal[2][3] = 255;
        pal[3][3] = 255;
    } else {
        for (0..3) |c| pal[2][c] = @intCast((e0[c] + e1[c]) / 2);
        pal[2][3] = 255;
        pal[3] = .{ 0, 0, 0, 0 };
    }
    const idx = std.mem.readInt(u32, b[4..8], .little);
    for (0..16) |i| out[i] = pal[(idx >> @intCast(2 * i)) & 3];
}

/// A BC3 alpha block (BC4's and BC5's unsigned channels).
fn alphaU(b: *const [8]u8, out: *[16]u8) void {
    const a0: u32 = b[0];
    const a1: u32 = b[1];
    var pal: [8]u8 = undefined;
    pal[0] = b[0];
    pal[1] = b[1];
    if (a0 > a1) {
        for (1..7) |i| pal[i + 1] = @intCast(((7 - i) * a0 + i * a1) / 7);
    } else {
        for (1..5) |i| pal[i + 1] = @intCast(((5 - i) * a0 + i * a1) / 5);
        pal[6] = 0;
        pal[7] = 255;
    }
    const idx = std.mem.readInt(u48, b[2..8], .little);
    for (0..16) |i| out[i] = pal[@intCast((idx >> @intCast(3 * i)) & 7)];
}

/// A signed BC4 block: values -1 to 1 (-128 reads as -127).
fn alphaS(b: *const [8]u8, out: *[16]f32) void {
    const a0: i32 = @max(@as(i8, @bitCast(b[0])), -127);
    const a1: i32 = @max(@as(i8, @bitCast(b[1])), -127);
    var pal: [8]f32 = undefined;
    pal[0] = @as(f32, @floatFromInt(a0)) / 127.0;
    pal[1] = @as(f32, @floatFromInt(a1)) / 127.0;
    if (a0 > a1) {
        for (1..7) |i| {
            const v = @divTrunc(@as(i32, @intCast(7 - i)) * a0 + @as(i32, @intCast(i)) * a1, 7);
            pal[i + 1] = @as(f32, @floatFromInt(v)) / 127.0;
        }
    } else {
        for (1..5) |i| {
            const v = @divTrunc(@as(i32, @intCast(5 - i)) * a0 + @as(i32, @intCast(i)) * a1, 5);
            pal[i + 1] = @as(f32, @floatFromInt(v)) / 127.0;
        }
        pal[6] = -1;
        pal[7] = 1;
    }
    const idx = std.mem.readInt(u48, b[2..8], .little);
    for (0..16) |i| out[i] = pal[@intCast((idx >> @intCast(3 * i)) & 7)];
}

test "bc: BC1 four colours and three with transparent black" {
    // c0 pure red (0xf800) > c1 pure blue (0x001f): index 0, 1, 2, 3 in row 0
    const four = [8]u8{ 0x00, 0xf8, 0x1f, 0x00, 0b11_10_01_00, 0, 0, 0 };
    var out: [4 * 4 * 4]u8 = undefined;
    decode(.bc1, &four, &out, 16, 4, 4);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, out[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, out[4..8]);
    try std.testing.expectEqualSlices(u8, &.{ 170, 0, 85, 255 }, out[8..12]);
    try std.testing.expectEqualSlices(u8, &.{ 85, 0, 170, 255 }, out[12..16]);
    // row 1: all index 0
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, out[16..20]);
    // c0 <= c1: index 2 the mean, index 3 transparent black
    const three = [8]u8{ 0x1f, 0x00, 0x00, 0xf8, 0b11_10_01_00, 0, 0, 0 };
    decode(.bc1, &three, &out, 16, 4, 4);
    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 127, 255 }, out[8..12]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, out[12..16]);
}

test "bc: BC3 alpha and BC4, BC5 channels" {
    // alpha 255 to 0, eight steps: index 2 is (6*255 + 0)/7
    const b3 = [16]u8{ 255, 0, 0b10_001_000, 0, 0, 0, 0, 0, 0xff, 0xff, 0xff, 0xff, 0, 0, 0, 0 };
    var out: [64]u8 = undefined;
    decode(.bc3, &b3, &out, 16, 4, 4);
    try std.testing.expectEqual(@as(u8, 255), out[3]);
    try std.testing.expectEqual(@as(u8, 0), out[7]);
    try std.testing.expectEqual(@as(u8, 218), out[11]);
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255 }, out[0..3]);
    // BC4 unsigned, a0 <= a1: indices 6 and 7 are 0 and 255
    const b4 = [8]u8{ 10, 20, 0b111_110 << 0, 0, 0, 0, 0, 0 };
    var r: [16]u8 = undefined;
    decode(.bc4u, &b4, &r, 4, 4, 4);
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 10, 10 }, r[0..4]);
    // BC5 signed: -128 reads as -1, 127 as 1
    const b5 = [16]u8{ 0x80, 0x7f, 0, 0, 0, 0, 0, 0, 0x7f, 0x80, 0, 0, 0, 0, 0, 0 };
    var f: [16 * 8]u8 = undefined;
    decode(.bc5s, &b5, &f, 32, 4, 4);
    try std.testing.expectEqual(@as(f32, -1), @as(f32, @bitCast(std.mem.readInt(u32, f[0..4], .little))));
    try std.testing.expectEqual(@as(f32, 1), @as(f32, @bitCast(std.mem.readInt(u32, f[4..8], .little))));
}

test "bc: a block wider than its level writes only the level's texels" {
    const blk = [8]u8{ 0x00, 0xf8, 0x1f, 0x00, 0, 0, 0, 0 };
    var out = [_]u8{0xaa} ** 8;
    decode(.bc1, &blk, &out, 8, 1, 1);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255, 0xaa, 0xaa, 0xaa, 0xaa }, &out);
}

// ── BC7 ────────────────────────────────────────────────────────────────────

/// A BC7 mode's fields (Direct3D 11's BC7 format description).
const Bc7Mode = struct {
    subsets: u8,
    partition_bits: u8,
    rotation_bits: u8,
    index_select_bits: u8,
    color_bits: u8,
    alpha_bits: u8,
    endpoint_pbits: u8,
    shared_pbits: u8,
    index_bits: [2]u8,
};

const bc7_modes = [8]Bc7Mode{
    .{ .subsets = 3, .partition_bits = 4, .rotation_bits = 0, .index_select_bits = 0, .color_bits = 4, .alpha_bits = 0, .endpoint_pbits = 1, .shared_pbits = 0, .index_bits = .{ 3, 0 } },
    .{ .subsets = 2, .partition_bits = 6, .rotation_bits = 0, .index_select_bits = 0, .color_bits = 6, .alpha_bits = 0, .endpoint_pbits = 0, .shared_pbits = 1, .index_bits = .{ 3, 0 } },
    .{ .subsets = 3, .partition_bits = 6, .rotation_bits = 0, .index_select_bits = 0, .color_bits = 5, .alpha_bits = 0, .endpoint_pbits = 0, .shared_pbits = 0, .index_bits = .{ 2, 0 } },
    .{ .subsets = 2, .partition_bits = 6, .rotation_bits = 0, .index_select_bits = 0, .color_bits = 7, .alpha_bits = 0, .endpoint_pbits = 1, .shared_pbits = 0, .index_bits = .{ 2, 0 } },
    .{ .subsets = 1, .partition_bits = 0, .rotation_bits = 2, .index_select_bits = 1, .color_bits = 5, .alpha_bits = 6, .endpoint_pbits = 0, .shared_pbits = 0, .index_bits = .{ 2, 3 } },
    .{ .subsets = 1, .partition_bits = 0, .rotation_bits = 2, .index_select_bits = 0, .color_bits = 7, .alpha_bits = 8, .endpoint_pbits = 0, .shared_pbits = 0, .index_bits = .{ 2, 2 } },
    .{ .subsets = 1, .partition_bits = 0, .rotation_bits = 0, .index_select_bits = 0, .color_bits = 7, .alpha_bits = 7, .endpoint_pbits = 1, .shared_pbits = 0, .index_bits = .{ 4, 0 } },
    .{ .subsets = 2, .partition_bits = 6, .rotation_bits = 0, .index_select_bits = 0, .color_bits = 5, .alpha_bits = 5, .endpoint_pbits = 1, .shared_pbits = 0, .index_bits = .{ 2, 0 } },
};

/// The interpolation weights (of 64) for 2-, 3- and 4-bit indices.
const bc7_weights = [3][16]u8{
    .{ 0, 21, 43, 64, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    .{ 0, 9, 18, 27, 37, 46, 55, 64, 0, 0, 0, 0, 0, 0, 0, 0 },
    .{ 0, 4, 9, 13, 17, 21, 26, 30, 34, 38, 43, 47, 51, 55, 60, 64 },
};

// The partition tables: a two-subset partition's texel i is in subset bit
// i (bc7_p2), a three-subset one's in bits 2i and 2i+1 (bc7_p3); the anchor
// texels (an index one bit shorter) of the second subset (bc7_a2) and of
// the second and third (bc7_a3). Texel 0 anchors the first subset.
const bc7_p2 = [64]u16{
    0xcccc, 0x8888, 0xeeee, 0xecc8, 0xc880, 0xfeec, 0xfec8, 0xec80,
    0xc800, 0xffec, 0xfe80, 0xe800, 0xffe8, 0xff00, 0xfff0, 0xf000,
    0xf710, 0x008e, 0x7100, 0x08ce, 0x008c, 0x7310, 0x3100, 0x8cce,
    0x088c, 0x3110, 0x6666, 0x366c, 0x17e8, 0x0ff0, 0x718e, 0x399c,
    0xaaaa, 0xf0f0, 0x5a5a, 0x33cc, 0x3c3c, 0x55aa, 0x9696, 0xa55a,
    0x73ce, 0x13c8, 0x324c, 0x3bdc, 0x6996, 0xc33c, 0x9966, 0x0660,
    0x0272, 0x04e4, 0x4e40, 0x2720, 0xc936, 0x936c, 0x39c6, 0x639c,
    0x9336, 0x9cc6, 0x817e, 0xe718, 0xccf0, 0x0fcc, 0x7744, 0xee22,
};
const bc7_a2 = [64]u8{
    15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15,
    15, 2, 8, 2, 2, 8, 8, 15, 2, 8, 2, 2, 8, 8, 2, 2,
    15, 15, 6, 8, 2, 8, 15, 15, 2, 8, 2, 2, 2, 15, 15, 6,
    6, 2, 6, 8, 15, 15, 2, 2, 15, 15, 15, 15, 15, 2, 2, 15,
};
const bc7_p3 = [64]u32{
    0xaa685050, 0x6a5a5040, 0x5a5a4200, 0x5450a0a8, 0xa5a50000, 0xa0a05050,
    0x5555a0a0, 0x5a5a5050, 0xaa550000, 0xaa555500, 0xaaaa5500, 0x90909090,
    0x94949494, 0xa4a4a4a4, 0xa9a59450, 0x2a0a4250, 0xa5945040, 0x0a425054,
    0xa5a5a500, 0x55a0a0a0, 0xa8a85454, 0x6a6a4040, 0xa4a45000, 0x1a1a0500,
    0x0050a4a4, 0xaaa59090, 0x14696914, 0x69691400, 0xa08585a0, 0xaa821414,
    0x50a4a450, 0x6a5a0200, 0xa9a58000, 0x5090a0a8, 0xa8a09050, 0x24242424,
    0x00aa5500, 0x24924924, 0x24499224, 0x50a50a50, 0x500aa550, 0xaaaa4444,
    0x66660000, 0xa5a0a5a0, 0x50a050a0, 0x69286928, 0x44aaaa44, 0x66666600,
    0xaa444444, 0x54a854a8, 0x95809580, 0x96969600, 0xa85454a8, 0x80959580,
    0xaa141414, 0x96960000, 0xaaaa1414, 0xa05050a0, 0xa0a5a5a0, 0x96000000,
    0x40804080, 0xa9a8a9a8, 0xaaaaaa44, 0x2a4a5254,
};
const bc7_a3 = [2][64]u8{ .{
    3, 3, 15, 15, 8, 3, 15, 15, 8, 8, 6, 6, 6, 5, 3, 3,
    3, 3, 8, 15, 3, 3, 6, 10, 5, 8, 8, 6, 8, 5, 15, 15,
    8, 15, 3, 5, 6, 10, 8, 15, 15, 3, 15, 5, 15, 15, 15, 15,
    3, 15, 5, 5, 5, 8, 5, 10, 5, 10, 8, 13, 15, 12, 3, 3,
}, .{
    15, 8, 8, 3, 15, 15, 3, 8, 15, 15, 15, 15, 15, 15, 15, 8,
    15, 8, 15, 3, 15, 8, 15, 8, 3, 15, 6, 10, 15, 15, 10, 8,
    15, 3, 15, 10, 10, 8, 9, 10, 6, 15, 8, 15, 3, 6, 6, 8,
    15, 3, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 3, 15, 15, 8,
} };
/// A block's bits, read from the lowest.
const Bits = struct {
    v: u128,
    at: u8 = 0,

    fn read(b: *Bits, n: u8) u8 {
        if (n == 0) return 0;
        const x: u8 = @truncate(b.v >> @intCast(b.at));
        b.at += n;
        return x & @as(u8, @truncate((@as(u16, 1) << @intCast(n)) - 1));
    }
};

/// An endpoint of `bits` bits widened to 8 (its top bits repeated below).
fn widen7(v: u8, bits: u8) u8 {
    if (bits >= 8) return v;
    const w = @as(u16, v) << @intCast(8 - bits);
    return @truncate(w | (w >> @intCast(bits)));
}

/// One BC7 block's 16 texels, row by row, as RGBA8. A reserved mode (the
/// first byte 0) decodes to transparent black, as Direct3D's does.
pub fn decodeBc7(block: *const [16]u8, out: *[16][4]u8) void {
    var b = Bits{ .v = std.mem.readInt(u128, block, .little) };
    var mode: u8 = 0;
    while (mode < 8 and b.read(1) == 0) mode += 1;
    if (mode == 8) {
        out.* = @splat(.{ 0, 0, 0, 0 });
        return;
    }
    const m = bc7_modes[mode];
    const partition = b.read(m.partition_bits);
    const rotation = b.read(m.rotation_bits);
    const index_select = b.read(m.index_select_bits);
    const ns: usize = m.subsets;
    // endpoints: [subset * 2 + end][channel]
    var ep: [6][4]u8 = @splat(.{ 0, 0, 0, 255 });
    for (0..3) |c| {
        for (0..ns * 2) |e| ep[e][c] = b.read(m.color_bits);
    }
    if (m.alpha_bits != 0) {
        for (0..ns * 2) |e| ep[e][3] = b.read(m.alpha_bits);
    }
    const pbits: u8 = m.endpoint_pbits + m.shared_pbits;
    if (pbits != 0) for (0..ns) |s| {
        const pa = b.read(1);
        const pb = if (m.shared_pbits != 0) pa else b.read(1);
        for (0..4) |c| {
            if (c == 3 and m.alpha_bits == 0) continue;
            ep[s * 2][c] = (ep[s * 2][c] << 1) | pa;
            ep[s * 2 + 1][c] = (ep[s * 2 + 1][c] << 1) | pb;
        }
    };
    for (0..ns * 2) |e| {
        for (0..3) |c| ep[e][c] = widen7(ep[e][c], m.color_bits + pbits);
        if (m.alpha_bits != 0) ep[e][3] = widen7(ep[e][3], m.alpha_bits + pbits);
    }
    // the indices: the first set from here, the second (modes 4, 5) after
    // it (each set one bit short a subset, at its anchor)
    const ib0 = m.index_bits[0];
    const ib1 = m.index_bits[1];
    var first = Bits{ .v = b.v, .at = b.at };
    var second = Bits{ .v = b.v, .at = b.at + @as(u8, @intCast(ns)) * (16 * ib0 - 1) };
    for (0..16) |i| {
        var subset: usize = 0;
        var anchor: usize = 0;
        switch (ns) {
            2 => {
                subset = (bc7_p2[partition] >> @intCast(i)) & 1;
                if (subset != 0) anchor = bc7_a2[partition];
            },
            3 => {
                subset = (bc7_p3[partition] >> @intCast(2 * i)) & 3;
                if (subset != 0) anchor = bc7_a3[subset - 1][partition];
            },
            else => {},
        }
        const short: u8 = @intFromBool(i == anchor);
        const x0 = first.read(ib0 - short);
        const x1 = if (ib1 != 0) second.read(ib1 - short) else x0;
        const w0 = bc7_weights[ib0 - 2];
        const w1 = if (ib1 != 0) bc7_weights[ib1 - 2] else w0;
        // (index selection 1: the second set weighs the colour, the first
        // the alpha)
        const wc: u16 = if (index_select != 0) w1[x1] else w0[x0];
        const wa: u16 = if (index_select != 0) w0[x0] else w1[x1];
        var px: [4]u8 = undefined;
        for (0..4) |c| {
            const w = if (c == 3) wa else wc;
            px[c] = @truncate((@as(u16, ep[subset * 2][c]) * (64 - w) + @as(u16, ep[subset * 2 + 1][c]) * w + 32) >> 6);
        }
        switch (rotation) {
            1 => std.mem.swap(u8, &px[0], &px[3]),
            2 => std.mem.swap(u8, &px[1], &px[3]),
            3 => std.mem.swap(u8, &px[2], &px[3]),
            else => {},
        }
        out[i] = px;
    }
}

test "bc7: a reserved mode is transparent black" {
    var out: [16][4]u8 = undefined;
    decodeBc7(&([_]u8{0} ** 16), &out);
    for (out) |px| try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, &px);
}

test "bc7: mode 6, endpoints 0 and 255, 4-bit indices" {
    // mode 6 (bit 6): R, G, B, A endpoints 7 bits each (0, then 127);
    // p-bits 0 then 1, so the endpoints are 0 and 255; indices: texel 0's
    // three bits (the anchor) 0, texel i's four bits i
    var bits: u128 = 1 << 6;
    var at: u7 = 7;
    for (0..4) |_| {
        at += 7;
        bits |= @as(u128, 127) << at;
        at += 7;
    }
    at += 1;
    bits |= @as(u128, 1) << at;
    at += 1;
    at += 3;
    for (1..16) |i| {
        bits |= @as(u128, i) << at;
        at +%= 4;
    }
    var blk: [16]u8 = undefined;
    std.mem.writeInt(u128, &blk, bits, .little);
    var out: [16][4]u8 = undefined;
    decodeBc7(&blk, &out);
    for (0..16) |i| {
        const w: u16 = bc7_weights[2][i];
        const v: u8 = @truncate((255 * w + 32) >> 6);
        try std.testing.expectEqualSlices(u8, &.{ v, v, v, v }, &out[i]);
    }
}

// BC7 blocks and what texture2ddecoder (MIT; bimg's decoder) decodes them
// to: eight random blocks of each mode (bc7_vectors.bin: 64 blocks of 16
// bytes, then their decodes, 64 bytes each, RGBA).
test "bc7: blocks decode as a reference decoder does" {
    const v = @embedFile("bc7_vectors.bin");
    const n = v.len / (16 + 64);
    for (0..n) |k| {
        var out: [16][4]u8 = undefined;
        decodeBc7(v[k * 16 ..][0..16], &out);
        const want = v[n * 16 + k * 64 ..][0..64];
        try std.testing.expectEqualSlices(u8, want, std.mem.asBytes(&out));
    }
}
