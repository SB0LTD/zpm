//! Pictures as JPEG: baseline, with the usual tables, colours at half size
//! below quality 90. Transparent parts become white: JPEG has none.
const std = @import("std");

pub const Error = error{ BadSize, BufferTooSmall };

/// Enough for any picture of this size.
pub fn maxSize(width: usize, height: usize) usize {
    return 1024 + (width + 16) * (height + 16) * 6;
}

const zigzag = [64]u8{ 0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28, 35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63 };
const light = [64]u8{ 16, 11, 10, 16, 24, 40, 51, 61, 12, 12, 14, 19, 26, 58, 60, 55, 14, 13, 16, 24, 40, 57, 69, 56, 14, 17, 22, 29, 51, 87, 80, 62, 18, 22, 37, 56, 68, 109, 103, 77, 24, 35, 55, 64, 81, 104, 113, 92, 49, 64, 78, 87, 103, 121, 120, 101, 72, 92, 95, 98, 112, 100, 103, 99 };
const colour = [64]u8{ 17, 18, 24, 47, 99, 99, 99, 99, 18, 21, 26, 66, 99, 99, 99, 99, 24, 26, 56, 99, 99, 99, 99, 99, 47, 66, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99 };

// The tables of the standard's annex K: how many codes of each length, and
// what they mean.
const dc_n = [2][16]u8{ .{ 0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0 }, .{ 0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0 } };
const dc_v = [12]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 };
const ac_n = [2][16]u8{ .{ 0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7d }, .{ 0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 0x77 } };
const ac_v = [2][162]u8{ .{
    0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07, 0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xa1, 0x08, 0x23, 0x42, 0xb1, 0xc1, 0x15, 0x52, 0xd1, 0xf0, 0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0a, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x25, 0x26, 0x27, 0x28, 0x29, 0x2a, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89, 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3, 0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda, 0xe1, 0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf1, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8, 0xf9, 0xfa,
}, .{
    0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21, 0x31, 0x06, 0x12, 0x41, 0x51, 0x07, 0x61, 0x71, 0x13, 0x22, 0x32, 0x81, 0x08, 0x14, 0x42, 0x91, 0xa1, 0xb1, 0xc1, 0x09, 0x23, 0x33, 0x52, 0xf0, 0x15, 0x62, 0x72, 0xd1, 0x0a, 0x16, 0x24, 0x34, 0xe1, 0x25, 0xf1, 0x17, 0x18, 0x19, 0x1a, 0x26, 0x27, 0x28, 0x29, 0x2a, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89, 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3, 0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda, 0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8, 0xf9, 0xfa,
} };
const Code = struct { bits: u16 = 0, n: u8 = 0 };
fn codes(n: *const [16]u8, values: []const u8) [256]Code {
    @setEvalBranchQuota(20_000);
    var out: [256]Code = @splat(.{});
    var c: u32 = 0;
    var k: usize = 0;
    for (n, 1..) |m, len| {
        for (0..m) |_| {
            out[values[k]] = .{ .bits = @intCast(c), .n = len };
            c += 1;
            k += 1;
        }
        c <<= 1;
    }
    return out;
}
const dc = [2][256]Code{ codes(&dc_n[0], &dc_v), codes(&dc_n[1], &dc_v) };
const ac = [2][256]Code{ codes(&ac_n[0], &ac_v[0]), codes(&ac_n[1], &ac_v[1]) };

const Out = struct {
    buf: []u8,
    n: usize = 0,
    full: bool = false,
    acc: u32 = 0,
    bits: u5 = 0,

    fn byte(o: *Out, b: u8) void {
        if (o.n == o.buf.len) {
            o.full = true;
            return;
        }
        o.buf[o.n] = b;
        o.n += 1;
    }
    fn all(o: *Out, s: []const u8) void {
        for (s) |b| o.byte(b);
    }
    fn two(o: *Out, v: usize) void {
        o.byte(@truncate(v >> 8));
        o.byte(@truncate(v));
    }
    fn put(o: *Out, v: u32, n: u8) void {
        var left = n;
        while (left > 0) {
            left -= 1;
            o.acc = (o.acc << 1) | ((v >> @intCast(left)) & 1);
            o.bits += 1;
            if (o.bits == 8) {
                const b: u8 = @truncate(o.acc);
                o.byte(b);
                if (b == 0xff) o.byte(0);
                o.acc = 0;
                o.bits = 0;
            }
        }
    }
    fn end(o: *Out) void {
        while (o.bits != 0) o.put(1, 1);
    }
};

const cosines = blk: {
    @setEvalBranchQuota(10_000);
    var c: [8][8]f32 = undefined;
    for (0..8) |u| for (0..8) |x| {
        const k: f64 = if (u == 0) 0.35355339059327373 else 0.5;
        c[u][x] = @floatCast(k * @cos(@as(f64, @floatFromInt((2 * x + 1) * u)) * std.math.pi / 16.0));
    };
    break :blk c;
};
fn transform(b: *const [64]f32, out: *[64]f32) void {
    var t: [64]f32 = undefined;
    for (0..8) |y| for (0..8) |u| {
        var sum: f32 = 0;
        for (0..8) |x| sum += b[y * 8 + x] * cosines[u][x];
        t[y * 8 + u] = sum;
    };
    for (0..8) |u| for (0..8) |v| {
        var sum: f32 = 0;
        for (0..8) |y| sum += t[y * 8 + u] * cosines[v][y];
        out[v * 8 + u] = sum;
    };
}
fn size(v: i32) u8 {
    return @intCast(32 - @clz(@abs(v)));
}
fn low(v: i32, n: u8) u32 {
    return if (v >= 0) @intCast(v) else @intCast(v + (@as(i32, 1) << @intCast(n)) - 1);
}
fn block(o: *Out, b: *const [64]f32, table: *const [64]u16, which: u1, before: *i32) void {
    var f: [64]f32 = undefined;
    transform(b, &f);
    var q: [64]i32 = undefined;
    for (zigzag, &q) |z, *to| to.* = std.math.clamp(@as(i32, @intFromFloat(@round(f[z] / @as(f32, @floatFromInt(table[z]))))), -1023, 1023);
    const d = q[0] - before.*;
    before.* = q[0];
    const n = size(d);
    o.put(dc[which][n].bits, dc[which][n].n);
    o.put(low(d, n), n);
    var run: u8 = 0;
    for (q[1..]) |v| {
        if (v == 0) {
            run += 1;
            continue;
        }
        while (run > 15) : (run -= 16) o.put(ac[which][0xf0].bits, ac[which][0xf0].n);
        const m = size(v);
        const c = ac[which][(run << 4) | m];
        o.put(c.bits, c.n);
        o.put(low(v, m), m);
        run = 0;
    }
    if (run != 0) o.put(ac[which][0].bits, ac[which][0].n);
}

/// `quality` from 1 to 100.
pub fn encodeRGBA(rgba: []const u8, width: usize, height: usize, quality: u8, out: []u8) Error!usize {
    if (width == 0 or height == 0 or width > 65500 or height > 65500 or rgba.len < width * height * 4) return error.BadSize;
    const q: u32 = std.math.clamp(quality, 1, 100);
    const scale: u32 = if (q < 50) 5000 / q else 200 - 2 * q;
    var tables: [2][64]u16 = undefined;
    for ([_]*const [64]u8{ &light, &colour }, &tables) |from, *to| for (from, to) |a, *b| {
        b.* = @intCast(std.math.clamp((@as(u32, a) * scale + 50) / 100, 1, 255));
    };
    const half = q < 90;
    var o: Out = .{ .buf = out };
    o.all(&.{ 0xff, 0xd8, 0xff, 0xe0, 0, 16, 'J', 'F', 'I', 'F', 0, 1, 1, 0, 0, 1, 0, 1, 0, 0 });
    for (&tables, 0..) |*t, i| {
        o.all(&.{ 0xff, 0xdb, 0, 67, @intCast(i) });
        for (zigzag) |z| o.byte(@intCast(t[z]));
    }
    o.all(&.{ 0xff, 0xc0, 0, 17, 8 });
    o.two(height);
    o.two(width);
    o.all(&.{ 3, 1, if (half) 0x22 else 0x11, 0, 2, 0x11, 1, 3, 0x11, 1 });
    for (0..2) |i| {
        o.all(&.{ 0xff, 0xc4, 0, 19 + dc_v.len, @intCast(i) });
        o.all(&dc_n[i]);
        o.all(&dc_v);
        o.all(&.{ 0xff, 0xc4, 0, 19 + 162, @intCast(0x10 | i) });
        o.all(&ac_n[i]);
        o.all(&ac_v[i]);
    }
    o.all(&.{ 0xff, 0xda, 0, 12, 3, 1, 0, 2, 0x11, 3, 0x11, 0, 63, 0 });
    var before: [3]i32 = @splat(0);
    const step: usize = if (half) 16 else 8;
    var y: usize = 0;
    while (y < height) : (y += step) {
        var x: usize = 0;
        while (x < width) : (x += step) {
            // Light, and both colours, of one square.
            var l: [256]f32 = undefined;
            var c: [2][64]f32 = @splat(@splat(0));
            for (0..step) |j| for (0..step) |i| {
                const at = (@min(y + j, height - 1) * width + @min(x + i, width - 1)) * 4;
                const a: f32 = @as(f32, @floatFromInt(rgba[at + 3])) / 255;
                const r = @as(f32, @floatFromInt(rgba[at])) * a + 255 * (1 - a);
                const g = @as(f32, @floatFromInt(rgba[at + 1])) * a + 255 * (1 - a);
                const b = @as(f32, @floatFromInt(rgba[at + 2])) * a + 255 * (1 - a);
                l[j * step + i] = 0.299 * r + 0.587 * g + 0.114 * b - 128;
                const k = if (half) j / 2 * 8 + i / 2 else j * 8 + i;
                const part: f32 = if (half) 0.25 else 1;
                c[0][k] += part * (-0.168736 * r - 0.331264 * g + 0.5 * b);
                c[1][k] += part * (0.5 * r - 0.418688 * g - 0.081312 * b);
            };
            const parts: usize = if (half) 2 else 1;
            for (0..parts) |v| for (0..parts) |h| {
                var b: [64]f32 = undefined;
                for (0..8) |j| @memcpy(b[j * 8 ..][0..8], l[(v * 8 + j) * step + h * 8 ..][0..8]);
                block(&o, &b, &tables[0], 0, &before[0]);
            };
            block(&o, &c[0], &tables[1], 1, &before[1]);
            block(&o, &c[1], &tables[1], 1, &before[2]);
        }
        if (o.full) return error.BufferTooSmall;
    }
    o.end();
    o.all(&.{ 0xff, 0xd9 });
    return if (o.full) error.BufferTooSmall else o.n;
}

test "there and back" {
    const t = std.testing;
    const decode = @import("jpeg_decode");
    const S = struct {
        var rgba: [37 * 21 * 4]u8 = undefined;
        var out: [maxSize(37, 21)]u8 = undefined;
        var back: [64 << 10]u8 = undefined;
        var work: [1 << 20]u8 align(16) = undefined;
    };
    for (0..21) |y| for (0..37) |x| {
        S.rgba[(y * 37 + x) * 4 ..][0..4].* = .{ @intCast(x * 6), @intCast(y * 12), @intCast(255 - x * 3 - y * 3), 255 };
    };
    for ([_]u8{ 80, 95 }) |quality| {
        const n = try encodeRGBA(&S.rgba, 37, 21, quality, &S.out);
        const info = try decode.readInfo(S.out[0..n]);
        try decode.decode(S.out[0..n], &info, S.work[0..info.workBytes()], S.back[0..info.outBytes()]);
        var worst: u32 = 0;
        const each = info.outBytes() / (37 * 21);
        for (0..37 * 21) |i| for (0..3) |k| {
            worst = @max(worst, @abs(@as(i32, S.back[i * each + k]) - S.rgba[i * 4 + k]));
        };
        try t.expect(worst < 24);
    }
    try t.expectError(error.BufferTooSmall, encodeRGBA(&S.rgba, 37, 21, 80, S.out[0..700]));
}
