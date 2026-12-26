//! Bicubic resizing with antialiasing, 8-bit RGB in and out, as PyTorch does
//! it: `interpolate(mode="bicubic", antialias=True)` on uint8, which is what
//! transformers' fast image processors resize with through torchvision.
//!
//! PyTorch took it from Pillow (aten/src/ATen/native/cpu/UpSampleKernel.cpp,
//! `compute_indices_int16_weights_aa`; Pillow's Resample.c): a = -0.5, the
//! kernel stretched when shrinking, weights as int16 with as many bits as
//! the largest allows, rows first, columns second, rounded after each.
//!
//! No heap: `workBytes` of caller memory.
const std = @import("std");

pub const Error = error{NoRoom};

const Side = struct {
    in: usize,
    out: usize,
    taps: usize,
    scale: f64,

    fn of(in: usize, out: usize) Side {
        const scale = @as(f64, @floatFromInt(in)) / @as(f64, @floatFromInt(out));
        return .{ .in = in, .out = out, .scale = scale, .taps = @as(usize, @intFromFloat(@ceil(2 * @max(scale, 1)))) * 2 + 1 };
    }
    fn bytes(self: Side) usize {
        // Weights, and first input and count for each output.
        return std.mem.alignForward(usize, self.out * (self.taps * 2 + 8), 64);
    }
};

const Weights = struct {
    side: Side,
    values: []i16,
    spans: [][2]u32,
    shift: u5,

    fn make(side: Side, work: []align(64) u8) Weights {
        const spans: [][2]u32 = @ptrCast(@alignCast(work[0 .. side.out * 8]));
        const values: []i16 = @ptrCast(@alignCast(work[side.out * 8 ..][0 .. side.out * side.taps * 2]));
        // Twice: the largest weight decides how the rest are rounded.
        var largest: f64 = 0;
        for (0..side.out) |i| largest = @max(largest, one(side, i, 0, values, spans));
        var shift: u5 = 0;
        while (shift < 22) : (shift += 1) {
            if (0.5 + largest * @as(f64, @floatFromInt(@as(u32, 1) << (shift + 1))) >= 32768) break;
        }
        for (0..side.out) |i| _ = one(side, i, shift, values, spans);
        return .{ .side = side, .values = values, .spans = spans, .shift = shift };
    }

    fn one(side: Side, i: usize, shift: u5, values: []i16, spans: [][2]u32) f64 {
        const stretch = @max(side.scale, 1);
        const support = 2 * stretch;
        const center = side.scale * (@as(f64, @floatFromInt(i)) + 0.5);
        const first: usize = @intFromFloat(@max(@trunc(center - support + 0.5), 0));
        const end: usize = @min(@as(usize, @intFromFloat(@trunc(center + support + 0.5))), side.in);
        const count = end - first;
        var total: f64 = 0;
        for (first..end) |x| total += cubic((@as(f64, @floatFromInt(x)) - center + 0.5) / stretch);
        var largest: f64 = 0;
        for (first..end, 0..) |x, k| {
            const w = cubic((@as(f64, @floatFromInt(x)) - center + 0.5) / stretch) / total;
            largest = @max(largest, w);
            const scaled = w * @as(f64, @floatFromInt(@as(u32, 1) << shift));
            if (shift != 0) values[i * side.taps + k] = @intFromFloat(@trunc(scaled + @as(f64, if (w < 0) -0.5 else 0.5)));
        }
        spans[i] = .{ @intCast(first), @intCast(count) };
        return largest;
    }
};

fn cubic(value: f64) f64 {
    const a = -0.5;
    const x = @abs(value);
    if (x < 1) return ((a + 2) * x - (a + 3)) * x * x + 1;
    if (x < 2) return (((x - 5) * x + 8) * x - 4) * a;
    return 0;
}

pub fn workBytes(in_width: usize, in_height: usize, width: usize, height: usize) usize {
    return Side.of(in_width, width).bytes() + Side.of(in_height, height).bytes() + in_height * width * 3;
}

/// `in` to `out`, RGB rows without gaps.
pub fn resize(in: []const u8, in_width: usize, in_height: usize, out: []u8, width: usize, height: usize, work: []align(64) u8) Error!void {
    if (work.len < workBytes(in_width, in_height, width, height) or out.len < width * height * 3) return error.NoRoom;
    const across = Side.of(in_width, width);
    const down = Side.of(in_height, height);
    const middle = if (in_width == width) in[0 .. width * in_height * 3] else blk: {
        const w: Weights = .make(across, work);
        const to = work[across.bytes() + down.bytes() ..][0 .. in_height * width * 3];
        for (0..in_height) |y| rowPass(&w, in[y * in_width * 3 ..][0 .. in_width * 3], to[y * width * 3 ..][0 .. width * 3]);
        break :blk to;
    };
    if (in_height == height) {
        @memcpy(out[0 .. width * height * 3], middle);
        return;
    }
    const w: Weights = .make(down, @alignCast(work[across.bytes()..]));
    for (0..height) |y| columnPass(&w, y, middle, width * 3, out[y * width * 3 ..][0 .. width * 3]);
}

fn rowPass(w: *const Weights, in: []const u8, out: []u8) void {
    const half = @as(i32, 1) << (w.shift - 1);
    for (w.spans, 0..) |span, x| {
        var sums: @Vector(4, i32) = @splat(half);
        const weights = w.values[x * w.side.taps ..][0..span[1]];
        for (weights, span[0]..) |weight, at| {
            const p = in[at * 3 ..][0..3];
            sums += @Vector(4, i32){ p[0], p[1], p[2], 0 } * @as(@Vector(4, i32), @splat(weight));
        }
        const pixel: [4]i32 = sums >> @splat(w.shift);
        for (out[x * 3 ..][0..3], pixel[0..3]) |*o, v| o.* = @intCast(std.math.clamp(v, 0, 255));
    }
}

fn columnPass(w: *const Weights, y: usize, in: []const u8, stride: usize, out: []u8) void {
    const V = @Vector(16, i32);
    const span = w.spans[y];
    const weights = w.values[y * w.side.taps ..][0..span[1]];
    const half = @as(i32, 1) << (w.shift - 1);
    var x: usize = 0;
    while (x + 16 <= stride) : (x += 16) {
        var sums: V = @splat(half);
        for (weights, span[0]..) |weight, row| sums += @as(V, @as(@Vector(16, u8), in[row * stride + x ..][0..16].*)) * @as(V, @splat(weight));
        const v = @min(@max(sums >> @splat(w.shift), @as(V, @splat(0))), @as(V, @splat(255)));
        out[x..][0..16].* = @as(@Vector(16, u8), @intCast(v));
    }
    while (x < stride) : (x += 1) {
        var sum = half;
        for (weights, span[0]..) |weight, row| sum += @as(i32, in[row * stride + x]) * weight;
        out[x] = @intCast(std.math.clamp(sum >> w.shift, 0, 255));
    }
}

test "a flat picture stays flat" {
    const in: [40 * 30 * 3]u8 = @splat(201);
    var out: [16 * 50 * 3]u8 = undefined;
    var work: [8192]u8 align(64) = undefined;
    try resize(&in, 40, 30, &out, 16, 50, &work);
    for (out) |v| try std.testing.expectEqual(201, v);
}
