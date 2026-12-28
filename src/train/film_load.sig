//! Wan's transformer from its file, for training, and adapters for it. The
//! file is a GGUF, or safetensors with the names of the model's makers or of
//! diffusers; `src/video_gen` reads both.
//!
//! Only models that make a clip from words are taken: those that follow a
//! first picture in channels of their own, or a film, have other parts.
const std = @import("std");
const gen = @import("image_gen");
const video = @import("video_gen");
const safetensors = @import("safetensors");
const film_model = @import("film_model.sig");
const picture_load = @import("picture_load.sig");
const train = @import("model.sig");
const Memory = @import("memory.sig").Memory;
const Model = film_model.Model(f32);
const Gguf = video.files.Gguf;
const Name = gen.weights.Name;
const wrong = gen.weights.wrong;
pub const Error = picture_load.Error || video.files.Error;

/// The models that this was made for, told by their size.
pub const Kind = enum {
    wan22_5b,
    wan21_1b,

    pub fn of(s: *const film_model.Shape) ?Kind {
        if (s.deep == 48 and s.width == 3072 and s.layers == 30) return .wan22_5b;
        if (s.deep == 16 and s.width == 1536 and s.layers == 30) return .wan21_1b;
        return null;
    }
    /// As the studio names them.
    pub fn id(k: Kind) []const u8 {
        return switch (k) {
            .wan22_5b => "wan2.2-ti2v-5b",
            .wan21_1b => "wan2.1-t2v-1.3b",
        };
    }
    /// Pictures of a second of the clips it was made with.
    pub fn speed(k: ?Kind) usize {
        return switch (k orelse return 16) {
            .wan22_5b => 24,
            .wan21_1b => 16,
        };
    }
};

/// Finds the tensors; `room` holds their names when the file is no GGUF.
pub fn open(file: *Gguf, bytes: []const u8, storage: []safetensors.TensorInfo, room: []u8) Error!void {
    if (std.mem.startsWith(u8, bytes, "GGUF")) {
        try file.open(bytes);
    } else {
        const index = safetensors.Index.parse(bytes, storage) catch |e| return wrong("the header: {t}", .{e});
        try file.openOther(&index, room, video.convert.wanName);
    }
    file.bare("patch_embedding.weight");
}

pub fn shapeOf(file: *const Gguf) Error!film_model.Shape {
    const start = try file.shape("patch_embedding.weight");
    if (start.len != 5 or start[2] != 1 or start[3] != 2 or start[4] != 2) return wrong("a model with pieces of another size than 1 by 2 by 2 is not known here", .{});
    for ([_][]const u8{ "vace_blocks.0.before_proj.weight", "img_emb.proj.0.weight", "blocks.0.cross_attn.k_img.weight", "sound.in.0.weight" }) |name| {
        if (file.has(name)) return wrong("this film model takes more than words ({s}), and cannot be taught here", .{name});
    }
    var s: film_model.Shape = .{ .width = @intCast(start[0]), .deep = @intCast(start[1]) };
    if (s.width == 0 or s.width > 8192 or s.width % 128 != 0 or s.deep == 0 or s.deep > 128) return wrong("a model {d} numbers wide is not known here", .{s.width});
    // Wan's heads all have 128 numbers; a small one for tests says otherwise.
    s.heads = s.width / 128;
    s.inner = @intCast((try file.shape("blocks.0.ffn.0.weight"))[0]);
    s.word_width = @intCast((try file.shape("text_embedding.0.weight"))[1]);
    s.time_width = @intCast((try file.shape("time_embedding.0.weight"))[1]);
    if (s.time_width % 2 != 0) return wrong("time in {d} numbers is not known here", .{s.time_width});
    s.layers = 0;
    var name: Name = .{};
    while (s.layers < 64 and file.has(try name.of("blocks.{d}.self_attn.q.weight", .{s.layers}))) s.layers += 1;
    if (s.layers == 0) return wrong("the file has no layers", .{});
    const channels: u64 = 4 * s.deep;
    // More channels go in than come out where a first picture has its own.
    const last = try file.shape("head.head.weight");
    if (last[0] != channels) return wrong("this film model takes a first picture in channels of its own, and cannot be taught here", .{});
    return s;
}

fn vector(memory: *Memory, file: *const Gguf, name: []const u8, shape: []const u64) Error![]f32 {
    return picture_load.vector(memory, try file.tensor(name, shape));
}
fn plain(memory: *Memory, file: *const Gguf, comptime name: []const u8, out: usize, in: usize) Error!Model.Plain {
    return .{
        .weight = try picture_load.rowsOf(memory, try file.tensor(name ++ ".weight", &.{ out, in }), in),
        .bias = try vector(memory, file, name ++ ".bias", &.{out}),
    };
}
/// As the model's makers name the parts that learn; our own film engine,
/// ComfyUI and others know these names.
const module_names = [film_model.module_count][]const u8{ "self_attn.q", "self_attn.k", "self_attn.v", "self_attn.o", "cross_attn.q", "cross_attn.k", "cross_attn.v", "cross_attn.o", "ffn.0", "ffn.2" };

/// `m` has its shape and pool; the file stays open as long as it is used.
pub fn fill(m: *Model, memory: *Memory, file: *const Gguf) Error!void {
    const s = &m.shape;
    const w = s.width;
    m.clip_in = .{
        .weight = try picture_load.rowsOf(memory, try file.tensor("patch_embedding.weight", &.{ w, s.deep, 1, 2, 2 }), s.patch()),
        .bias = try vector(memory, file, "patch_embedding.bias", &.{w}),
    };
    m.text_in = .{ try plain(memory, file, "text_embedding.0", w, s.word_width), try plain(memory, file, "text_embedding.2", w, w) };
    m.time_in = .{ try plain(memory, file, "time_embedding.0", w, s.time_width), try plain(memory, file, "time_embedding.2", w, w) };
    m.time_six = try plain(memory, file, "time_projection.1", 6 * w, w);
    m.last_table = try vector(memory, file, "head.modulation", &.{ 2, w });
    m.last = try plain(memory, file, "head.head", s.patch(), w);
    m.blocks = try memory.take(Model.Block, s.layers);
    for (m.blocks, 0..) |*b, l| {
        var name: Name = .{};
        b.* = .{};
        for (&b.linear, &b.bias, module_names, std.enums.values(film_model.Module)) |*x, *bias, what, module| {
            const size = s.size(module);
            x.* = .{ .out = size.out, .in = size.in, .weight = try picture_load.rowsOf(memory, try file.tensor(try name.of("blocks.{d}.{s}.weight", .{ l, what }), &.{ size.out, size.in }), size.in) };
            bias.* = try vector(memory, file, try name.of("blocks.{d}.{s}.bias", .{ l, what }), &.{size.out});
        }
        for (&b.gains, [_][]const u8{ "self_attn.norm_q", "self_attn.norm_k", "cross_attn.norm_q", "cross_attn.norm_k" }) |*g, what| {
            g.* = try vector(memory, file, try name.of("blocks.{d}.{s}.weight", .{ l, what }), &.{w});
        }
        b.scale = try vector(memory, file, try name.of("blocks.{d}.norm3.weight", .{l}), &.{w});
        b.shift = try vector(memory, file, try name.of("blocks.{d}.norm3.bias", .{l}), &.{w});
        b.table = try vector(memory, file, try name.of("blocks.{d}.modulation", .{l}), &.{ 6, w });
    }
}

/// Adapters that change nothing yet, on the attention of every block and, with
/// `forward`, on what works on each token alone.
pub fn adapters(m: *Model, memory: *Memory, rank: usize, key: u64, forward: bool) Error!void {
    m.rank = rank;
    const params = try memory.take(train.Param(f32), 2 * film_model.module_count * m.blocks.len);
    var n: usize = 0;
    for (m.blocks, 0..) |*b, l| for (b.linear[0..if (forward) film_model.module_count else 8], 0..) |*x, k| {
        try picture_load.fresh(memory, params, n, x, rank, key, try nameOf(memory, &m.shape, l, k, "A"), try nameOf(memory, &m.shape, l, k, "B"));
        n += 2;
    };
    m.params = params[0..n];
}
/// Those of a finished file, to go on with.
pub fn finished(m: *Model, memory: *Memory, file: *const safetensors.Index) Error!void {
    return picture_load.finishedAs(m, memory, file, nameOf);
}
fn nameOf(memory: *Memory, _: *const film_model.Shape, l: usize, module: usize, half: []const u8) picture_load.Error![]const u8 {
    var room: Name = .{};
    return picture_load.keepName(memory, try room.of("diffusion_model.blocks.{d}.{s}.lora_{s}.weight", .{ l, module_names[module], half }));
}

test "the film models that can be taught" {
    const t = std.testing;
    try t.expectEqual(Kind.wan22_5b, Kind.of(&.{}).?);
    try t.expectEqual(Kind.wan21_1b, Kind.of(&.{ .width = 1536, .heads = 12, .inner = 8960, .deep = 16 }).?);
    try t.expect(Kind.of(&.{ .width = 256 }) == null);
    try t.expect(Kind.speed(.wan22_5b) == 24 and Kind.speed(null) == 16);
}
test "the names of adapters are those that the film engine reads" {
    var memory: Memory = .{};
    defer memory.close();
    try std.testing.expectEqualStrings("diffusion_model.blocks.7.ffn.2.lora_B.weight", try nameOf(&memory, &.{}, 7, 9, "B"));
}
