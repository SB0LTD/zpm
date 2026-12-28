//! UniVerse-1's clip model as its makers give it (dorni/UniVerse-1-Base,
//! Apache-2.0: 28 GB in full numbers) made into a file of a quarter of that,
//! once: the matrices in eight bits (GGUF's Q8_0), the rest as it is, under
//! the names Wan's own code uses, and without the matrices that the model
//! never looks at. The original stays as it is.
//!
//! The names on the left are those of modeling_universe.py.
const std = @import("std");
const gen = @import("image_gen");
const safetensors = @import("safetensors");
const model_export = @import("model_export");
const files = @import("files.sig");
const here = @import("here.sig");
const weights = gen.weights;
const quantize = model_export.quantize;
const Partial = model_export.partial_file.Partial;
const Pages = gen.device.Pages;

pub const Error = weights.Error || model_export.partial_file.Error || error{Cancelled};

const max_tensors = 3000;
const alignment = 32;
/// Memory for `Converter.run`.
pub const work_bytes = 64 << 20;

const Pair = struct { []const u8, []const u8 };
/// What stands behind "blocks.N.".
const in_block = [_]Pair{
    .{ "attn1.to_q", "blocks.{d}.self_attn.q" },
    .{ "attn1.to_k", "blocks.{d}.self_attn.k" },
    .{ "attn1.to_v", "blocks.{d}.self_attn.v" },
    .{ "attn1.to_out.0", "blocks.{d}.self_attn.o" },
    .{ "attn1.norm_q", "blocks.{d}.self_attn.norm_q" },
    .{ "attn1.norm_k", "blocks.{d}.self_attn.norm_k" },
    .{ "attn1.add_v_proj", "blocks.{d}.self_attn.v_sound" },
    .{ "attn2.to_q", "blocks.{d}.cross_attn.q" },
    .{ "attn2.to_k", "blocks.{d}.cross_attn.k" },
    .{ "attn2.to_v", "blocks.{d}.cross_attn.v" },
    .{ "attn2.to_out.0", "blocks.{d}.cross_attn.o" },
    .{ "attn2.norm_q", "blocks.{d}.cross_attn.norm_q" },
    .{ "attn2.norm_k", "blocks.{d}.cross_attn.norm_k" },
    .{ "attn2.add_k_proj", "blocks.{d}.cross_attn.k_sound" },
    .{ "attn2.add_v_proj", "blocks.{d}.cross_attn.v_sound" },
    .{ "attn2.norm_added_k", "blocks.{d}.cross_attn.norm_k_sound" },
    .{ "norm2", "blocks.{d}.norm3" },
    .{ "ffn.net.0.proj", "blocks.{d}.ffn.0" },
    .{ "ffn.net.2", "blocks.{d}.ffn.2" },
    .{ "scale_shift_table", "blocks.{d}.modulation" },
    .{ "mel_attn.to_q", "sound.{d}.own.q" },
    .{ "mel_attn.to_k", "sound.{d}.own.k" },
    .{ "mel_attn.to_v", "sound.{d}.own.v" },
    .{ "mel_attn.to_out.0", "sound.{d}.own.o" },
    .{ "mel_cross_attn.to_q", "sound.{d}.cross.q" },
    .{ "mel_cross_attn.to_k", "sound.{d}.cross.k" },
    .{ "mel_cross_attn.to_v", "sound.{d}.cross.v" },
    .{ "mel_cross_attn.to_out.0", "sound.{d}.cross.o" },
    .{ "mel_cross_attn.add_k_proj", "sound.{d}.cross.k_film" },
    .{ "mel_cross_attn.add_v_proj", "sound.{d}.cross.v_film" },
    .{ "mel_ff.inverted_conv.conv", "sound.{d}.up" },
    .{ "mel_ff.depth_conv.conv", "sound.{d}.near" },
    .{ "mel_ff.point_conv.conv", "sound.{d}.down" },
    .{ "mel_scale_shift_table", "sound.{d}.modulation" },
    .{ "mel_to_vid.0", "sound.{d}.to_film.0" },
    .{ "mel_to_vid.2", "sound.{d}.to_film.2" },
    .{ "vid_to_mel.0", "sound.{d}.from_film.0" },
    .{ "vid_to_mel.2", "sound.{d}.from_film.2" },
};
/// What stands behind "lyric_encoder.encoders.N.".
const in_reader = [_]Pair{
    .{ "self_attn.linear_q", "sound.speech.{d}.q" },
    .{ "self_attn.linear_k", "sound.speech.{d}.k" },
    .{ "self_attn.linear_v", "sound.speech.{d}.v" },
    .{ "self_attn.linear_out", "sound.speech.{d}.o" },
    .{ "self_attn.linear_pos", "sound.speech.{d}.place" },
    .{ "self_attn.pos_bias_u", "sound.speech.{d}.near_u.weight" },
    .{ "self_attn.pos_bias_v", "sound.speech.{d}.near_v.weight" },
    .{ "feed_forward.w_1", "sound.speech.{d}.up" },
    .{ "feed_forward.w_2", "sound.speech.{d}.down" },
    .{ "norm_mha", "sound.speech.{d}.norm" },
    .{ "norm_ff", "sound.speech.{d}.forward_norm" },
};
const beside = [_]Pair{
    .{ "patch_embedding", "patch_embedding" },
    .{ "condition_embedder.text_embedder.linear_1", "text_embedding.0" },
    .{ "condition_embedder.text_embedder.linear_2", "text_embedding.2" },
    .{ "condition_embedder.time_embedder.linear_1", "time_embedding.0" },
    .{ "condition_embedder.time_embedder.linear_2", "time_embedding.2" },
    .{ "condition_embedder.time_proj", "time_projection.1" },
    .{ "proj_out", "head.head" },
    .{ "scale_shift_table", "head.modulation" },
    .{ "timestep_embedder.linear_1", "sound.time.0" },
    .{ "timestep_embedder.linear_2", "sound.time.2" },
    .{ "t_block.1", "sound.time_projection" },
    .{ "genre_embedder", "sound.about" },
    .{ "lyric_embs", "sound.words" },
    .{ "lyric_proj", "sound.speech.last" },
    .{ "lyric_encoder.embed.out.0", "sound.speech.in" },
    .{ "lyric_encoder.embed.out.1", "sound.speech.in_norm" },
    .{ "lyric_encoder.after_norm", "sound.speech.last_norm" },
    .{ "proj_in.early_conv_layers.0", "sound.in.0" },
    .{ "proj_in.early_conv_layers.1", "sound.in.1" },
    .{ "proj_in.early_conv_layers.2", "sound.in.2" },
    .{ "final_layer.linear", "sound.head" },
    .{ "final_layer.scale_shift_table", "sound.head.modulation" },
};

/// The new name of a tensor; null: it is left out.
fn renamed(name: []const u8, room: []u8) ?[]const u8 {
    return numbered(name, "blocks.", &in_block, room) orelse numbered(name, "lyric_encoder.encoders.", &in_reader, room) orelse {
        const end = ending(name);
        const stem = name[0 .. name.len - end.len];
        return for (beside) |p| {
            if (std.mem.eql(u8, p[0], stem)) break std.fmt.bufPrint(room, "{s}{s}", .{ p[1], end }) catch null;
        } else null;
    };
}
fn numbered(name: []const u8, comptime beginning: []const u8, comptime list: []const Pair, room: []u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, name, beginning)) return null;
    const rest = name[beginning.len..];
    const point = std.mem.indexOfScalar(u8, rest, '.') orelse return null;
    const n = std.fmt.parseInt(u32, rest[0..point], 10) catch return null;
    const end = ending(rest);
    const stem = rest[point + 1 .. rest.len - end.len];
    inline for (list) |p| {
        if (std.mem.eql(u8, p[0], stem)) return std.fmt.bufPrint(room, p[1] ++ "{s}", .{ n, end }) catch null;
    }
    return null;
}
fn ending(name: []const u8) []const u8 {
    return for ([_][]const u8{ ".weight", ".bias" }) |e| {
        if (std.mem.endsWith(u8, name, e)) break e;
    } else "";
}

/// Names of a clip model of Wan in a safetensors file, as Wan's own code has
/// them: many files put something before all of them, and those of diffusers
/// have others.
pub fn wanName(name: []const u8, room: []u8) ?[]const u8 {
    var own = name;
    for ([_][]const u8{ "model.diffusion_model.", "diffusion_model.", "transformer.", "model." }) |beginning| {
        if (std.mem.startsWith(u8, own, beginning)) {
            own = own[beginning.len..];
            break;
        }
    }
    if (renamed(own, room)) |new| return new;
    if (own.len > room.len) return null;
    @memcpy(room[0..own.len], own);
    return room[0..own.len];
}

/// Names of UMT5 in the files of transformers, as text.sig wants them.
pub fn umt5Name(name: []const u8, room: []u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "shared.weight")) return "token_embd.weight";
    if (std.mem.eql(u8, name, "encoder.final_layer_norm.weight")) return "enc.output_norm.weight";
    return numbered(name, "encoder.block.", &.{
        .{ "layer.0.SelfAttention.q", "enc.blk.{d}.attn_q" },
        .{ "layer.0.SelfAttention.k", "enc.blk.{d}.attn_k" },
        .{ "layer.0.SelfAttention.v", "enc.blk.{d}.attn_v" },
        .{ "layer.0.SelfAttention.o", "enc.blk.{d}.attn_o" },
        .{ "layer.0.SelfAttention.relative_attention_bias", "enc.blk.{d}.attn_rel_b" },
        .{ "layer.0.layer_norm", "enc.blk.{d}.attn_norm" },
        .{ "layer.1.DenseReluDense.wi_0", "enc.blk.{d}.ffn_gate" },
        .{ "layer.1.DenseReluDense.wi_1", "enc.blk.{d}.ffn_up" },
        .{ "layer.1.DenseReluDense.wo", "enc.blk.{d}.ffn_down" },
        .{ "layer.1.layer_norm", "enc.blk.{d}.ffn_norm" },
    }, room);
}

const Shape = struct { long: [5]u64 = @splat(1), n: usize = 0 };
/// Without the ones a convolution leaves; its places in one row with its
/// channels. The picture end keeps all five.
fn shapeOf(name: []const u8, from: []const usize) Shape {
    var s: Shape = .{};
    const whole = std.mem.eql(u8, name, "patch_embedding.weight");
    for (from) |n| if (whole or n != 1) {
        s.long[s.n] = n;
        s.n += 1;
    };
    if (std.mem.eql(u8, name, "sound.in.0.weight") and s.n == 3) {
        s.long[1] *= s.long[2];
        s.n = 2;
    }
    if (s.n == 0) s.n = 1;
    return s;
}
fn kindOf(name: []const u8, s: *const Shape) quantize.Type {
    if (s.n != 2 or s.long[0] * s.long[1] < 1 << 20 or s.long[1] % 32 != 0) return .f32;
    // A time goes through these alone: a small mistake would be in every token.
    return if (std.mem.indexOf(u8, name, "time") != null) .f16 else .q8_0;
}

pub const Told = struct {
    context: ?*anyopaque = null,
    /// False: stop.
    done: ?*const fn (?*anyopaque, bytes: u64, all: u64) bool = null,
};

/// About 2 MB: keep it static.
pub const Converter = struct {
    from: weights.SafetensorsOf(max_tensors) = .{},
    names: [max_tensors * 64]u8 = undefined,
    list: [max_tensors]Entry = undefined,
    count: usize = 0,
    header: [384 << 10]u8 align(alignment) = undefined,
    sizes: [max_tensors + 1]u64 = undefined,
    partial: Partial = .{},
    /// No smaller numbers: for comparing with the reference.
    whole: bool = false,

    const Entry = struct {
        name: []const u8,
        tensor: weights.Tensor,
        shape: Shape,
        kind: quantize.Type,
        /// With what fills it up to a whole piece.
        bytes: u64,
        plain: u64,
    };

    /// Whether a file is the clip model as its makers give it.
    pub fn knows(bytes: []const u8) bool {
        const file = safetensors.SafetensorsFile.init(bytes.ptr, bytes.len) orelse return false;
        return std.mem.indexOf(u8, file.headerJson(), "\"blocks.0.mel_to_vid.0.weight\"") != null;
    }

    pub fn open(self: *Converter, bytes: []const u8) Error!void {
        try self.from.open(bytes);
        self.count = 0;
        var used: usize = 0;
        for (self.from.index.tensors) |*t| {
            const name = renamed(t.name, self.names[used..]) orelse continue;
            used += name.len;
            const shape = shapeOf(name, t.shape[0..t.n_dims]);
            const kind: quantize.Type = if (self.whole) .f32 else kindOf(name, &shape);
            const n = kind.rowBytes(t.size) catch return weights.wrong("{s} is of an impossible size", .{name});
            var dims: [safetensors.MAX_RANK]u64 = undefined;
            for (t.shape[0..t.n_dims], dims[0..t.n_dims]) |a, *b| b.* = a;
            self.list[self.count] = .{ .name = name, .tensor = try self.from.tensor(t.name, dims[0..t.n_dims]), .shape = shape, .kind = kind, .plain = n, .bytes = std.mem.alignForward(u64, n, alignment) };
            self.count += 1;
        }
        self.sizes[0] = (try self.head()).len;
        for (self.list[0..self.count], self.sizes[1..][0..self.count]) |*e, *s| s.* = e.bytes;
    }

    /// The beginning of the new file.
    fn head(self: *Converter) Error![]const u8 {
        var w: std.Io.Writer = .fixed(&self.header);
        self.write(&w) catch return weights.wrong("the header is too long", .{});
        const end = std.mem.alignForward(usize, w.end, alignment);
        if (end > self.header.len) return weights.wrong("the header is too long", .{});
        @memset(self.header[w.end..end], 0);
        return self.header[0..end];
    }
    fn write(self: *Converter, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const notes = [_][2][]const u8{
            .{ "general.architecture", "wan" },
            .{ "general.name", "UniVerse-1-Base" },
            .{ "general.license", "apache-2.0" },
            .{ "general.source.url", "https://huggingface.co/dorni/UniVerse-1-Base" },
        };
        try w.writeAll("GGUF");
        try w.writeInt(u32, 3, .little);
        try w.writeInt(u64, self.count, .little);
        try w.writeInt(u64, notes.len, .little);
        for (notes) |n| {
            try text(w, n[0]);
            try w.writeInt(u32, 8, .little);
            try text(w, n[1]);
        }
        var offset: u64 = 0;
        for (self.list[0..self.count]) |*e| {
            try text(w, e.name);
            try w.writeInt(u32, @intCast(e.shape.n), .little);
            for (0..e.shape.n) |i| try w.writeInt(u64, e.shape.long[e.shape.n - 1 - i], .little);
            try w.writeInt(u32, @intFromEnum(e.kind), .little);
            try w.writeInt(u64, offset, .little);
            offset += e.bytes;
        }
    }
    fn text(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
        try w.writeInt(u64, s.len, .little);
        try w.writeAll(s);
    }

    pub fn length(self: *const Converter) u64 {
        var sum: u64 = 0;
        for (self.sizes[0 .. self.count + 1]) |s| sum += s;
        return sum;
    }

    /// Writes the file; what an earlier turn had finished is not done again.
    /// `work`: `work_bytes`. The file has its name only when it is whole.
    pub fn run(self: *Converter, path: []const u8, pool: anytype, work: []u8, told: Told) Error!void {
        const all = self.length();
        var key: [32]u8 = "sbai universe-1 to Q8_0, form 1.".*;
        std.mem.writeInt(u64, key[0..8], std.hash.Wyhash.hash(self.from.index.file.file_size, self.from.index.file.headerJson()), .little);
        const p = &self.partial;
        const ready = try p.open(path, &key, self.sizes[0 .. self.count + 1], .{}, work);
        errdefer p.close();
        var done: u64 = 0;
        if (ready == 0) try p.write(try self.head());
        done += self.sizes[0];
        const zeros: [alignment]u8 = @splat(0);
        for (self.list[0..self.count], 1..) |*e, i| {
            if (i >= ready) {
                // Whole blocks at a time, as many as the memory holds.
                const some = std.mem.alignBackward(u64, work.len / 4, 32 * Job.each);
                var from: u64 = 0;
                while (from < e.tensor.values) : (from += some) {
                    const n: usize = @intCast(@min(some, e.tensor.values - from));
                    const long: usize = @intCast(e.kind.rowBytes(n) catch unreachable);
                    var broken: std.atomic.Value(bool) = .init(false);
                    const job: Job = .{ .e = e, .from = @intCast(from), .n = n, .out = work[0..long], .broken = &broken };
                    pool.each((n + Job.each - 1) / Job.each, &job);
                    if (broken.load(.monotonic)) return weights.wrong("{s} holds broken numbers", .{e.name});
                    try p.write(work[0..long]);
                    if (told.done) |f| if (!f(told.context, done + @as(u64, @intCast(from)) * e.plain / e.tensor.values, all)) return error.Cancelled;
                }
                if (e.bytes != e.plain) try p.write(zeros[0..@intCast(e.bytes - e.plain)]);
                Pages.done(e.tensor.bytes);
            }
            done += e.bytes;
            if (told.done) |f| if (!f(told.context, done, all)) return error.Cancelled;
        }
        try p.seal();
        try p.publish();
    }

    const Job = struct {
        e: *const Entry,
        from: usize,
        n: usize,
        out: []u8,
        broken: *std.atomic.Value(bool),
        const each = 4096;
        pub fn run(j: *const @This(), part: usize) void {
            var row: [each]f32 = undefined;
            const first = part * each;
            const x = row[0..@min(each, j.n - first)];
            here.unfold(&j.e.tensor, j.from + first, x);
            const at: usize = @intCast(j.e.kind.rowBytes(first) catch unreachable);
            quantize.encodeRow(j.e.kind, x, j.out[at..], null, null) catch j.broken.store(true, .monotonic);
        }
    };
};

test "names" {
    var room: [64]u8 = undefined;
    for ([_][2][]const u8{
        .{ "blocks.12.attn1.to_out.0.weight", "blocks.12.self_attn.o.weight" },
        .{ "blocks.3.scale_shift_table", "blocks.3.modulation" },
        .{ "blocks.3.mel_ff.point_conv.conv.weight", "sound.3.down.weight" },
        .{ "scale_shift_table", "head.modulation" },
        .{ "lyric_encoder.encoders.5.self_attn.pos_bias_v", "sound.speech.5.near_v.weight" },
        .{ "proj_in.early_conv_layers.1.bias", "sound.in.1.bias" },
    }) |c| try std.testing.expectEqualStrings(c[1], renamed(c[0], &room).?);
    for ([_][]const u8{ "blocks.0.attn1.add_k_proj.weight", "blocks.0.mel_cross_attn.add_q_proj.bias", "speaker_embedder.weight", "projectors.0.0.weight" }) |n| {
        try std.testing.expectEqual(null, renamed(n, &room));
    }
    for ([_][2][]const u8{
        .{ "model.diffusion_model.blocks.0.self_attn.q.weight", "blocks.0.self_attn.q.weight" },
        .{ "transformer.blocks.7.ffn.net.0.proj.bias", "blocks.7.ffn.0.bias" },
        .{ "head.modulation", "head.modulation" },
    }) |c| try std.testing.expectEqualStrings(c[1], wanName(c[0], &room).?);
    try std.testing.expectEqualStrings("enc.blk.11.ffn_gate.weight", umt5Name("encoder.block.11.layer.1.DenseReluDense.wi_0.weight", &room).?);
}

test "shapes and kinds" {
    const s = shapeOf("sound.in.0.weight", &.{ 2048, 8, 16, 1 });
    try std.testing.expectEqualSlices(u64, &.{ 2048, 128 }, s.long[0..s.n]);
    const m = shapeOf("blocks.0.modulation", &.{ 1, 6, 1536 });
    try std.testing.expectEqualSlices(u64, &.{ 6, 1536 }, m.long[0..m.n]);
    try std.testing.expectEqual(.f32, kindOf("blocks.0.modulation", &m));
    const p = shapeOf("patch_embedding.weight", &.{ 1536, 16, 1, 2, 2 });
    try std.testing.expectEqual(5, p.n);
    const near = shapeOf("sound.0.near.weight", &.{ 12800, 1, 3 });
    try std.testing.expectEqualSlices(u64, &.{ 12800, 3 }, near.long[0..near.n]);
    const big = shapeOf("sound.0.up.weight", &.{ 12800, 2560, 1 });
    try std.testing.expectEqual(.q8_0, kindOf("sound.0.up.weight", &big));
    try std.testing.expectEqual(.f16, kindOf("sound.time_projection.weight", &shapeOf("", &.{ 15360, 2560 })));
}

test "a small model becomes a file that opens again" {
    const S = struct {
        var c: Converter = .{};
        var file: files.Gguf = .{};
        var out: [1 << 12]u8 align(alignment) = undefined;
    };
    const header = "{\"blocks.0.mel_to_vid.0.weight\":{\"dtype\":\"F32\",\"shape\":[2,3],\"data_offsets\":[0,24]},\"speaker_embedder.bias\":{\"dtype\":\"F32\",\"shape\":[1],\"data_offsets\":[24,28]}}";
    const long = std.mem.alignForward(usize, header.len, 8);
    var in: [512]u8 align(8) = @splat(' ');
    std.mem.writeInt(u64, in[0..8], long, .little);
    @memcpy(in[8..][0..header.len], header);
    for (0..7) |i| std.mem.writeInt(u32, in[8 + long + 4 * i ..][0..4], @bitCast(@as(f32, @floatFromInt(i))), .little);
    const all = in[0 .. 8 + long + 28];
    try std.testing.expect(Converter.knows(all));
    try S.c.open(all);
    try std.testing.expectEqual(1, S.c.count);
    const head = try S.c.head();
    @memcpy(S.out[0..head.len], head);
    @memset(S.out[head.len..], 0);
    for (0..6) |i| std.mem.writeInt(u32, S.out[head.len + 4 * i ..][0..4], @bitCast(@as(f32, @floatFromInt(i))), .little);
    try S.file.open(S.out[0..@intCast(S.c.length())]);
    var got: [6]f32 = undefined;
    (try S.file.tensor("sound.0.to_film.0.weight", &.{ 2, 3 })).read(0, &got);
    try std.testing.expectEqualSlices(f32, &.{ 0, 1, 2, 3, 4, 5 }, &got);
}
