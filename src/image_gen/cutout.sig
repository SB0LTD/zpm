//! Cuts what stands in front out of a picture: BiRefNet (Zheng et al.,
//! "Bilateral Reference for High-Resolution Dichotomous Image Segmentation",
//! 2024; the model ZhengPeng7/BiRefNet, MIT licence), on the processor.
//!
//! A Swin-L backbone (Liu et al., 2021) sees the picture at 1024 x 1024 and
//! at half of that. The decoder goes from the coarsest features to the
//! finest, and at each size looks at the picture itself once more.
const std = @import("std");
const plain = @import("plain.sig");
const Worker = plain.Worker;
const Map = plain.Map;
const File = plain.File;
const Error = plain.Error;

/// The net sees a square with this side, whatever shape the picture has.
pub const side = 1024;
/// What `Worker.told` counts to.
pub const layers = 2 * 24 + 5 * 5 + 1;
/// Enough memory for a worker.
pub const work_bytes = 1 << 30;

const window = 12;
const per_window = window * window;
const head = 32;
const depths = [4]usize{ 2, 2, 18, 2 };
const channels = [4]usize{ 192, 384, 768, 1536 };

/// `image` [1024][1024][3], as `plain.normalised` gives it. Writes how much
/// each place belongs to what is in front, 0 to 1.
pub fn run(w: *Worker, file: *const File, image: Map, alpha: []f32) Error!void {
    std.debug.assert(image.h == side and image.w == side and image.c == 3 and alpha.len == side * side);
    var x: [4]Map = undefined;
    for (&x, channels, 0..) |*m, c, i| m.* = try w.map(@as(usize, side) >> @intCast(i + 2), @as(usize, side) >> @intCast(i + 2), 2 * c);
    try backbone(w, file, image, &x, false);
    {
        const mark = w.used;
        defer w.used = mark;
        const half = try w.map(side / 2, side / 2, 3);
        try w.stretch(image, half);
        try backbone(w, file, half, &x, true);
    }
    for (x, [_][]const u8{ "x1", "x2", "x3", "x4" }) |m, name| w.show(name, m);

    // The coarsest features gain all finer ones, and are pressed together.
    var p = try w.map(32, 32, 2 * channels[3]);
    {
        const mark = w.used;
        defer w.used = mark;
        const all = try w.map(32, 32, 5760);
        var at: usize = 0;
        for (x[0..3]) |m| {
            const small = try w.map(32, 32, m.c);
            try w.stretch(m, small);
            plain.put(small, all, at);
            at += m.c;
        }
        plain.put(x[3], all, at);
        try block(w, file, all, p, "squeeze_module.0", .{});
    }
    w.show("squeezed", p);

    // Block 4 to block 1; what each takes from the picture, and gives.
    const own = [4]usize{ 384, 384, 192, 96 };
    const names = [_][]const u8{ "p4", "p3", "p2", "p1" };
    for (0..4) |i| {
        const number = 4 - i;
        const in = p;
        // Block 4 works at the size of what it is given.
        const h = if (i == 0) in.h else in.h * 2;
        const c = if (i == 0) in.c else x[3 - i].c;
        const out = try w.map(h, h, if (i == 3) 192 else x[2 - i].c);
        const mark = w.used;
        defer w.used = mark;
        const all = try w.map(h, h, c + own[i]);
        if (i == 0) plain.put(in, all, 0) else {
            const inner = w.used;
            defer w.used = inner;
            const up = try w.map(h, h, c);
            try w.stretch(in, up);
            const beside = try w.map(h, h, c);
            try w.conv(file, x[3 - i], beside, .{ .k = 1 }, "decoder.lateral_block{d}.conv", .{number + 1});
            plain.add(up.x, beside.x, 1);
            plain.put(up, all, 0);
        }
        {
            const inner = w.used;
            defer w.used = inner;
            const cut = try patches(w, image, h);
            const some = try w.map(h, h, 64);
            try w.conv(file, cut, some, .{ .k = 3, .pad = 1 }, "decoder.ipt_blk{d}.conv1", .{number + 1});
            const seen = try w.map(h, h, own[i]);
            try w.conv(file, some, seen, .{ .k = 3, .pad = 1 }, "decoder.ipt_blk{d}.conv_out", .{number + 1});
            plain.put(seen, all, c);
        }
        try block(w, file, all, out, "decoder.decoder_block{d}", .{number});
        // Blocks 4 to 2 weigh each place by where they think edges are.
        if (i != 3) {
            const some = try w.map(h, h, 16);
            try w.conv(file, out, some, .{ .k = 3, .pad = 1 }, "decoder.gdt_convs_{d}.0", .{number});
            try w.batchNorm(file, some, true, "decoder.gdt_convs_{d}.1", .{number});
            const weight = try w.map(h, h, 1);
            try w.conv(file, some, weight, .{ .k = 1 }, "decoder.gdt_convs_attn_{d}.0", .{number});
            try w.bend(weight.x, .sigmoid);
            for (weight.x, 0..) |by, k| for (out.x[k * out.c ..][0..out.c]) |*v| {
                v.* *= by;
            };
        }
        w.show(names[i], out);
        p = out;
    }

    // The last matrix takes 192 channels of `p`, enlarged, and 48 from the
    // picture. It is linear, as is the enlarging and the convolution that
    // makes the 48: so it comes before the one and into the other, and no
    // 240 channels of the whole size are ever there.
    const last = try w.kernel(file, 240, 1, 1, "decoder.conv_out1.0", .{});
    const small = try w.map(p.h, p.w, 1);
    try w.dense(p, small, last[0..192], null);
    const big = try w.map(side, side, 1);
    try w.stretch(small, big);
    const some = try w.map(side, side, 64);
    try w.conv(file, image, some, .{ .k = 3, .pad = 1 }, "decoder.ipt_blk1.conv1", .{});
    const of_picture = try w.kernel(file, 64, 48, 3, "decoder.ipt_blk1.conv_out", .{});
    const of_picture_bias = try w.numbers(file, &.{48}, "decoder.ipt_blk1.conv_out.bias", .{});
    var bias = (try w.numbers(file, &.{1}, "decoder.conv_out1.0.bias", .{}))[0];
    var matrix: [3 * 3 * 64]f32 = @splat(0);
    for (last[192..], 0..) |by, o| {
        plain.add(&matrix, of_picture[o * matrix.len ..][0..matrix.len], by);
        bias += by * of_picture_bias[o];
    }
    const result: Map = .{ .h = side, .w = side, .c = 1, .x = alpha };
    try w.convolve(some, result, .{ .k = 3, .pad = 1 }, &matrix, &.{bias});
    plain.add(alpha, big.x, 1);
    w.show("logits", result);
    try w.bend(alpha, .sigmoid);
    try w.told();
}

/// The picture cut into `h` x `h` places, each with all its pixels as
/// channels: colour first, then down, then right.
fn patches(w: *Worker, image: Map, h: usize) Error!Map {
    const g = image.h / h;
    const out = try w.map(h, h, 3 * g * g);
    // A place holds the pixels that lie `h` apart: the picture seen g x g
    // times in small, as the model's code cuts it.
    for (0..h) |y| for (0..h) |x| {
        const to = out.at(y, x);
        for (0..g) |v| for (0..g) |u| for (image.at(v * h + y, u * h + x), 0..) |value, c| {
            to[(c * g + v) * g + u] = value;
        };
    };
    return out;
}

/// BasicDecBlk of the model's code: 64 channels between, looked at with
/// four deformable convolutions and the middle of all.
fn block(w: *Worker, file: *const File, in: Map, out: Map, comptime name: []const u8, args: anytype) Error!void {
    const mark = w.used;
    defer w.used = mark;
    const few = try w.map(in.h, in.w, 64);
    try w.conv(file, in, few, .{ .k = 3, .pad = 1 }, name ++ ".conv_in", args);
    try w.batchNorm(file, few, true, name ++ ".bn_in", args);
    const seen = try w.map(in.h, in.w, 64);
    @memset(seen.x, 0);
    {
        const inner = w.used;
        defer w.used = inner;
        const each = 256;
        const join = try w.kernel(file, 5 * each, 64, 1, name ++ ".dec_att.conv1", args);
        const part = try w.map(in.h, in.w, each);
        inline for (.{ ".dec_att.aspp1", ".dec_att.aspp_deforms.0", ".dec_att.aspp_deforms.1", ".dec_att.aspp_deforms.2" }, .{ 1, 1, 3, 7 }, 0..) |own, k, i| {
            const own_mark = w.used;
            defer w.used = own_mark;
            const offsets = try w.map(in.h, in.w, 2 * k * k);
            try w.conv(file, few, offsets, .{ .k = k, .pad = k / 2 }, name ++ own ++ ".atrous_conv.offset_conv", args);
            const shares = try w.map(in.h, in.w, k * k);
            try w.conv(file, few, shares, .{ .k = k, .pad = k / 2 }, name ++ own ++ ".atrous_conv.modulator_conv", args);
            try w.bend(shares.x, .sigmoid);
            for (shares.x) |*v| v.* *= 2;
            const matrix = try w.kernel(file, 64, each, k, name ++ own ++ ".atrous_conv.regular_conv", args);
            try w.deformed(few, part, k, matrix, offsets, shares);
            try w.batchNorm(file, part, true, name ++ own ++ ".bn", args);
            try w.denseOnto(part, seen, join, i * each, 5 * each);
            try w.told();
        }
        const middle = try w.map(1, 1, 64);
        for (middle.x, 0..) |*v, c| {
            var sum: f64 = 0;
            for (0..few.h * few.w) |i| sum += few.x[i * 64 + c];
            v.* = @floatCast(sum / @as(f64, @floatFromInt(few.h * few.w)));
        }
        const wide = try w.map(1, 1, each);
        const matrix = try w.kernel(file, 64, each, 1, name ++ ".dec_att.global_avg_pool.1", args);
        try w.dense(middle, wide, matrix, null);
        try w.batchNorm(file, wide, true, name ++ ".dec_att.global_avg_pool.2", args);
        const everywhere = try w.map(1, 1, 64);
        @memset(everywhere.x, 0);
        try w.denseOnto(wide, everywhere, join, 4 * each, 5 * each);
        for (0..seen.h * seen.w) |i| plain.add(seen.x[i * 64 ..][0..64], everywhere.x, 1);
        try w.batchNorm(file, seen, true, name ++ ".dec_att.bn1", args);
        try w.told();
    }
    try w.conv(file, seen, out, .{ .k = 3, .pad = 1 }, name ++ ".conv_out", args);
    try w.batchNorm(file, out, false, name ++ ".bn_out", args);
}

/// Swin-L. What each stage gives goes to `out`: from the whole picture into
/// the first half of its channels, from the small one, enlarged, into the
/// second.
fn backbone(w: *Worker, file: *const File, image: Map, out: *const [4]Map, second: bool) Error!void {
    const mark = w.used;
    defer w.used = mark;
    var x = try w.map(image.h / 4, image.w / 4, channels[0]);
    try w.conv(file, image, x, .{ .k = 4, .stride = 4 }, "bb.patch_embed.proj", .{});
    try w.layerNorm(file, x, 1e-5, "bb.patch_embed.norm", .{});
    for (depths, channels, 0..) |depth, c, s| {
        for (0..depth) |b| {
            try swin(w, file, x, s, b);
            try w.told();
        }
        const next = if (s == 3) x else try w.map(x.h / 2, x.w / 2, 2 * c);
        const inner = w.used;
        defer w.used = inner;
        {
            const own = w.used;
            defer w.used = own;
            const given = try w.map(x.h, x.w, c);
            @memcpy(given.x, x.x);
            try w.layerNorm(file, given, 1e-5, "bb.norm{d}", .{s});
            if (second) {
                const up = try w.map(out[s].h, out[s].w, c);
                try w.stretch(given, up);
                plain.put(up, out[s], c);
            } else plain.put(given, out[s], 0);
        }
        if (s == 3) break;
        // Four places become one.
        const four = try w.map(next.h, next.w, 4 * c);
        for (0..next.h) |y| for (0..next.w) |u| for ([4][2]usize{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 } }, 0..) |step, i| {
            @memcpy(four.at(y, u)[i * c ..][0..c], x.at(2 * y + step[0], 2 * u + step[1]));
        };
        try w.layerNorm(file, four, 1e-5, "bb.layers.{d}.downsample.norm", .{s});
        try w.linear(file, four, next, false, "bb.layers.{d}.downsample.reduction", .{s});
        x = next;
    }
}

/// One block of Swin: attention inside of windows, every other time moved by
/// half a window, then two matrices.
fn swin(w: *Worker, file: *const File, x: Map, s: usize, b: usize) Error!void {
    const mark = w.used;
    defer w.used = mark;
    const c = x.c;
    const heads = c / head;
    const y = try w.map(x.h, x.w, c);
    @memcpy(y.x, x.x);
    try w.layerNorm(file, y, 1e-5, "bb.layers.{d}.blocks.{d}.norm1", .{ s, b });
    {
        const inner = w.used;
        defer w.used = inner;
        const job: Windows = .{
            .in = y,
            .onto = x,
            .heads = heads,
            .shift = if (b % 2 == 0) 0 else window / 2,
            .high = (x.h + window - 1) / window * window,
            .wide = (x.w + window - 1) / window * window,
            .matrix = try w.numbers(file, &.{ 3 * c, c }, "bb.layers.{d}.blocks.{d}.attn.qkv.weight", .{ s, b }),
            .bias = try w.numbers(file, &.{3 * c}, "bb.layers.{d}.blocks.{d}.attn.qkv.bias", .{ s, b }),
            .back = try w.numbers(file, &.{ c, c }, "bb.layers.{d}.blocks.{d}.attn.proj.weight", .{ s, b }),
            .back_bias = try w.numbers(file, &.{c}, "bb.layers.{d}.blocks.{d}.attn.proj.bias", .{ s, b }),
            .places = try w.numbers(file, &.{ (2 * window - 1) * (2 * window - 1), heads }, "bb.layers.{d}.blocks.{d}.attn.relative_position_bias_table", .{ s, b }),
        };
        try w.share(job.high / window * (job.wide / window), 6 * per_window * c + plain.attendRoom(per_window, head), &job);
    }
    @memcpy(y.x, x.x);
    try w.layerNorm(file, y, 1e-5, "bb.layers.{d}.blocks.{d}.norm2", .{ s, b });
    try w.feed(file, y, x, 4 * c, .gelu, "bb.layers.{d}.blocks.{d}.mlp", .{ s, b });
}

const Windows = struct {
    in: Map,
    onto: Map,
    heads: usize,
    shift: usize,
    /// Filled up with zeros to whole windows.
    high: usize,
    wide: usize,
    matrix: []const f32,
    bias: []const f32,
    back: []const f32,
    back_bias: []const f32,
    /// By how far two tokens are apart, for each head.
    places: []const f32,

    pub fn run(j: *const Windows, part: usize, scratch: []f32) void {
        const c = j.in.c;
        const n = per_window;
        const top = part / (j.wide / window) * window;
        const left = (part % (j.wide / window)) * window;
        const own = scratch[0 .. n * c];
        for (0..n) |i| {
            const to = own[i * c ..][0..c];
            if (j.placeOf(top, left, i)) |p| @memcpy(to, j.in.x[p * c ..][0..c]) else @memset(to, 0);
        }
        var lists: [3][]f32 = undefined;
        for (&lists, 0..) |*list, k| {
            list.* = scratch[(1 + k) * n * c ..][0 .. n * c];
            plain.clear(list.*, c, j.bias[k * c ..][0..c]);
            plain.dots(list.ptr, c, own.ptr, c, n, j.matrix.ptr + k * c * c, c, c, c);
        }
        const mixed = scratch[4 * n * c ..][0 .. n * c];
        const own_places: Biases = .{ .of = j, .top = top, .left = left };
        plain.attend(n, c, j.heads, .{ lists[0], lists[1], lists[2] }, mixed, scratch[6 * n * c ..], &own_places);
        const result = scratch[5 * n * c ..][0 .. n * c];
        plain.clear(result, c, j.back_bias);
        plain.dots(result.ptr, c, mixed.ptr, c, n, j.back.ptr, c, c, c);
        for (0..n) |i| if (j.placeOf(top, left, i)) |p| plain.add(j.onto.x[p * c ..][0..c], result[i * c ..][0..c], 1);
    }
    /// Of a window's token in the features; null beyond their border.
    fn placeOf(j: *const Windows, top: usize, left: usize, i: usize) ?usize {
        const y = (top + i / window + j.shift) % j.high;
        const x = (left + i % window + j.shift) % j.wide;
        return if (y < j.in.h and x < j.in.w) y * j.in.w + x else null;
    }
    /// Moved windows at the border hold parts that are not neighbours.
    fn region(j: *const Windows, at: usize, all: usize) usize {
        if (j.shift == 0 or at < all - window) return 0;
        return if (at < all - j.shift) 1 else 2;
    }

    const Biases = struct {
        of: *const Windows,
        top: usize,
        left: usize,

        pub fn bias(b: *const Biases, h: usize, scores: []f32) void {
            const j = b.of;
            const reach = 2 * window - 1;
            for (0..per_window) |a| {
                const ay = a / window;
                const ax = a % window;
                const row = scores[a * per_window ..][0..per_window];
                for (row, 0..) |*v, t| {
                    const ty = t / window;
                    const tx = t % window;
                    v.* += j.places[((ay + window - 1 - ty) * reach + ax + window - 1 - tx) * j.heads + h];
                    if (j.shift != 0 and (j.region(b.top + ay, j.high) != j.region(b.top + ty, j.high) or j.region(b.left + ax, j.wide) != j.region(b.left + tx, j.wide))) v.* -= 100;
                }
            }
        }
    };
};

test "the picture in places" {
    const Pool = @import("task_pool").Pool;
    const S = struct {
        var pool: Pool = .{};
        var memory: [1 << 16]u8 align(4096) = undefined;
    };
    var w: Worker = .{ .pool = &S.pool, .memory = &S.memory };
    const image = try w.map(4, 4, 3);
    for (image.x, 0..) |*x, i| x.* = @floatFromInt(i);
    const cut = try patches(&w, image, 2);
    // Place (0, 1): colour 0 of the pixels (0, 1), (0, 3), (2, 1), (2, 3).
    try std.testing.expectEqualSlices(f32, &.{ 3, 9, 27, 33 }, cut.at(0, 1)[0..4]);
    try std.testing.expectEqual(4, cut.at(0, 1)[4]);
}

test "moved windows keep apart what is not together" {
    const j: Windows = .{ .in = .{ .h = 32, .w = 32, .c = 1, .x = &.{} }, .onto = undefined, .heads = 1, .shift = 6, .high = 36, .wide = 36, .matrix = &.{}, .bias = &.{}, .back = &.{}, .back_bias = &.{}, .places = &.{} };
    try std.testing.expectEqual(0, j.region(23, 36));
    try std.testing.expectEqual(1, j.region(24, 36));
    try std.testing.expectEqual(1, j.region(29, 36));
    try std.testing.expectEqual(2, j.region(30, 36));
    // The last window: its token 7 rows down comes from the top.
    try std.testing.expectEqual(@as(?usize, 1 * 32 + 30), j.placeOf(24, 24, 7 * 12 + 0));
    try std.testing.expectEqual(null, j.placeOf(24, 24, 2 * 12));
}
