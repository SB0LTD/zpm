//! The picture model from its file, for the processor: matrices stay in the
//! file as they are stored, rows are copied. And new adapters for it.
const std = @import("std");
const gen = @import("image_gen");
const matrix = @import("matrix.sig");
const train = @import("model.sig");
const picture_model = @import("picture_model.sig");
const random = @import("random.sig");
const Memory = @import("memory.sig").Memory;
const Model = picture_model.Model(f32);
const Gguf = gen.weights.Gguf;
const Tensor = gen.weights.Tensor;
pub const Error = error{NotEnoughMemory} || gen.weights.Error;

fn vector(memory: *Memory, t: Tensor) Error![]f32 {
    const out = try memory.take(f32, @intCast(t.values));
    t.read(0, out);
    return out;
}
fn rowsOf(memory: *Memory, t: Tensor, cols: usize) Error!matrix.Rows(f32) {
    var r: matrix.Rows(f32) = .{ .ptr = t.bytes.ptr, .stride = cols };
    switch (t.kind) {
        .f32 => {},
        .f16 => r.kind = .f16,
        .bf16 => r.kind = .bf16,
        .q8_0, .q6_k => {
            // Packed numbers are read 256 at a time.
            if (cols % 256 != 0) return .of((try vector(memory, t)).ptr, cols);
            r.kind = .boxed;
            r.type = if (t.kind == .q8_0) .q8_0 else .q6_k;
        },
    }
    return r;
}
fn plain(memory: *Memory, f: *const Gguf, name: []const u8, out: usize, in: usize) Error!Model.Plain {
    var weight: gen.weights.Name = .{};
    var bias: gen.weights.Name = .{};
    return .{
        .weight = try rowsOf(memory, try f.tensor(try weight.of("{s}.weight", .{name}), &.{ out, in }), in),
        .bias = try vector(memory, try f.tensor(try bias.of("{s}.bias", .{name}), &.{out})),
    };
}

/// `m` has its shape and pool; `file` stays open as long as it is used.
pub fn fromGguf(m: *Model, memory: *Memory, f: *const Gguf) Error!void {
    const s = &m.shape;
    m.picture_in = try plain(memory, f, "x_embedder", s.width, s.patch);
    m.picture_pad = try vector(memory, try f.tensor("x_pad_token", &.{ 1, s.width }));
    m.word_gain = try vector(memory, try f.tensor("cap_embedder.0.weight", &.{s.word_width}));
    m.words_in = try plain(memory, f, "cap_embedder.1", s.width, s.word_width);
    m.word_pad = try vector(memory, try f.tensor("cap_pad_token", &.{ 1, s.width }));
    m.time_in = .{ try plain(memory, f, "t_embedder.mlp.0", s.time_middle, s.time_width), try plain(memory, f, "t_embedder.mlp.2", s.time_width, s.time_middle) };
    m.last_turn = try plain(memory, f, "final_layer.adaLN_modulation.1", s.width, s.time_width);
    m.last = try plain(memory, f, "final_layer.linear", s.patch, s.width);
    m.blocks = try memory.take(Model.Block, s.blocks());
    for (m.blocks, 0..) |*b, l| {
        const r = s.refiners;
        const kind, const i = if (l < r) .{ "noise_refiner", l } else if (l < 2 * r) .{ "context_refiner", l - r } else .{ "layers", l - 2 * r };
        var start: gen.weights.Name = .{};
        const at = try start.of("{s}.{d}", .{ kind, i });
        var name: gen.weights.Name = .{};
        b.* = .{};
        const joint = try rowsOf(memory, try f.tensor(try name.of("{s}.attention.qkv.weight", .{at}), &.{ 3 * s.width, s.width }), s.width);
        for (b.linear[0..3], 0..) |*x, k| {
            x.* = .{ .out = s.width, .in = s.width, .weight = joint };
            x.weight.above = k * s.width;
        }
        for (b.linear[3..], [_][]const u8{ "attention.out", "feed_forward.w1", "feed_forward.w2", "feed_forward.w3" }, [_][2]usize{ .{ s.width, s.width }, .{ s.inner, s.width }, .{ s.width, s.inner }, .{ s.inner, s.width } }) |*x, what, size| {
            x.* = .{ .out = size[0], .in = size[1], .weight = try rowsOf(memory, try f.tensor(try name.of("{s}.{s}.weight", .{ at, what }), &.{ size[0], size[1] }), size[1]) };
        }
        b.q = try vector(memory, try f.tensor(try name.of("{s}.attention.q_norm.weight", .{at}), &.{s.head()}));
        b.k = try vector(memory, try f.tensor(try name.of("{s}.attention.k_norm.weight", .{at}), &.{s.head()}));
        for (&b.norms, [_][]const u8{ "attention_norm1", "attention_norm2", "ffn_norm1", "ffn_norm2" }) |*g, what| {
            g.* = try vector(memory, try f.tensor(try name.of("{s}.{s}.weight", .{ at, what }), &.{s.width}));
        }
        if (l < r or l >= 2 * r) b.turn = try plain(memory, f, try name.of("{s}.adaLN_modulation.0", .{at}), 4 * s.width, s.time_width);
    }
}

pub const Where = struct {
    /// Also the feed-forward halves, not only attention.
    forward: bool = false,
    /// Also the blocks that see only the picture or only the caption.
    refiners: bool = false,
};
/// Adapters that change nothing yet: b is nothing, a is spread evenly as
/// PyTorch begins its matrices.
pub fn adapters(m: *Model, memory: *Memory, rank: usize, key: u64, where: Where) error{NotEnoughMemory}!void {
    m.rank = rank;
    const params = try memory.take(train.Param(f32), 2 * picture_model.module_count * m.blocks.len);
    var n: usize = 0;
    for (m.blocks, 0..) |*b, l| {
        if (l < 2 * m.shape.refiners and !where.refiners) continue;
        for (b.linear[0..if (where.forward) picture_model.module_count else 4]) |*x| {
            const root = 1 / @sqrt(@as(f64, @floatFromInt(x.in)));
            params[n] = .{ .name = "a", .rows = rank, .cols = x.in, .w = try memory.take(f32, rank * x.in), .g = try memory.take(f32, rank * x.in) };
            params[n + 1] = .{ .name = "b", .rows = x.out, .cols = rank, .w = try memory.take(f32, x.out * rank), .g = try memory.take(f32, x.out * rank), .group = .second_factor };
            const own = random.mix(key, n);
            for (params[n].w, 0..) |*w, i| w.* = @floatCast((random.unit(own, i) * 2 - 1) * root);
            x.a = @intCast(n);
            x.b = @intCast(n + 1);
            n += 2;
        }
    }
    m.params = params[0..n];
}
