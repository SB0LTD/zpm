//! The picture model from its file, for the processor: matrices stay in the
//! file as they are stored, rows are copied. And adapters for it, new ones or
//! those of an earlier run.
//!
//! A file is a GGUF, or safetensors with the names of diffusers or with those
//! of the model's makers.
const std = @import("std");
const gen = @import("image_gen");
const matrix = @import("matrix.sig");
const train = @import("model.sig");
const picture_model = @import("picture_model.sig");
const random = @import("random.sig");
const safetensors = @import("safetensors");
const Json = @import("json.sig").Value;
const Memory = @import("memory.sig").Memory;
const Model = picture_model.Model(f32);
const Gguf = gen.weights.Gguf;
const Tensor = gen.weights.Tensor;
const Name = gen.weights.Name;
pub const Error = error{NotEnoughMemory} || gen.weights.Error;

/// Where the model's tensors are: one GGUF, or some safetensors files.
pub const Source = struct {
    gguf: ?*const Gguf = null,
    pieces: []const safetensors.Index = &.{},

    /// By the name in the GGUF, or that of diffusers for the same.
    fn tensor(f: *const Source, name: []const u8, shape: []const u64) Error!Tensor {
        if (f.gguf) |g| return g.tensor(name, shape);
        var room: Name = .{};
        const other = try theirs(name, &room);
        const t = f.view(name) orelse f.view(other) orelse return gen.weights.wrong("{s} is not in the file", .{other});
        const info = t.info;
        const fits = for (info.shape[0..info.n_dims], 0..) |n, i| {
            if (i >= shape.len or n != shape[i]) break false;
        } else info.n_dims == shape.len;
        if (!fits) return gen.weights.wrong("{s} has the shape {any}, wanted {any}", .{ info.name, info.shape[0..info.n_dims], shape });
        var values: u64 = 1;
        for (shape) |n| values *= n;
        return .{ .bytes = t.data, .values = values, .kind = switch (info.dtype) {
            .f32 => .f32,
            .f16 => .f16,
            .bf16 => .bf16,
            else => return gen.weights.wrong("{s} is of kind {t}, which is not known here", .{ info.name, info.dtype }),
        } };
    }
    fn view(f: *const Source, name: []const u8) ?safetensors.TensorView {
        for (f.pieces) |*p| if (p.view(name)) |t| return t;
        return null;
    }
};
fn theirs(name: []const u8, room: *Name) Error![]const u8 {
    for ([_][2][]const u8{ .{ "x_embedder.", "all_x_embedder.2-1." }, .{ "final_layer.", "all_final_layer.2-1." } }) |x| {
        if (std.mem.startsWith(u8, name, x[0])) return room.of("{s}{s}", .{ x[1], name[x[0].len..] });
    }
    for ([_][2][]const u8{ .{ ".attention.out.", ".attention.to_out.0." }, .{ ".attention.q_norm.", ".attention.norm_q." }, .{ ".attention.k_norm.", ".attention.norm_k." } }) |x| {
        if (std.mem.indexOf(u8, name, x[0])) |at| return room.of("{s}{s}{s}", .{ name[0..at], x[1], name[at + x[0].len ..] });
    }
    return name;
}

/// The shape that the model's config.json tells; null when it is not one of
/// this kind.
pub fn shapeOf(config: Json) ?picture_model.Shape {
    var s: picture_model.Shape = .{};
    const kind = config.get("_class_name");
    if (kind.there() and !kind.is("ZImageTransformer2DModel")) return null;
    inline for (.{ .{ "dim", "width" }, .{ "n_heads", "heads" }, .{ "n_refiner_layers", "refiners" }, .{ "n_layers", "main" }, .{ "cap_feat_dim", "word_width" } }) |x| {
        if (config.get(x[0]).int()) |v| {
            if (v < @as(i64, if (x[0][0] == 'n' and x[0][2] == 'r') 0 else 1) or v > 65536) return null;
            @field(s, x[1]) = @intCast(v);
        }
    }
    s.inner = s.width / 3 * 8;
    s.theta = config.get("rope_theta").float() orelse s.theta;
    s.eps = config.get("norm_eps").float() orelse s.eps;
    var axes = config.get("axes_dims").items();
    var sum: usize = 0;
    for (&s.axes) |*a| {
        if (axes.next()) |x| a.* = @intCast(std.math.clamp(x.int() orelse return null, 0, 65536));
        if (a.* % 2 != 0) return null;
        sum += a.*;
    }
    var patches = config.get("all_patch_size").items();
    if (patches.next()) |x| if (x.int() != 2) return null;
    if (config.get("in_channels").int()) |x| if (x != 16) return null;
    return if (s.width % s.heads != 0 or s.width % 3 != 0 or sum != s.head()) null else s;
}

pub fn vector(memory: *Memory, t: Tensor) Error![]f32 {
    const out = try memory.take(f32, @intCast(t.values));
    t.read(0, out);
    return out;
}
/// A matrix as it lies in the file, or unpacked where that is needed.
pub fn rowsOf(memory: *Memory, t: Tensor, cols: usize) Error!matrix.Rows(f32) {
    var r: matrix.Rows(f32) = .{ .ptr = t.bytes.ptr, .stride = cols };
    switch (t.kind) {
        .f32 => {},
        .i8, .f8, .f8_wide, .f4, .nf4, .u4_halves => return .of((try vector(memory, t)).ptr, cols),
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
fn plain(memory: *Memory, f: *const Source, name: []const u8, out: usize, in: usize) Error!Model.Plain {
    var weight: Name = .{};
    var bias: Name = .{};
    return .{
        .weight = try rowsOf(memory, try f.tensor(try weight.of("{s}.weight", .{name}), &.{ out, in }), in),
        .bias = try vector(memory, try f.tensor(try bias.of("{s}.bias", .{name}), &.{out})),
    };
}

/// `m` has its shape and pool; `file` stays open as long as it is used.
pub fn fromGguf(m: *Model, memory: *Memory, file: *const Gguf) Error!void {
    return fill(m, memory, &.{ .gguf = file });
}
/// The name of block `l`, in all kinds of files.
fn blockName(s: *const picture_model.Shape, l: usize, room: *Name) Error![]const u8 {
    const r = s.refiners;
    const kind, const i = if (l < r) .{ "noise_refiner", l } else if (l < 2 * r) .{ "context_refiner", l - r } else .{ "layers", l - 2 * r };
    return room.of("{s}.{d}", .{ kind, i });
}
/// As diffusers names the parts that learn; image engines know these names.
const module_names = [picture_model.module_count][]const u8{ "attention.to_q", "attention.to_k", "attention.to_v", "attention.to_out.0", "feed_forward.w1", "feed_forward.w2", "feed_forward.w3" };

pub fn fill(m: *Model, memory: *Memory, f: *const Source) Error!void {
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
    const r = s.refiners;
    // Queries, keys and values in one matrix, or each in its own.
    const joint = f.gguf != null or f.view("layers.0.attention.qkv.weight") != null;
    for (m.blocks, 0..) |*b, l| {
        var start: Name = .{};
        const at = try blockName(s, l, &start);
        var name: Name = .{};
        b.* = .{};
        if (joint) {
            const all = try rowsOf(memory, try f.tensor(try name.of("{s}.attention.qkv.weight", .{at}), &.{ 3 * s.width, s.width }), s.width);
            for (b.linear[0..3], 0..) |*x, k| {
                x.* = .{ .out = s.width, .in = s.width, .weight = all };
                x.weight.above = k * s.width;
            }
        } else for (b.linear[0..3], module_names[0..3]) |*x, what| {
            x.* = .{ .out = s.width, .in = s.width, .weight = try rowsOf(memory, try f.tensor(try name.of("{s}.{s}.weight", .{ at, what }), &.{ s.width, s.width }), s.width) };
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
/// PyTorch begins its matrices. Their names are those of the finished file.
pub fn adapters(m: *Model, memory: *Memory, rank: usize, key: u64, where: Where) Error!void {
    m.rank = rank;
    const params = try memory.take(train.Param(f32), 2 * picture_model.module_count * m.blocks.len);
    var n: usize = 0;
    for (m.blocks, 0..) |*b, l| {
        if (l < 2 * m.shape.refiners and !where.refiners) continue;
        for (b.linear[0..if (where.forward) picture_model.module_count else 4], 0..) |*x, k| {
            try fresh(memory, params, n, x, rank, key, try nameOf(memory, &m.shape, l, k, "A"), try nameOf(memory, &m.shape, l, k, "B"));
            n += 2;
        }
    }
    m.params = params[0..n];
}
/// Parameters `n` and the one after it are a new adapter of the matrix `x`.
pub fn fresh(memory: *Memory, params: []train.Param(f32), n: usize, x: anytype, rank: usize, key: u64, down: []const u8, up: []const u8) Error!void {
    const root = 1 / @sqrt(@as(f64, @floatFromInt(x.in)));
    params[n] = .{ .name = down, .rows = rank, .cols = x.in, .w = try memory.take(f32, rank * x.in), .g = try memory.take(f32, rank * x.in) };
    params[n + 1] = .{ .name = up, .rows = x.out, .cols = rank, .w = try memory.take(f32, x.out * rank), .g = try memory.take(f32, x.out * rank), .group = .second_factor };
    const own = random.mix(key, n);
    for (params[n].w, 0..) |*w, i| w.* = @floatCast((random.unit(own, i) * 2 - 1) * root);
    x.a = @intCast(n);
    x.b = @intCast(n + 1);
}
/// The adapters of a finished file, to go on with: which layers have one, and
/// of what rank, is what the file says. Their strength is in their numbers.
pub fn finished(m: *Model, memory: *Memory, file: *const safetensors.Index) Error!void {
    return finishedAs(m, memory, file, nameOf);
}
/// The same for any model of blocks: `named` is as `nameOf`.
pub fn finishedAs(m: anytype, memory: *Memory, file: *const safetensors.Index, comptime named: anytype) Error!void {
    const wrong = gen.weights.wrong;
    const params = try memory.take(train.Param(f32), file.tensors.len);
    var n: usize = 0;
    var rank: usize = 0;
    for (m.blocks, 0..) |*b, l| {
        for (&b.linear, 0..) |*x, k| {
            const down_name = try named(memory, &m.shape, l, k, "A");
            const up_name = try named(memory, &m.shape, l, k, "B");
            const down = file.view(down_name) orelse continue;
            const up = file.view(up_name) orelse return wrong("{s} is missing", .{up_name});
            if (n == 0 and down.info.n_dims == 2) rank = @intCast(down.info.shape[0]);
            if (rank < 1 or rank > 512) return wrong("{s} has a rank that is not 1 to 512", .{down_name});
            for ([_]safetensors.TensorView{ down, up }, [_][2]usize{ .{ rank, x.in }, .{ x.out, rank } }, [_][]const u8{ down_name, up_name }, 0..) |t, shape, name, half| {
                if (t.info.n_dims != 2 or t.info.shape[0] != shape[0] or t.info.shape[1] != shape[1]) return wrong("{s} does not fit the model, or not the other layers' rank", .{name});
                const size = shape[0] * shape[1];
                const q = &params[n + half];
                q.* = .{ .name = name, .rows = shape[0], .cols = shape[1], .w = try memory.take(f32, size), .g = try memory.take(f32, size) };
                if (half == 1) q.group = .second_factor;
                for (q.w, 0..) |*w, i| {
                    w.* = t.floatAt(i) catch return wrong("{s} is of a kind that is not known here", .{name});
                    if (!std.math.isFinite(w.*)) return wrong("{s} holds numbers that are none", .{name});
                }
            }
            x.a = @intCast(n);
            x.b = @intCast(n + 1);
            n += 2;
        }
    }
    if (n == 0 or n != file.tensors.len) return wrong("{d} of its {d} tensors are adapters of this model", .{ n, file.tensors.len });
    m.rank = rank;
    m.scale = 1;
    m.params = params[0..n];
}
fn nameOf(memory: *Memory, s: *const picture_model.Shape, l: usize, module: usize, half: []const u8) Error![]const u8 {
    var room: Name = .{};
    var start: Name = .{};
    return keepName(memory, try room.of("transformer.{s}.{s}.lora_{s}.weight", .{ try blockName(s, l, &start), module_names[module], half }));
}
pub fn keepName(memory: *Memory, name: []const u8) Error![]const u8 {
    const out = try memory.take(u8, name.len);
    @memcpy(out, name);
    return out;
}

test "the picture model's shape from its settings" {
    const t = std.testing;
    const real = shapeOf(Json.parse(
        \\{"_class_name":"ZImageTransformer2DModel","all_patch_size":[2],"axes_dims":[32,48,48],"cap_feat_dim":2560,"dim":3840,"in_channels":16,"n_heads":30,"n_layers":30,"n_refiner_layers":2,"norm_eps":1e-05,"rope_theta":256.0}
    )).?;
    try t.expectEqual(picture_model.Shape{}, real);
    try t.expect(shapeOf(Json.parse("{\"_class_name\":\"FluxTransformer2DModel\"}")) == null);
    try t.expect(shapeOf(Json.parse("{\"axes_dims\":[32,48,46]}")) == null);
}
test "names of diffusers" {
    var room: Name = .{};
    for ([_][2][]const u8{
        .{ "x_embedder.bias", "all_x_embedder.2-1.bias" },
        .{ "final_layer.linear.weight", "all_final_layer.2-1.linear.weight" },
        .{ "layers.7.attention.out.weight", "layers.7.attention.to_out.0.weight" },
        .{ "noise_refiner.1.attention.q_norm.weight", "noise_refiner.1.attention.norm_q.weight" },
        .{ "cap_pad_token", "cap_pad_token" },
    }) |x| try std.testing.expectEqualStrings(x[1], try theirs(x[0], &room));
}
