//! LoRA files of the user for the clip model, and LoHa, LoKr and DoRA files:
//! image_gen/lora_part.sig. The parts wait in main memory as the products
//! read them and go to the card with their matrix, as the layers of this
//! model do anyway. So files and strengths change without reading the model.
//!
//! Names as the usual trainers write them: Wan's own ("blocks.0.self_attn.q")
//! or those of diffusers ("blocks.0.attn1.to_q"), with points or underscores.
const std = @import("std");
const gen = @import("image_gen");
const safetensors = @import("safetensors");
const files_ = @import("files.sig");
const transformer = @import("transformer.sig");
const device = gen.device;
const weights = gen.weights;
const kernels = gen.kernels;
const nn = gen.nn;
const Facts = gen.lora_facts.Facts;
const lora_part = gen.lora_part;
const Transformer = transformer.Transformer;
const More = files_.More;

pub const Error = gen.lora.Error;
pub const max_files = files_.max_more;
const slots = Transformer.slots;

const Part = lora_part.Part;

pub const File = struct {
    parts: [slots]Part = @splat(.{}),
    /// Tensors for something this engine does not change.
    others: u32 = 0,
    all: u32 = 0,
    used: u32 = 0,
    facts: Facts = .{},

    var storage: [4096]safetensors.TensorInfo = undefined;

    /// The bytes stay as long as this is used. `beside`: see `Facts.read`.
    fn open(self: *File, model: *Transformer, bytes: []const u8, beside: []const u8) Error!void {
        self.* = .{};
        const index = safetensors.Index.parse(bytes, &storage) catch |err| return if (err == error.CapacityExceeded) error.OtherKind else error.Damaged;
        self.facts = try .read(index.file.headerJson(), beside);
        self.all = @intCast(index.tensors.len);
        for (index.tensors) |info| {
            const t = index.view(info.name) orelse return error.Damaged;
            const at = lora_part.split(info.name) orelse {
                if (lora_part.strange(info.name)) return error.OtherKind;
                self.others += 1;
                continue;
            };
            const slot = slotOf(at.stem) orelse {
                self.others += 1;
                continue;
            };
            // A layer this model does not have: it is for a larger one.
            const dense = model.dense(slot) orelse return error.NotForThis;
            try self.parts[slot].take(at, &info, t.data, dense.matrix.outputs, dense.matrix.inputs);
        }
        for (&self.parts, 0..) |*p, slot| {
            const dense = model.dense(slot) orelse continue;
            self.used += @intFromBool(try p.finish(&self.facts, dense.matrix.outputs, dense.matrix.inputs));
        }
        if (self.used == 0) return error.NotForThis;
    }
};

/// In the order of Block.matrices and Transformer.dense.
const in_block = [_][2][]const u8{
    .{ "self_attn_q", "attn1_to_q" },  .{ "self_attn_k", "attn1_to_k" },  .{ "self_attn_v", "attn1_to_v" },  .{ "self_attn_o", "attn1_to_out_0" },
    .{ "cross_attn_q", "attn2_to_q" }, .{ "cross_attn_k", "attn2_to_k" }, .{ "cross_attn_v", "attn2_to_v" }, .{ "cross_attn_o", "attn2_to_out_0" },
    .{ "ffn_0", "ffn_net_0_proj" },    .{ "ffn_2", "ffn_net_2" },
};
const alone = [_][2][]const u8{
    .{ "text_embedding_0", "condition_embedder_text_embedder_linear_1" }, .{ "text_embedding_2", "condition_embedder_text_embedder_linear_2" },
    .{ "time_embedding_0", "condition_embedder_time_embedder_linear_1" }, .{ "time_embedding_2", "condition_embedder_time_embedder_linear_2" },
    .{ "time_projection_1", "condition_embedder_time_proj" },             .{ "head_head", "proj_out" },
};
comptime {
    std.debug.assert(in_block.len == Transformer.block_slots and slots == transformer.max_layers * in_block.len + alone.len);
}
/// `stem` with points or underscores. Null: nothing this engine changes.
fn slotOf(stem: []const u8) ?usize {
    var buf: [160]u8 = undefined;
    if (stem.len > buf.len) return null;
    var s = buf[0..stem.len];
    for (s, stem) |*c, x| c.* = if (x == '.') '_' else x;
    for ([_][]const u8{ "base_model_model_", "model_", "lycoris_", "lora_unet_", "lora_transformer_", "diffusion_model_", "transformer_" }) |p| {
        if (std.mem.startsWith(u8, s, p)) s = s[p.len..];
    }
    if (!std.mem.startsWith(u8, s, "blocks_")) {
        for (alone, 0..) |names, i| for (names) |n| if (std.mem.eql(u8, n, s)) return transformer.max_layers * in_block.len + i;
        return null;
    }
    s = s["blocks_".len..];
    const end = std.mem.indexOfScalar(u8, s, '_') orelse return null;
    const block = std.fmt.parseInt(usize, s[0..end], 10) catch return null;
    if (block >= transformer.max_layers) return null;
    for (in_block, 0..) |names, i| for (names) |n| if (std.mem.eql(u8, n, s[end + 1 ..])) return block * in_block.len + i;
    return null;
}

/// The files in use.
pub const Set = struct {
    files: [max_files]File = undefined,
    strengths: [max_files]f32 = undefined,
    count: usize = 0,
    parts: [max_files * slots]More = undefined,

    /// Reads what the files hold. `bad`: the file an error is about. Then
    /// `need` bytes are given to `put`.
    pub fn open(self: *Set, model: *Transformer, bytes: []const []const u8, beside: []const []const u8, strengths: []const f32, bad: *usize) Error!void {
        self.count = 0;
        for (bytes, beside, strengths, 0..) |b, x, strength, i| {
            bad.* = i;
            try self.files[i].open(model, b, x);
            self.strengths[i] = strength;
        }
        self.count = bytes.len;
    }
    /// Whether the processor works it out: what the time says.
    fn here(slot: usize) bool {
        return slot >= transformer.max_layers * in_block.len + 2 and slot < transformer.max_layers * in_block.len + 5;
    }
    pub fn need(self: *const Set, model: *Transformer, kind: device.Type) u64 {
        var sum: u64 = 0;
        for (self.files[0..self.count], self.strengths[0..self.count]) |*f, strength| for (&f.parts, 0..) |*p, slot| if (p.used) {
            const m = &model.dense(slot).?.matrix;
            sum += p.bytesOn(kind, m.outputs, m.inputs);
            if (here(slot)) sum += std.mem.alignForward(u64, lora_part.gainRoom(&.{.{ .part = p, .strength = strength }}, @intCast(m.outputs), @intCast(m.inputs)) * 4, 256);
        };
        return sum;
    }
    /// Gives each matrix what is added to it; `memory` stays as long.
    pub fn put(self: *Set, model: *Transformer, pool: anytype, kind: device.Type, memory: []u8, bad: *usize) Error!void {
        var at: usize = 0;
        var n: usize = 0;
        errdefer off(model);
        for (0..slots) |slot| {
            const dense = model.dense(slot) orelse continue;
            const first = n;
            for (self.files[0..self.count], self.strengths[0..self.count], 0..) |*f, strength, i| {
                bad.* = i;
                const p = &f.parts[slot];
                if (!p.used) continue;
                const outputs = dense.matrix.outputs;
                const inputs = dense.matrix.inputs;
                const own = memory[at..][0..@intCast(p.bytesOn(kind, outputs, inputs))];
                at += own.len;
                self.parts[n] = .{
                    .added = try p.lay(pool, kind, outputs, inputs, strength, lora_part.Here{ .to = own }),
                    .bytes = own,
                    .use = .{ .part = p, .strength = strength },
                };
                n += 1;
            }
            if (here(slot) and n != first) {
                var uses: [max_files]lora_part.Use = undefined;
                const some = uses[0 .. n - first];
                for (some, self.parts[first..n]) |*u, *x| u.* = x.use;
                const m = &dense.matrix;
                const count = lora_part.gainRoom(some, @intCast(m.outputs), @intCast(m.inputs));
                const room: []f32 = @alignCast(std.mem.bytesAsSlice(f32, memory[at..][0 .. count * 4]));
                at += std.mem.alignForward(usize, count * 4, 256);
                lora_part.gains(pool, files_.Dense.Own(@TypeOf(pool)){ .dense = dense, .pool = pool }, some, @intCast(m.outputs), @intCast(m.inputs), room);
                for (some, self.parts[first..n]) |*u, *x| x.use = u.*;
            }
            dense.more = self.parts[first..n];
        }
    }
    pub fn off(model: *Transformer) void {
        for (0..slots) |slot| if (model.dense(slot)) |x| {
            x.more = &.{};
        };
    }
};

test "names of all usual forms" {
    const whole = transformer.max_layers * in_block.len;
    const Case = struct { []const u8, ?usize };
    for ([_]Case{
        .{ "diffusion_model.blocks.7.self_attn.q", 70 },
        .{ "transformer.blocks.0.attn1.to_out.0", 3 },
        .{ "base_model.model.blocks.29.attn2.to_v", 296 },
        .{ "lora_unet_blocks_1_ffn_2", 19 },
        .{ "blocks.2.ffn.net.0.proj", 28 },
        .{ "lycoris_blocks_0_attn1_to_k", 1 },
        .{ "diffusion_model.text_embedding.2", whole + 1 },
        .{ "transformer.condition_embedder.time_proj", whole + 4 },
        .{ "diffusion_model.head.head", whole + 5 },
        .{ "diffusion_model.blocks.0.cross_attn.k_img", null },
        .{ "diffusion_model.blocks.40.ffn.0", null },
        .{ "diffusion_model.patch_embedding", null },
        .{ "blocks", null },
    }) |c| try std.testing.expectEqual(c[1], slotOf(c[0]));
}

test "two files are added as they are strong, on both ways" {
    const Pool = @import("task_pool").Pool;
    const t = std.testing;
    var pool: Pool = .{};
    try pool.start(1);
    defer pool.stop();
    const S = struct {
        var room: [1 << 20]u8 align(4096) = undefined;
    };
    for ([_]bool{ false, true }) |lengths| {
        var gain: [4]f32 = undefined;
        // 16 inputs, 2 outputs.
        const n = 16;
        const zeros: [2 * n]f32 = @splat(0);
        var d: device.Device = .onProcessor(&pool, &S.room);
        const down: [n]f32 = @splat(0.5);
        const up = [2]f32{ 1, -2 };
        // An up . down, and one with a length of 4 for each output.
        const long = [2]f32{ 4, 4 };
        var mem: [2][4096]u8 align(256) = undefined;
        var more: [2]More = undefined;
        var parts: [2]Part = @splat(.{});
        const none: Facts = .{};
        for (&more, &mem, &parts, [_]f32{ 1, 0.25 }, 0..) |*m, *b, *p, strength, k| {
            try p.take(.{ .stem = "x", .what = .up }, &.{ .dtype = .f32, .n_dims = 2, .size = 2, .shape = @as([2]usize, .{ 2, 1 }) ++ @as([safetensors.MAX_RANK - 2]usize, @splat(0)) }, std.mem.sliceAsBytes(&up), 2, n);
            try p.take(.{ .stem = "x", .what = .down }, &.{ .dtype = .f32, .n_dims = 2, .size = n, .shape = @as([2]usize, .{ 1, n }) ++ @as([safetensors.MAX_RANK - 2]usize, @splat(0)) }, std.mem.sliceAsBytes(&down), 2, n);
            if (k == 1 and lengths) try p.take(.{ .stem = "x", .what = .magnitude }, &.{ .dtype = .f32, .n_dims = 1, .size = 2, .shape = @as([1]usize, .{2}) ++ @as([safetensors.MAX_RANK - 1]usize, @splat(0)) }, std.mem.sliceAsBytes(&long), 2, n);
            try t.expect(try p.finish(&none, 2, n));
            m.* = .{ .added = try p.lay(&pool, .f32, 2, n, strength, lora_part.Here{ .to = b }), .bytes = b[0..@intCast(p.bytesOn(.f32, 2, n))], .use = .{ .part = p, .strength = strength } };
        }
        const dense: files_.Dense = .{ .matrix = .{ .from = .{ .bytes = std.mem.sliceAsBytes(&zeros), .kind = .f32, .values = 2 * n }, .outputs = 2, .inputs = n }, .more = &more };
        if (lengths) {
            var uses = [2]lora_part.Use{ more[0].use, more[1].use };
            lora_part.gains(&pool, files_.Dense.Own(@TypeOf(&pool)){ .dense = &dense, .pool = &pool }, &uses, 2, n, &gain);
            for (&more, uses) |*m, u| m.use = u;
        }
        const got = @as([*]const f32, @ptrFromInt(try dense.unpack(&d)))[0 .. 2 * n];
        // Without lengths 0.625 and -1.25; those rows are 2.5 and 5 long.
        const by = if (lengths) [2]f32{ 0.25 * (4.0 / 2.5 - 1.0) + 1.0, 0.25 * (4.0 / 5.0 - 1.0) + 1.0 } else [2]f32{ 1, 1 };
        try t.expectApproxEqAbs(0.625 * by[0], got[0], 1e-5);
        try t.expectApproxEqAbs(-1.25 * by[1], got[2 * n - 1], 1e-5);
        const in: [n]f32 = @splat(1);
        var out = [2]f32{ 3, 0 };
        dense.applyHere(&pool, &in, &out);
        try t.expectApproxEqAbs(3 + 10 * by[0], out[0], 1e-4);
        try t.expectApproxEqAbs(-20 * by[1], out[1], 1e-4);
    }
}
