//! What is said, as rows of numbers with little of the speaker in them, 50 a
//! second: ContentVec (paper 2204.09224), a HuBERT (2106.07447) that was
//! taught not to hear who speaks.
//!
//! Layers and names after transformers' modeling_hubert.py (Apache-2.0),
//! written anew here; which layer a voice wants after RVC's infer/hubert.py
//! (MIT License, Copyright (c) 2023 liujing04, 源文雨, Ftps). The weights are
//! those of ContentVec, github.com/auspicious3000/contentvec (MIT License,
//! "Copyright (c) 2019", no name given there).
const std = @import("std");
const gen = @import("image_gen");
const hand = @import("../voices/hand.sig");
const Hand = hand.Hand;
const Filter = hand.Filter;
const Name = gen.weights.Name;
pub const Error = hand.Error;

pub const wide = 768;
/// Numbers of a row for the voices of version 1.
pub const narrow = 256;
const ears = 512;
const heads = wide / hand.lanes;
const layers = 12;
/// The layer that version 1 reads.
const early = 9;
const hidden = 4 * wide;
const epsilon = 1e-5;
const reaches = [_]u64{ 10, 3, 3, 3, 3, 2, 2 };
const steps = [_]u64{ 5, 2, 2, 2, 2, 2, 2 };
/// A row knows where it is by what lies around it, in groups of channels.
const span = 128;
const groups = 16;
const group = wide / groups;

/// Samples at 16 kHz for each row, and the most that are read at once.
pub const frame = 320;
pub const max_samples = 30 * 16_000;
pub const max_rows = max_samples / frame;

/// Rows for so many samples.
pub fn count(samples: usize) usize {
    var n = samples;
    for (reaches, steps) |r, s| n = if (n < r) 0 else (n - @as(usize, @intCast(r))) / @as(usize, @intCast(s)) + 1;
    return n;
}

const Block = struct {
    attention: hand.Attention,
    first: u64,
    up: Filter,
    down: Filter,
    second: u64,
};

pub const Said = struct {
    ears: [reaches.len]Filter = undefined,
    /// Scale and shift of the first one's norm, on this side.
    loud: [2][ears]f32 = undefined,
    before: u64 = 0,
    in: Filter = .{},
    around: Filter = .{},
    top: u64 = 0,
    blocks: [layers]Block = undefined,
    last: Filter = .{},

    pub fn load(self: *Said, l: *hand.Loader) Error!void {
        var name: Name = .{};
        for (&self.ears, reaches, 0..) |*f, r, i| {
            f.* = try l.filter(try name.of("feature_extractor.conv_layers.{d}.", .{i}), "conv", false, ears, if (i == 0) 1 else ears, r);
        }
        if (!l.count) inline for (.{ "weight", "bias" }, 0..) |end, i| {
            (try l.file.tensor("feature_extractor.conv_layers.0.layer_norm." ++ end, &.{ears})).read(0, &self.loud[i]);
        };
        self.before = try l.affine("feature_projection.", "layer_norm", ears, 1);
        self.in = try l.matrix("feature_projection.", "projection", true, wide, ears);
        self.around = try places(l);
        self.top = try l.affine("encoder.", "layer_norm", wide, 1);
        for (&self.blocks, 0..) |*b, i| {
            const own = try name.of("encoder.layers.{d}.", .{i});
            b.* = .{
                .attention = .{
                    .qkv = try l.stack(own, &.{ "attention.q_proj", "attention.k_proj", "attention.v_proj" }, &.{ true, true, true }, wide, wide),
                    .out = try l.matrix(own, "attention.out_proj", true, wide, wide),
                    .heads = heads,
                },
                .first = try l.affine(own, "layer_norm", wide, 1),
                .up = try l.matrix(own, "feed_forward.intermediate_dense", true, hidden, wide),
                .down = try l.matrix(own, "feed_forward.output_dense", true, wide, hidden),
                .second = try l.affine(own, "final_layer_norm", wide, 1),
            };
        }
        self.last = try l.matrix("", "final_proj", true, narrow, wide);
    }
    /// The long filter, whose lengths are kept for each place instead of
    /// each output. [out][place][in of its group].
    fn places(l: *hand.Loader) Error!Filter {
        const S = struct {
            var raw: [group * span]f32 = undefined;
            var line: [group * span]f32 = undefined;
            var half: [group * span]f16 = undefined;
            var by: [span]f32 = undefined;
        };
        const own = "encoder.pos_conv_embed.conv";
        const d = l.h.d;
        const kind = l.h.kind();
        const each = group * span;
        const f: Filter = .{
            .w = try d.take(wide * each * hand.width(kind)),
            .bias = try l.vector(own, ".bias", &.{wide}),
            .in = group,
            .out = group,
            .places = span,
            .kind = kind,
        };
        if (l.count) return f;
        const v = try l.file.tensor(own ++ ".parametrizations.weight.original1", &.{ wide, group, span });
        (try l.file.tensor(own ++ ".parametrizations.weight.original0", &.{ 1, 1, span })).read(0, &S.by);
        var sums: [span]f64 = @splat(0);
        for (0..wide) |o| {
            v.read(o * each, &S.raw);
            for (S.raw, 0..) |x, i| sums[i % span] += @as(f64, x) * x;
        }
        for (&S.by, sums) |*x, sum| x.* = if (sum > 0) @floatCast(@as(f64, x.*) / @sqrt(sum)) else 0;
        for (0..wide) |o| {
            v.read(o * each, &S.raw);
            for (0..group) |c| for (S.by, 0..) |by, j| {
                S.line[j * group + c] = S.raw[c * span + j] * by;
            };
            const to = f.w + o * each * hand.width(kind);
            if (kind == .f32) {
                try l.h.s.send(to, &S.line);
            } else {
                for (S.line, &S.half) |x, *y| y.* = @floatCast(x);
                try d.put(to, std.mem.sliceAsBytes(&S.half));
            }
        }
        try l.tell(v.values);
        return f;
    }

    /// Memory for half a minute: the first filter makes 96,000 rows, which
    /// are there twice while their mean is looked for.
    pub fn need() u64 {
        const rows = (max_samples - 10) / 5 + 1;
        return 2 * rows * ears * 4 + max_samples * 4 + (32 << 20) + (16 << 20);
    }

    /// x at 16 kHz, at most half a minute, to out[count(x.len)][form], with
    /// `form` 768 for the last layer, 256 for what version 1 reads.
    pub fn hear(self: *const Said, h: *const Hand, x: []const f32, form: u64, out: []f32) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const n: u64 = count(x.len);
        std.debug.assert(x.len <= max_samples and n != 0 and out.len == n * form and (form == wide or form == narrow));
        const kind = h.kind();
        const heard = try d.take(n * ears * 4);
        try self.listen(h, x, heard, n);
        const y = try d.take(n * wide * 4);
        const z = try d.take(n * wide * 4);
        const read = try d.take(n * wide * hand.width(kind));
        try h.norm(heard, n, ears, epsilon, self.before, kind, read);
        try h.apply(&self.in, read, n, 0, y, 0);
        for (0..groups) |g| {
            // Its bias comes behind, for all groups at once.
            const f: Filter = .{ .w = self.around.w + g * group * group * span * hand.width(kind), .in = group, .out = group, .places = span, .kind = kind };
            try h.slide(&f, y + g * group * 4, n, n, .{ .before = span / 2, .line = wide, .out_line = wide }, z + g * group * 4);
        }
        try h.s.bias(z, self.around.bias, n, wide);
        try h.bendHere(z, .gelu, 0, n * wide);
        try h.s.add(y, z, n * wide);
        try h.norm(y, n, wide, epsilon, self.top, .f32, y);
        const up = try d.take(n * hidden * 4);
        const bent = try d.take(n * hidden * hand.width(kind));
        const deep: usize = if (form == narrow) early else layers;
        for (self.blocks[0..deep]) |*b| {
            // Here the norms come behind each half, not before it.
            try h.narrow(y, n * wide, read);
            try b.attention.run(h, read, n, 0, z);
            try h.s.add(y, z, n * wide);
            try h.norm(y, n, wide, epsilon, b.first, .f32, y);
            try h.narrow(y, n * wide, read);
            try h.apply(&b.up, read, n, 0, up, 0);
            try h.bend(up, .gelu, 0, 1, n * hidden, kind, bent);
            try h.apply(&b.down, bent, n, 0, z, 0);
            try h.s.add(y, z, n * wide);
            try h.norm(y, n, wide, epsilon, b.second, .f32, y);
            try d.breathe();
        }
        if (form == narrow) {
            try h.narrow(y, n * wide, read);
            try h.apply(&self.last, read, n, 0, z, 0);
        }
        try d.get(std.mem.sliceAsBytes(out), if (form == narrow) z else y);
    }
    /// The seven filters, to out[n][ears].
    fn listen(self: *const Said, h: *const Hand, x: []const f32, out: u64, n: u64) Error!void {
        const S = struct {
            var moments: [ears][2]f32 = undefined;
            var by: [ears][2]f32 = undefined;
        };
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        var rows: u64 = (x.len - reaches[0]) / steps[0] + 1;
        const in = try d.take(x.len * 4);
        try h.s.send(in, x);
        var now = try d.take(rows * ears * 4);
        var next = try d.take(rows * ears * 4);
        try h.slide(&self.ears[0], in, x.len, rows, .{ .stride = steps[0] }, now);
        {
            // Each channel to a mean of 0 and a deviation of 1 over all of
            // the time.
            const inside = d.used;
            defer d.used = inside;
            const moments = try d.take(ears * 8);
            const by = try d.take(ears * 8);
            try h.s.run(.crossed, rows * ears, .{ .p = .{ now, next, 0, 0, 0, 0 }, .n = .{ @intCast(rows), ears, 1, 0, 0, 0, 0, 0, 0, 0 } });
            try d.run(.row_moments, ears, .{ .p = .{ next, moments, 0, 0, 0, 0 }, .n = .{ @intCast(rows), 0, 0, 0, 0, 0, 0, 0, 0, 0 }, .f = .{ epsilon, 0 } });
            try d.get(std.mem.sliceAsBytes(&S.moments), moments);
            for (&S.by, S.moments, self.loud[0], self.loud[1]) |*o, m, scale, shift| {
                const factor = m[1] * scale;
                o.* = .{ factor, shift - m[0] * factor };
            }
            try d.put(by, std.mem.sliceAsBytes(&S.by));
            try h.batch(now, rows, ears, by, now);
            // (the memory above the mark is used again at once)
            try d.breathe();
        }
        try h.bendHere(now, .gelu, 0, rows * ears);
        for (self.ears[1..], reaches[1..], steps[1..]) |*f, r, s| {
            const made = (rows - r) / s + 1;
            try h.slide(f, now, rows, made, .{ .stride = s }, next);
            try h.bendHere(next, .gelu, 0, made * ears);
            std.mem.swap(u64, &now, &next);
            rows = made;
        }
        std.debug.assert(rows == n);
        try h.s.copy(now, out, n * ears);
        try d.breathe();
    }
};

test "rvc: rows for so much sound" {
    const t = std.testing;
    // The makers' paper: 49 rows for a second, one for 25 ms.
    try t.expectEqual(@as(usize, 49), count(16_000));
    try t.expectEqual(@as(usize, 1), count(400));
    try t.expectEqual(@as(usize, 0), count(399));
    try t.expectEqual(@as(usize, max_rows - 1), count(max_samples));
}
