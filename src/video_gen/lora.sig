//! LoRA files of the user for the clip model: to each matrix up . down is
//! added, times a strength. The parts wait in main memory as the products
//! read them and go to the card with their matrix, as the layers of this
//! model do anyway. So files and strengths change without reading the model.
//!
//! Names as the usual trainers write them: Wan's own ("blocks.0.self_attn.q")
//! or those of diffusers ("blocks.0.attn1.to_q"), with points or underscores;
//! lora_A and lora_B, or lora_down and lora_up with an alpha.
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
const Transformer = transformer.Transformer;
const More = files_.More;

pub const Error = gen.lora.Error;
pub const max_files = files_.max_more;
pub const max_rank = 512;
const slots = Transformer.slots;

const Part = struct {
    down: ?weights.Tensor = null,
    up: ?weights.Tensor = null,
    rank: u32 = 0,
    up_rank: u32 = 0,
    alpha: ?f32 = null,
    /// Over the rank's root.
    root: bool = false,
    /// Its name in the file, without the end.
    stem: []const u8 = "",

    fn scale(p: *const Part) f32 {
        const rank: f32 = @floatFromInt(p.rank);
        return if (p.alpha) |a| a / if (p.root) @sqrt(rank) else rank else 1;
    }
    fn line(p: *const Part) u64 {
        return std.mem.alignForward(u64, p.rank, 16);
    }
};

pub const File = struct {
    parts: [slots]Part = @splat(.{}),
    /// Tensors for something this engine does not change.
    others: u32 = 0,
    all: u32 = 0,
    used: u32 = 0,
    facts: Facts = .{},

    var storage: [2048]safetensors.TensorInfo = undefined;

    /// The bytes stay as long as this is used. `beside`: see `Facts.read`.
    fn open(self: *File, model: *Transformer, bytes: []const u8, beside: []const u8) Error!void {
        self.* = .{};
        const index = safetensors.Index.parse(bytes, &storage) catch |err| return if (err == error.CapacityExceeded) error.OtherKind else error.Damaged;
        self.facts = try .read(index.file.headerJson(), beside);
        self.all = @intCast(index.tensors.len);
        for (index.tensors) |info| {
            const t = index.view(info.name) orelse return error.Damaged;
            const at = split(info.name) orelse {
                for ([_][]const u8{ "lokr", "hada", "dora", "magnitude_vector", "oft_", ".diff" }) |kind_name| if (std.mem.indexOf(u8, info.name, kind_name) != null) return error.OtherKind;
                self.others += 1;
                continue;
            };
            const slot = slotOf(at.stem) orelse {
                self.others += 1;
                continue;
            };
            // A layer this model does not have: it is for a larger one.
            const dense = model.dense(slot) orelse return error.NotForThis;
            const kind: device.Type = switch (info.dtype) {
                .f32 => .f32,
                .f16 => .f16,
                .bf16 => .bf16,
                else => return error.OtherKind,
            };
            if (@intFromPtr(t.data.ptr) % info.dtype.bytes() != 0) return error.Damaged;
            const part = &self.parts[slot];
            const tensor: weights.Tensor = .{ .bytes = t.data, .kind = kind, .values = info.size };
            if (at.what == .alpha) {
                if (info.size != 1) return error.Damaged;
                var x: [1]f32 = undefined;
                tensor.read(0, &x);
                if (!std.math.isFinite(x[0])) return error.Damaged;
                part.alpha = x[0];
                continue;
            }
            if (info.n_dims != 2) return error.OtherKind;
            const long = if (at.what == .down) info.shape[1] else info.shape[0];
            const rank = if (at.what == .down) info.shape[0] else info.shape[1];
            if (long != if (at.what == .down) dense.matrix.inputs else dense.matrix.outputs) return error.NotForThis;
            if (rank == 0 or rank > max_rank) return error.OtherKind;
            part.stem = at.stem;
            if (at.what == .down) {
                part.down = tensor;
                part.rank = @intCast(rank);
            } else {
                part.up = tensor;
                part.up_rank = @intCast(rank);
            }
        }
        for (&self.parts) |*p| {
            if ((p.down == null) != (p.up == null) or p.rank != p.up_rank) return error.Damaged;
            if (p.down == null) continue;
            self.used += 1;
            if (p.alpha != null) continue;
            p.alpha = try self.facts.of(p.stem);
            p.root = self.facts.root;
        }
        if (self.used == 0) return error.NotForThis;
    }
};

const What = enum { down, up, alpha };
fn split(name: []const u8) ?struct { stem: []const u8, what: What } {
    const ends = [_]struct { []const u8, What }{
        .{ ".lora_A.weight", .down },         .{ ".lora_B.weight", .up },
        .{ ".lora_A.default.weight", .down }, .{ ".lora_B.default.weight", .up },
        .{ ".lora_down.weight", .down },      .{ ".lora_up.weight", .up },
        .{ ".lora.down.weight", .down },      .{ ".lora.up.weight", .up },
        .{ ".alpha", .alpha },
    };
    for (ends) |e| if (std.mem.endsWith(u8, name, e[0])) return .{ .stem = name[0 .. name.len - e[0].len], .what = e[1] };
    return null;
}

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
    for ([_][]const u8{ "base_model_model_", "model_", "lora_unet_", "lora_transformer_", "diffusion_model_", "transformer_" }) |p| {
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
    fn partBytes(p: *const Part, dense: *const files_.Dense, kind: device.Type) [2]u64 {
        const one = p.line() * device.width(kind);
        return .{ std.mem.alignForward(u64, dense.matrix.outputs * one, 256), std.mem.alignForward(u64, dense.matrix.inputs * one, 256) };
    }
    pub fn need(self: *const Set, model: *Transformer, kind: device.Type) u64 {
        var sum: u64 = 0;
        for (self.files[0..self.count]) |*f| for (&f.parts, 0..) |*p, slot| if (p.down != null) {
            const b = partBytes(p, model.dense(slot).?, kind);
            sum += b[0] + b[1];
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
                if (p.down == null) continue;
                const b = partBytes(p, dense, kind);
                const up = memory[at..][0..@intCast(b[0])];
                at += up.len;
                const down = memory[at..][0..@intCast(b[1])];
                at += down.len;
                try lay(pool, kind, &p.up.?, dense.matrix.outputs, p.rank, p.line(), false, strength * p.scale(), up);
                try lay(pool, kind, &p.down.?, dense.matrix.inputs, p.rank, p.line(), true, 1, down);
                self.parts[n] = .{ .kind = kind, .line = p.line(), .up = up, .down = down };
                n += 1;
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

/// A part as lines of `line` numbers, one for each output or input.
fn lay(pool: anytype, kind: device.Type, t: *const weights.Tensor, count: u64, rank: u64, line: u64, comptime across: bool, scale: f32, out: []u8) Error!void {
    const Job = struct {
        t: *const weights.Tensor,
        kind: u32,
        count: u64,
        rank: u64,
        line: u64,
        scale: f32,
        to: u64,
        bad: *std.atomic.Value(bool),
        const each = 128;
        pub fn run(j: *const @This(), n: usize) void {
            for (n * each..@min(j.count, (n + 1) * each)) |i| for (0..j.line) |r| {
                const x = if (r >= j.rank) 0 else kernels.value(nn.number(j.t.kind), @intFromPtr(j.t.bytes.ptr), @intCast(if (across) r * j.count + i else i * j.rank + r));
                if (!std.math.isFinite(x)) j.bad.store(true, .monotonic);
                kernels.store(j.kind, j.to, @intCast(i * j.line + r), x * j.scale);
            };
        }
    };
    var bad: std.atomic.Value(bool) = .init(false);
    pool.each(@intCast((count + Job.each - 1) / Job.each), &Job{ .t = t, .kind = nn.number(kind), .count = count, .rank = rank, .line = line, .scale = scale, .to = @intFromPtr(out.ptr), .bad = &bad });
    if (bad.load(.monotonic)) return error.Damaged;
}

test "names of all usual forms" {
    const whole = transformer.max_layers * in_block.len;
    const Case = struct { []const u8, ?usize };
    for ([_]Case{
        .{ "diffusion_model.blocks.7.self_attn.q", 70 },
        .{ "transformer.blocks.0.attn1.to_out.0", 3 },
        .{ "base_model.model.blocks.29.attn2.to_v", 296 },
        .{ "lora_unet_blocks_1_ffn_2", 19 },
        .{ "blocks.2.ffn.net.0.proj", 28 },
        .{ "diffusion_model.text_embedding.2", whole + 1 },
        .{ "transformer.condition_embedder.time_proj", whole + 4 },
        .{ "diffusion_model.head.head", whole + 5 },
        .{ "diffusion_model.blocks.0.cross_attn.k_img", null },
        .{ "diffusion_model.blocks.40.ffn.0", null },
        .{ "diffusion_model.patch_embedding", null },
        .{ "blocks", null },
    }) |c| try std.testing.expectEqual(c[1], slotOf(c[0]));
    try std.testing.expect(split("a.lora_A.weight").?.what == .down and split("a.diff_b") == null);
}

test "two files are added as they are strong, on both ways" {
    const Pool = @import("task_pool").Pool;
    const t = std.testing;
    var pool: Pool = .{};
    try pool.start(1);
    defer pool.stop();
    var room: [1 << 20]u8 align(4096) = undefined;
    // 16 inputs, 2 outputs.
    const n = 16;
    const zeros: [2 * n]f32 = @splat(0);
    var d: device.Device = .onProcessor(&pool, &room);
    const down: [n]f32 = @splat(0.5);
    const up = [2]f32{ 1, -2 };
    var mem: [2][2][n * 16]f32 = undefined;
    var more: [2]More = undefined;
    for (&more, &mem, [_]f32{ 1, 0.25 }) |*m, *b, strength| {
        try lay(&pool, .f32, &.{ .bytes = std.mem.sliceAsBytes(&up), .kind = .f32, .values = 2 }, 2, 1, 16, false, strength, std.mem.sliceAsBytes(b[0][0..32]));
        try lay(&pool, .f32, &.{ .bytes = std.mem.sliceAsBytes(&down), .kind = .f32, .values = n }, n, 1, 16, true, 1, std.mem.sliceAsBytes(&b[1]));
        m.* = .{ .kind = .f32, .line = 16, .up = std.mem.sliceAsBytes(b[0][0..32]), .down = std.mem.sliceAsBytes(&b[1]) };
    }
    const dense: files_.Dense = .{ .matrix = .{ .from = .{ .bytes = std.mem.sliceAsBytes(&zeros), .kind = .f32, .values = 2 * n }, .outputs = 2, .inputs = n }, .more = &more };
    const got = @as([*]const f32, @ptrFromInt(try dense.unpack(&d)))[0 .. 2 * n];
    try t.expectApproxEqAbs(@as(f32, 0.625), got[0], 1e-6);
    try t.expectApproxEqAbs(@as(f32, -1.25), got[2 * n - 1], 1e-6);
    const in: [n]f32 = @splat(1);
    var out = [2]f32{ 3, 0 };
    dense.applyHere(&pool, &in, &out);
    try t.expectApproxEqAbs(@as(f32, 13), out[0], 1e-5);
    try t.expectApproxEqAbs(@as(f32, -20), out[1], 1e-5);
}
