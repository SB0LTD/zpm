//! The two text encoders of SDXL on the processor: CLIP ViT-L (OpenAI) and
//! OpenCLIP ViT-bigG (LAION), written after transformers' CLIPTextModel
//! (Apache-2.0). The picture model reads what comes out of one of their last
//! layers, of both side by side, and one line of the larger one for all of
//! the prompt.
const std = @import("std");
const plain = @import("../plain.sig");
const weights = @import("../weights.sig");
const words = @import("words.sig");
const clip = @import("../clip_words.sig");
const files = @import("files.sig");
const lora = @import("lora.sig");
const Worker = plain.Worker;
const Map = plain.Map;
const Error = plain.Error;

pub const wide = words.small_wide + words.large_wide;
pub const pooled_wide = words.large_wide;
/// For one prompt, beside the dictionary.
pub const work_bytes = 256 << 20;

/// Which layer is read, counted from the last, which is 1: "clip skip".
pub const usual_skip = 2;
pub const max_skip = 12;

const Net = struct {
    where: lora.Where,
    layers: usize,
    c: usize,
    bend: Worker.Bend,
    /// The token behind the end.
    fill: u32,
    table: []const u8,
    spots: []const u8,
    layer: []const u8,
    norm1: []const u8,
    norm2: []const u8,
    out: []const u8,
    grow: []const u8,
    back: []const u8,
};
const small: Net = .{
    .where = .small,
    .layers = 12,
    .c = words.small_wide,
    .bend = .quick_gelu,
    .fill = clip.end,
    .table = "embeddings.token_embedding.weight",
    .spots = "embeddings.position_embedding.weight",
    .layer = "encoder.layers.{d}",
    .norm1 = ".layer_norm1",
    .norm2 = ".layer_norm2",
    .out = ".self_attn.out_proj",
    .grow = ".mlp.fc1",
    .back = ".mlp.fc2",
};
const large: Net = .{
    .where = .large,
    .layers = 32,
    .c = words.large_wide,
    .bend = .gelu,
    .fill = 0,
    .table = "token_embedding.weight",
    .spots = "positional_embedding",
    .layer = "transformer.resblocks.{d}",
    .norm1 = ".ln_1",
    .norm2 = ".ln_2",
    .out = ".attn.out_proj",
    .grow = ".mlp.c_fc",
    .back = ".mlp.c_proj",
};
const lanes = 64;
const n = words.length;
const epsilon = 1e-5;

pub const Encoder = struct {
    w: *Worker,
    parts: *const files.Parts,
    changes: *const lora.Set,
    taught: []const words.Taught = &.{},

    /// What the picture model reads of a prompt: out[pieces * 77][2048], and
    /// of its first piece the line for all of it.
    pub fn run(self: *const Encoder, prompt: *const words.Prompt, skip: u32, out: []f32, pooled: *[pooled_wide]f32) Error!void {
        std.debug.assert(skip >= 1 and skip <= max_skip and out.len == prompt.count * n * wide);
        for (prompt.pieces[0..prompt.count], 0..) |*piece, i| try self.one(piece, skip, out[i * n * wide ..][0 .. n * wide], if (i == 0) pooled else null);
        if (!prompt.weighted()) return;
        // Each token as far from what stands there without words as its
        // weight says.
        const mark = self.w.used;
        defer self.w.used = mark;
        const nothing = try self.w.take(n * wide);
        try self.one(&words.blank, skip, nothing, null);
        for (prompt.pieces[0..prompt.count], 0..) |*piece, i| for (piece, 0..) |t, k| if (t.weight != 1) {
            for (out[(i * n + k) * wide ..][0..wide], nothing[k * wide ..][0..wide]) |*x, zero| x.* = zero + t.weight * (x.* - zero);
        };
    }

    fn one(self: *const Encoder, piece: *const words.Piece, skip: u32, out: []f32, pooled: ?*[pooled_wide]f32) Error!void {
        const mark = self.w.used;
        defer self.w.used = mark;
        const a = try self.w.map(1, n, small.c);
        const b = try self.w.map(1, n, large.c);
        try self.read(small, &self.parts.small, piece, skip, a, null);
        try self.read(large, &self.parts.large, piece, skip, b, pooled);
        for (0..n) |i| {
            @memcpy(out[i * wide ..][0..small.c], a.at(0, i));
            @memcpy(out[i * wide + small.c ..][0..large.c], b.at(0, i));
        }
    }

    fn read(self: *const Encoder, comptime net: Net, file: *const plain.File, piece: *const words.Piece, skip: u32, out: Map, pooled: ?*[pooled_wide]f32) Error!void {
        const w = self.w;
        const mark = w.used;
        defer w.used = mark;
        const x = try w.map(1, n, net.c);
        const table = try file.tensor(net.table, &.{ clip.end + 1, net.c });
        for (piece, 0..) |t, i| {
            if (t.file != words.Token.none) {
                const own = if (net.where == .small) &self.taught[t.file].small else &self.taught[t.file].large;
                own.read(@as(u64, t.id) * net.c, x.at(0, i));
            } else table.read(@as(u64, if (t.id == words.Token.nothing.id) net.fill else t.id) * net.c, x.at(0, i));
        }
        plain.add(x.x, try w.numbers(file, &.{ n, net.c }, net.spots, .{}), 1);
        const last = net.layers + 1 - skip;
        for (0..if (pooled == null) last else net.layers) |i| {
            if (i == last) @memcpy(out.x, x.x);
            try self.layer(net, file, i, x);
        }
        if (pooled == null or last == net.layers) @memcpy(out.x, x.x);
        const to = pooled orelse return;
        if (net.where != .large) unreachable;
        const end = for (piece, 0..) |t, i| {
            if (t.file == words.Token.none and t.id == clip.end) break i;
        } else unreachable;
        const line: Map = .{ .h = 1, .w = 1, .c = net.c, .x = x.at(0, end) };
        try w.layerNorm(file, line, epsilon, "ln_final", .{});
        const across = try w.numbers(file, &.{ net.c, net.c }, "text_projection", .{});
        @memset(to, 0);
        for (line.x, 0..) |v, i| plain.add(to, across[i * net.c ..][0..net.c], v);
    }

    /// A matrix as the LoRA files leave it.
    fn matrix(self: *const Encoder, comptime net: Net, file: *const plain.File, outputs: usize, inputs: usize, comptime name: []const u8, i: usize) Error![]f32 {
        const m = try self.w.numbers(file, &.{ outputs, inputs }, net.layer ++ name ++ ".weight", .{i});
        if (self.changes.count == 0) return m;
        var room: weights.Name = .{};
        try self.changes.into(self.w, net.where, try files.placeOf(file, try room.of(net.layer ++ name ++ ".weight", .{i})), 0, m);
        return m;
    }

    fn layer(self: *const Encoder, comptime net: Net, file: *const plain.File, i: usize, x: Map) Error!void {
        const w = self.w;
        const mark = w.used;
        defer w.used = mark;
        const c = net.c;
        const y = try w.map(1, n, c);
        @memcpy(y.x, x.x);
        try w.layerNorm(file, y, epsilon, net.layer ++ net.norm1, .{i});
        const biased = w.used;
        {
            var lists: [3][]const f32 = undefined;
            if (net.where == .small) {
                inline for (&lists, .{ ".self_attn.q_proj", ".self_attn.k_proj", ".self_attn.v_proj" }) |*list, name| {
                    const to = try w.map(1, n, c);
                    try w.dense(y, to, try self.matrix(net, file, c, c, name, i), try w.numbers(file, &.{c}, net.layer ++ name ++ ".bias", .{i}));
                    list.* = to.x;
                }
            } else {
                const all = try w.numbers(file, &.{ 3 * c, c }, net.layer ++ ".attn.in_proj_weight", .{i});
                const bias = try w.numbers(file, &.{3 * c}, net.layer ++ ".attn.in_proj_bias", .{i});
                var room: weights.Name = .{};
                const place = try files.placeOf(file, try room.of(net.layer ++ ".attn.in_proj_weight", .{i}));
                for (&lists, 0..) |*list, k| {
                    const own = all[k * c * c ..][0 .. c * c];
                    try self.changes.into(w, net.where, place, @intCast(k + 1), own);
                    const to = try w.map(1, n, c);
                    try w.dense(y, to, own, bias[k * c ..][0..c]);
                    list.* = to.x;
                }
            }
            const mixed = try w.map(1, n, c);
            const job: Head = .{ .c = c, .qkv = lists, .out = mixed.x };
            try w.share(c / lanes, plain.attendRoom(n, lanes), &job);
            const back = try w.map(1, n, c);
            try w.dense(mixed, back, try self.matrix(net, file, c, c, net.out, i), try w.numbers(file, &.{c}, net.layer ++ net.out ++ ".bias", .{i}));
            plain.add(x.x, back.x, 1);
        }
        w.used = biased;
        @memcpy(y.x, x.x);
        try w.layerNorm(file, y, epsilon, net.layer ++ net.norm2, .{i});
        const between = try w.map(1, n, 4 * c);
        try w.dense(y, between, try self.matrix(net, file, 4 * c, c, net.grow, i), try w.numbers(file, &.{4 * c}, net.layer ++ net.grow ++ ".bias", .{i}));
        try w.bend(between.x, net.bend);
        try w.dense(between, y, try self.matrix(net, file, c, 4 * c, net.back, i), try w.numbers(file, &.{c}, net.layer ++ net.back ++ ".bias", .{i}));
        plain.add(x.x, y.x, 1);
        try w.told();
    }
};

const Head = struct {
    c: usize,
    qkv: [3][]const f32,
    out: []f32,

    pub fn run(j: *const @This(), h: usize, scratch: []f32) void {
        plain.attendOne(n, j.c, lanes, h, j.qkv, j.out, scratch, j);
    }
    /// A token sees only those before it.
    pub fn bias(_: *const @This(), _: usize, scores: []f32) void {
        for (0..n) |i| @memset(scores[i * n + i + 1 .. (i + 1) * n], -std.math.floatMax(f32));
    }
};
