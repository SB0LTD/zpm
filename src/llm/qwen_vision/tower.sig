//! The eyes of Qwen3.5: a resized picture to embeddings for its text model,
//! on the CPU, from the vision file ("mmproj" GGUF) beside the model.
//!
//! Sources of the shape and each number:
//!   huggingface.co/Qwen/Qwen3.5-9B config.json, vision_config: depth 27,
//!     hidden 1152, intermediate 4304, 16 heads, patch 16, temporal patch 2,
//!     merge 2, 48 x 48 positions, out 4096, gelu_pytorch_tanh, no deepstack;
//!     preprocessor_config.json: mean and deviation 0.5. The smaller ones
//!     have the same parts in other numbers, which the file's header says.
//!   transformers 5.3.0 models/qwen3_5/modeling_qwen3_5.py:
//!     Qwen3_5VisionPatchEmbed (Conv3d with bias; a still picture is two
//!       equal frames, so the two kernels add up),
//!     fast_pos_embed_interpolate (bilinear, corners on corners),
//!     rot_pos_emb and apply_rotary_pos_emb_vision (of the 9B 18 turns by
//!       row, 18 by column, base 10000, x[i] paired with x[i + 36]),
//!     Qwen3_5VisionBlock (LayerNorm 1e-6, full attention, MLP; residuals),
//!     Qwen3_5VisionPatchMerger (norm, 2 x 2 patches joined, linear, exact
//!       GELU (nn.GELU), linear).
//!   llama.cpp tools/mtmd/models/qwen3vl.cpp: the tensors' names.
//! llama.cpp has the merger's GELU by the tanh formula; this follows
//! transformers.
//!
//! No heap: the caller lends `workBytes` and the output. One layer's weights
//! are unpacked at a time, from the mapped file.
const std = @import("std");
const gguf = @import("gguf");
const kernels = @import("tts_kokoro").kernels;
const grid = @import("grid.sig");
const Hands = @import("crew.sig").Hands;

const F8 = kernels.F8;
const PANEL = kernels.PANEL;

pub const most_layers = 48;
pub const most_hidden = 2048;
const patch_values = 3 * grid.patch * grid.patch;

/// The numbers in which the towers of this family differ.
pub const Shape = struct {
    layers: usize,
    hidden: usize,
    intermediate: usize,
    heads: usize,
    /// Learned positions each way.
    side: usize,

    fn head(s: Shape) usize {
        return s.hidden / s.heads;
    }
    /// Pairs of a head that turn: half by row, half by column.
    fn turns(s: Shape) usize {
        return s.head() / 2;
    }
    fn joined(s: Shape) usize {
        return s.hidden * grid.merge * grid.merge;
    }
    /// Values of a head in whole panels.
    fn valueColumns(s: Shape) usize {
        return std.mem.alignForward(usize, s.head(), PANEL);
    }
    /// Whether the kernels here can do it: rows are whole panels.
    fn possible(s: Shape) bool {
        return s.layers > 0 and s.layers <= most_layers and s.hidden > 0 and s.hidden <= most_hidden and s.hidden % PANEL == 0 and
            s.intermediate > 0 and s.intermediate <= 1 << 15 and s.intermediate % PANEL == 0 and
            s.heads > 0 and s.hidden % s.heads == 0 and s.head() % 8 == 0 and s.side > 1;
    }
};

/// Rows one part of a job takes: a multiple of the panel and of the kernel's
/// six rows.
const rows_a_part = 96;
const query_rows = 24;
/// Weight rows of a panel taken at once, to stay in the first cache.
const depth_a_time = 512;

pub const Error = error{
    /// The file is not the vision part of a Qwen3.5 model.
    WrongVisionFile,
    NoRoom,
    Cancelled,
};

const Tensor = struct { bytes: []const u8 = &.{}, kind: enum { f32, f16, bf16 } = .f32 };
const Linear = struct { weight: Tensor = .{}, bias: Tensor = .{} };

const Layer = struct { ln1: Linear, ln2: Linear, qkv: Linear, out: Linear, up: Linear, down: Linear };

/// Where everything is in the mapped file.
pub const Weights = struct {
    shape: Shape,
    patches: [2]Tensor,
    patch_bias: Tensor,
    positions: Tensor,
    layer: [most_layers]Layer,
    post: Linear,
    first: Linear,
    second: Linear,
    /// Values of one embedding: the text model's hidden size.
    out_width: usize,
    /// What was not as it must be when `load` failed.
    lost: [80]u8,
    lost_len: usize,

    pub const tensor_capacity = 512;
    pub const Index = gguf.Index(tensor_capacity);

    pub fn problem(self: *const Weights) []const u8 {
        return self.lost[0..self.lost_len];
    }
    fn no(self: *Weights, what: []const u8) Error {
        self.lost_len = @min(what.len, self.lost.len);
        @memcpy(self.lost[0..self.lost_len], what[0..self.lost_len]);
        return error.WrongVisionFile;
    }

    /// `index` is only used while this runs.
    pub fn load(self: *Weights, source: gguf.Source, index: *Index) Error!void {
        self.lost_len = 0;
        gguf.parse(tensor_capacity, source, index) catch |err| return self.no(@errorName(err));
        if (!std.mem.eql(u8, index.summary.architectureSlice(), "clip")) return self.no("general.architecture");
        var numbers: [6]usize = undefined;
        for (&numbers, [_][]const u8{
            "clip.vision.block_count",
            "clip.vision.embedding_length",
            "clip.vision.feed_forward_length",
            "clip.vision.attention.head_count",
            "clip.vision.patch_size",
            "clip.vision.spatial_merge_size",
        }) |*to, name| {
            const has = (gguf.metadataNumber(source, name) catch null) orelse return self.no(name);
            if (!(has >= 1 and has <= 1 << 20)) return self.no(name);
            to.* = @intFromFloat(has);
        }
        if (numbers[4] != grid.patch) return self.no("clip.vision.patch_size");
        if (numbers[5] != grid.merge) return self.no("clip.vision.spatial_merge_size");
        const find = Finder{ .weights = self, .source = source, .index = index };
        // Its projections go into the text model's layers: another model.
        for (index.tensors[0..index.tensor_count]) |*t| {
            if (std.mem.startsWith(u8, t.nameSlice(), "v.deepstack")) return self.no("v.deepstack");
        }
        const places = (try find.any("v.position_embd.weight")).elements / numbers[1];
        self.shape = .{ .layers = numbers[0], .hidden = numbers[1], .intermediate = numbers[2], .heads = numbers[3], .side = @intCast(std.math.sqrt(places)) };
        if (!self.shape.possible()) return self.no("its size");
        const hidden = self.shape.hidden;
        const intermediate = self.shape.intermediate;
        const joined = self.shape.joined();
        const table_side = self.shape.side;
        self.patches = .{ try find.get("v.patch_embd.weight", hidden * patch_values), try find.get("v.patch_embd.weight.1", hidden * patch_values) };
        self.patch_bias = try find.get("v.patch_embd.bias", hidden);
        self.positions = try find.get("v.position_embd.weight", table_side * table_side * hidden);
        var name: [64]u8 = undefined;
        for (self.layer[0..self.shape.layers], 0..) |*l, i| {
            for (
                [_]*Linear{ &l.ln1, &l.ln2, &l.qkv, &l.out, &l.up, &l.down },
                [_][]const u8{ "ln1", "ln2", "attn_qkv", "attn_out", "ffn_up", "ffn_down" },
                [_]usize{ 1, 1, hidden, hidden, hidden, intermediate },
                [_]usize{ hidden, hidden, hidden * 3, hidden, intermediate, hidden },
            ) |to, part, inputs, outputs| {
                to.* = try find.pair(std.fmt.bufPrint(&name, "v.blk.{d}.{s}", .{ i, part }) catch unreachable, inputs * outputs, outputs);
            }
        }
        self.post = try find.pair("v.post_ln", hidden, hidden);
        self.first = try find.pair("mm.0", joined * joined, joined);
        const wide = (try find.any("mm.2.bias")).elements;
        if (wide == 0 or wide > 1 << 14 or wide % PANEL != 0) return self.no("mm.2.bias");
        self.out_width = @intCast(wide);
        self.second = try find.pair("mm.2", joined * self.out_width, self.out_width);
    }
};

const Finder = struct {
    weights: *Weights,
    source: gguf.Source,
    index: *const Weights.Index,

    const Found = struct { tensor: Tensor, elements: u64 };

    /// A tensor that is not there, or packed in a way not read here, is an
    /// error, and so is one of another size than `get` was told.
    fn any(self: Finder, name: []const u8) Error!Found {
        for (self.index.tensors[0..self.index.tensor_count]) |*t| {
            if (!std.mem.eql(u8, t.nameSlice(), name)) continue;
            var elements: u64 = 1;
            for (t.dimensions[0..t.dimension_count]) |d| elements = std.math.mul(u64, elements, d) catch return self.weights.no(name);
            if (elements > 1 << 28) return self.weights.no(name);
            const width: usize = switch (t.ggml_type) {
                0 => 4,
                1, 30 => 2,
                else => return self.weights.no(name),
            };
            const bytes = self.source.view(t.file_offset, @intCast(elements * width), 1) orelse return self.weights.no(name);
            return .{ .elements = elements, .tensor = .{ .bytes = bytes, .kind = if (t.ggml_type == 0) .f32 else if (t.ggml_type == 1) .f16 else .bf16 } };
        }
        return self.weights.no(name);
    }
    fn get(self: Finder, name: []const u8, elements: usize) Error!Tensor {
        const found = try self.any(name);
        return if (found.elements == elements) found.tensor else self.weights.no(name);
    }
    fn pair(self: Finder, stem: []const u8, weights: usize, biases: usize) Error!Linear {
        var name: [80]u8 = undefined;
        return .{
            .weight = try self.get(std.fmt.bufPrint(&name, "{s}.weight", .{stem}) catch unreachable, weights),
            .bias = try self.get(std.fmt.bufPrint(&name, "{s}.bias", .{stem}) catch unreachable, biases),
        };
    }
};

/// Values `first..` of a tensor as f32.
fn read(tensor: Tensor, first: usize, out: []f32) void {
    switch (tensor.kind) {
        .f32 => @memcpy(std.mem.sliceAsBytes(out), tensor.bytes[first * 4 ..][0 .. out.len * 4]),
        .f16, .bf16 => {
            const half = tensor.kind == .f16;
            const bytes = tensor.bytes[first * 2 ..];
            var i: usize = 0;
            while (i + 8 <= out.len) : (i += 8) out[i..][0..8].* = widen(half, @bitCast(bytes[i * 2 ..][0..16].*));
            if (i < out.len) {
                var last: [8]u16 = @splat(0);
                @memcpy(std.mem.sliceAsBytes(&last)[0 .. (out.len - i) * 2], bytes[i * 2 ..][0 .. (out.len - i) * 2]);
                const wide: [8]f32 = widen(half, last);
                @memcpy(out[i..], wide[0 .. out.len - i]);
            }
        },
    }
}

/// Without the conversions a baseline x86-64 lacks: a half's exponent moved
/// into place is 2^112 too small, for its smallest numbers too.
inline fn widen(half: bool, raw: @Vector(8, u16)) F8 {
    const U = @Vector(8, u32);
    const w: U = raw;
    if (!half) return @bitCast(w << @splat(16));
    const size = @as(F8, @bitCast((w & @as(U, @splat(0x7fff))) << @splat(13))) * @as(F8, @splat(0x1p112));
    return @bitCast(@as(U, @bitCast(size)) | ((w & @as(U, @splat(0x8000))) << @splat(16)));
}

const Matrix = struct {
    data: []align(64) f32,
    inputs: usize,
    outputs: usize,
    bias: Tensor,

    fn values(inputs: usize, outputs: usize) usize {
        return std.mem.alignForward(usize, outputs, PANEL) * inputs;
    }
    fn panels(self: *const Matrix) usize {
        return (self.outputs + PANEL - 1) / PANEL;
    }

    /// Panel `p` as [inputs][16].
    fn unpack(weight: Tensor, inputs: usize, outputs: usize, p: usize, to: []f32) void {
        // Whole eights of all sixteen rows at a time, turned in registers.
        const chunk = 64;
        var rows: [PANEL][chunk]f32 = undefined;
        var i: usize = 0;
        while (i < inputs) : (i += chunk) {
            const count = @min(chunk, inputs - i);
            for (&rows, p * PANEL..) |*row, o| {
                if (o < outputs) read(weight, o * inputs + i, row[0..count]) else @memset(row[0..count], 0);
            }
            var k: usize = 0;
            while (k < count) : (k += 8) {
                inline for (.{ 0, 8 }) |half| {
                    var block: [8]F8 = undefined;
                    inline for (&block, half..) |*b, r| b.* = rows[r][k..][0..8].*;
                    for (transpose(block), 0..) |column, j| {
                        if (k + j < count) to[(i + k + j) * PANEL + half ..][0..8].* = column;
                    }
                }
            }
        }
    }

    inline fn transpose(in: [8]F8) [8]F8 {
        var v = in;
        // Three rounds of interleaving row r with row r + 4.
        inline for (0..3) |_| {
            var next: [8]F8 = undefined;
            inline for (0..4) |r| {
                next[2 * r] = @shuffle(f32, v[r], v[r + 4], [8]i32{ 0, -1, 1, -2, 2, -3, 3, -4 });
                next[2 * r + 1] = @shuffle(f32, v[r], v[r + 4], [8]i32{ 4, -5, 5, -6, 6, -7, 7, -8 });
            }
            v = next;
        }
        return v;
    }

    /// out[row] = in[row] * weights + bias; output rows are whole panels.
    fn multiply(self: *const Matrix, isa: kernels.Isa, in: [*]const f32, in_stride: usize, rows: usize, out: [*]f32, out_stride: usize) void {
        for (0..self.panels()) |p| product(isa, self.data[p * self.inputs * PANEL ..].ptr, self.inputs, self.bias, @min(PANEL, self.outputs - p * PANEL), p * PANEL, in, in_stride, rows, out + p * PANEL, out_stride);
    }
};

/// One panel's sixteen columns.
fn product(isa: kernels.Isa, panel: [*]const f32, inputs: usize, bias: Tensor, columns: usize, first: usize, in: [*]const f32, in_stride: usize, rows: usize, out: [*]f32, out_stride: usize) void {
    var add: [PANEL]f32 = @splat(0);
    read(bias, first, add[0..columns]);
    for (0..rows) |r| (out + r * out_stride)[0..PANEL].* = add;
    var i: usize = 0;
    while (i < inputs) : (i += depth_a_time) {
        kernels.addProduct(isa, rows, @min(depth_a_time, inputs - i), in + i, in_stride, panel + i * PANEL, out, out_stride);
    }
}

/// All four are as long as a row of the tower.
fn normalize(in: []const f32, gain: []const f32, bias: []const f32, out: []f32) void {
    const count: f32 = @floatFromInt(in.len);
    var sum: F8 = @splat(0);
    var i: usize = 0;
    while (i < in.len) : (i += 8) sum += in[i..][0..8].*;
    const mean: F8 = @splat(@reduce(.Add, sum) / count);
    var squares: F8 = @splat(0);
    i = 0;
    while (i < in.len) : (i += 8) {
        const d = @as(F8, in[i..][0..8].*) - mean;
        squares += d * d;
    }
    const scale: F8 = @splat(1 / @sqrt((@reduce(.Add, squares) / count) + 1e-6));
    i = 0;
    while (i < in.len) : (i += 8) out[i..][0..8].* = ((@as(F8, in[i..][0..8].*) - mean) * scale * @as(F8, gain[i..][0..8].*)) + @as(F8, bias[i..][0..8].*);
}

/// x/2 (1 + erf(x / sqrt 2)).
fn geluExact(x: f32) f32 {
    const z = @as(f64, x) * std.math.sqrt1_2;
    return @floatCast(0.5 * @as(f64, x) * erfc(-z));
}

/// Numerical Recipes' erfc with a Chebyshev fit, 1.2e-7 relative everywhere.
fn erfc(x: f64) f64 {
    const z = @abs(x);
    const t = 1 / (1 + 0.5 * z);
    const inner = -z * z - 1.26551223 + t * (1.00002368 + t * (0.37409196 + t * (0.09678418 + t * (-0.18628806 + t * (0.27886807 + t * (-1.13520398 + t * (1.48851587 + t * (-0.82215223 + t * 0.17087277))))))));
    const r = t * @exp(inner);
    return if (x >= 0) r else 2 - r;
}

/// Patches of the largest picture `tokens` allow, rounded up to panels.
fn room(tokens: usize) usize {
    return std.mem.alignForward(usize, tokens * grid.merge * grid.merge, PANEL);
}

/// The two matrices of a layer that are open at once, or that of the patches.
fn weightValues(s: Shape) usize {
    const attention_ = Matrix.values(s.hidden, s.hidden * 3) + Matrix.values(s.hidden, s.hidden);
    const forward = Matrix.values(s.hidden, s.intermediate) + Matrix.values(s.intermediate, s.hidden);
    return @max(@max(attention_, forward), patch_values * s.hidden);
}

fn slotValues(s: Shape, n: usize) usize {
    return @max(
        @max(rows_a_part * (s.hidden + (s.hidden * 3)), rows_a_part * (s.hidden + s.intermediate)),
        @max(@max(query_rows * n, s.joined() * PANEL), rows_a_part * patch_values),
    );
}

/// For a picture of at most so many tokens; `threads` counts the caller's.
pub fn workBytes(s: Shape, tokens: usize, threads: usize) usize {
    const n = room(tokens);
    // Queries by head, and keys and values by head in panels.
    const by_head = s.heads * (s.head() + s.head() + s.valueColumns());
    const values = weightValues(s) + (n * (s.hidden + s.hidden + s.head() + by_head)) + (n * s.joined() / 4) + (threads * (slotValues(s, n) + 16)) + 1024;
    return values * @sizeOf(f32);
}

/// Take `count` floats, on a cache line.
const Taker = struct {
    rest: []align(64) f32,
    fn take(self: *Taker, count: usize) []align(64) f32 {
        const whole = std.mem.alignForward(usize, count, 16);
        const out = self.rest[0..count];
        self.rest = @alignCast(self.rest[whole..]);
        return out;
    }
};

const Run = struct {
    crew: Hands,
    shape: Shape,
    isa: kernels.Isa,
    weights: *const Weights,
    size: grid.Size,
    pixels: []const u8,
    /// Patches; `slots` holds each thread's scratch.
    n: usize,
    room: usize,
    x: []align(64) f32,
    attended: []align(64) f32,
    /// Cosine and sine of each patch's turns.
    turn: []align(64) f32,
    queries: []align(64) f32,
    keys: []align(64) f32,
    values: []align(64) f32,
    merged: []align(64) f32,
    unpacked: []align(64) f32,
    slots: []align(64) f32,
    slot_values: usize,
    out: []f32,

    fn scratch(self: *const Run, slot: usize) []align(64) f32 {
        return @alignCast(self.slots[slot * self.slot_values ..][0..self.slot_values]);
    }
    fn parts(self: *const Run) usize {
        return (self.n + rows_a_part - 1) / rows_a_part;
    }
    /// Row and column of patch `i`: four patches of a merged cell together.
    fn place(self: *const Run, i: usize) [2]usize {
        const across = self.size.across();
        const one = i / 4;
        return .{ one / across * 2 + (i % 4) / 2, (one % across) * 2 + i % 2 };
    }
};

/// The embeddings of a picture whose sides `grid.fit` gave, RGB in `pixels`:
/// `size.tokens()` rows of `out_width`.
pub fn run(weights: *const Weights, crew: Hands, pixels: []const u8, size: grid.Size, work: []align(64) u8, out: []f32) Error!void {
    const s = weights.shape;
    const tokens = size.tokens();
    if (pixels.len != size.width * size.height * 3 or out.len < tokens * weights.out_width or work.len < workBytes(s, tokens, crew.count + 1)) return error.NoRoom;
    const n = tokens * 4;
    const r = room(tokens);
    var taker: Taker = .{ .rest = @ptrCast(work[0 .. work.len / 4 * 4]) };
    var it: Run = .{
        .crew = crew,
        .shape = s,
        .isa = .detect(),
        .weights = weights,
        .size = size,
        .pixels = pixels,
        .n = n,
        .room = r,
        .x = taker.take(r * s.hidden),
        .attended = taker.take(r * s.hidden),
        .turn = taker.take(r * s.head()),
        .queries = taker.take(r * s.heads * s.head()),
        .keys = taker.take(r * s.heads * s.head()),
        .values = taker.take(r * s.heads * s.valueColumns()),
        .merged = taker.take(r / 4 * s.joined()),
        .unpacked = taker.take(weightValues(s)),
        .slot_values = std.mem.alignForward(usize, slotValues(s, r), 16),
        .slots = undefined,
        .out = out,
    };
    it.slots = taker.take(it.slot_values * (crew.count + 1));
    embedPatches(&it);
    for (weights.layer[0..s.layers]) |*layer| {
        if (crew.stopped()) return error.Cancelled;
        attention(&it, layer);
        feedForward(&it, layer);
    }
    mergePatches(&it);
    if (crew.stopped()) return error.Cancelled;
}

const Unpack = struct {
    pub const Part = struct { linear: Linear, inputs: usize, outputs: usize, to: []align(64) f32 };
    both: [2]Part,

    pub fn run(self: *const Unpack, part: usize, _: usize) void {
        const first = (self.both[0].outputs + PANEL - 1) / PANEL;
        const which = &self.both[@intFromBool(part >= first)];
        const p = if (part >= first) part - first else part;
        Matrix.unpack(which.linear.weight, which.inputs, which.outputs, p, which.to[p * which.inputs * PANEL ..][0 .. which.inputs * PANEL]);
    }
};

/// Two matrices of a layer out of the file, into the buffer all layers share.
fn unpackBoth(it: *Run, a: Linear, a_inputs: usize, a_outputs: usize, b: Linear, b_inputs: usize, b_outputs: usize) [2]Matrix {
    const split = Matrix.values(a_inputs, a_outputs);
    const job: Unpack = .{ .both = .{
        .{ .linear = a, .inputs = a_inputs, .outputs = a_outputs, .to = it.unpacked[0..split] },
        .{ .linear = b, .inputs = b_inputs, .outputs = b_outputs, .to = @alignCast(it.unpacked[split..][0..Matrix.values(b_inputs, b_outputs)]) },
    } };
    var out: [2]Matrix = undefined;
    var panels: usize = 0;
    for (&out, &job.both) |*m, *p| {
        m.* = .{ .data = p.to, .inputs = p.inputs, .outputs = p.outputs, .bias = p.linear.bias };
        panels += m.panels();
    }
    it.crew.each(panels, &job);
    return out;
}

// ── Patches ─────────────────────────────────────────────────────────────────

const Embed = struct {
    it: *Run,
    matrix: Matrix,

    pub fn run(self: *const Embed, part: usize, slot: usize) void {
        const it = self.it;
        const hidden = it.shape.hidden;
        const head_dim = it.shape.head();
        const turns = it.shape.turns();
        const in = it.scratch(slot)[0 .. rows_a_part * patch_values];
        const first = part * rows_a_part;
        const count: usize = @min(rows_a_part, it.n - first);
        const stride = it.size.width * 3;
        for (0..count) |k| {
            const row, const column = it.place(first + k);
            for (0..grid.patch) |y| {
                const from = it.pixels[(row * grid.patch + y) * stride + column * grid.patch * 3 ..][0 .. grid.patch * 3];
                for (0..grid.patch) |x| for (0..3) |c| {
                    in[k * patch_values + (c * grid.patch + y) * grid.patch + x] = (@as(f32, @floatFromInt(from[x * 3 + c])) - 127.5) / 127.5;
                };
            }
        }
        self.matrix.multiply(it.isa, in.ptr, patch_values, count, it.x[first * hidden ..].ptr, hidden);
        for (first..first + count) |i| {
            const row, const column = it.place(i);
            addPosition(it, row, column, it.x[i * hidden ..][0..hidden]);
            // The turns do not depend on the layer.
            const cosines = it.turn[i * head_dim ..][0..turns];
            const sines = it.turn[i * head_dim + turns ..][0..turns];
            for (0..turns / 2) |t| {
                const speed = 1 / std.math.pow(f64, 10000, @as(f64, @floatFromInt(2 * t)) / @as(f64, @floatFromInt(turns)));
                const down = @as(f64, @floatFromInt(row)) * speed;
                const across = @as(f64, @floatFromInt(column)) * speed;
                cosines[t] = @floatCast(@cos(down));
                sines[t] = @floatCast(@sin(down));
                cosines[turns / 2 + t] = @floatCast(@cos(across));
                sines[turns / 2 + t] = @floatCast(@sin(across));
            }
        }
    }

    /// torch.linspace(0, side - 1, count)[index]: from the nearer end.
    fn along(side: usize, index: usize, count: usize) f32 {
        const top: f32 = @floatFromInt(side - 1);
        const step = top / @as(f32, @floatFromInt(count - 1));
        return if (index < count / 2) step * @as(f32, @floatFromInt(index)) else top - step * @as(f32, @floatFromInt(count - 1 - index));
    }

    fn addPosition(it: *const Run, row: usize, column: usize, to: []f32) void {
        const table_side = it.shape.side;
        const y = along(table_side, row, it.size.height / grid.patch);
        const x = along(table_side, column, it.size.width / grid.patch);
        const y0: usize = @intFromFloat(y);
        const x0: usize = @intFromFloat(x);
        const dy = y - @as(f32, @floatFromInt(y0));
        const dx = x - @as(f32, @floatFromInt(x0));
        const y1 = @min(y0 + 1, table_side - 1);
        const x1 = @min(x0 + 1, table_side - 1);
        var total: [most_hidden]f32 = undefined;
        @memset(total[0..to.len], 0);
        for ([4][2]usize{ .{ y0, x0 }, .{ y0, x1 }, .{ y1, x0 }, .{ y1, x1 } }, [4]f32{ (1 - dy) * (1 - dx), (1 - dy) * dx, dy * (1 - dx), dy * dx }) |at, share| {
            var values: [most_hidden]f32 = undefined;
            read(it.weights.positions, ((at[0] * table_side) + at[1]) * to.len, values[0..to.len]);
            for (total[0..to.len], values[0..to.len]) |*t, v| t.* += v * share;
        }
        for (to, total[0..to.len]) |*t, v| t.* += v;
    }
};

fn embedPatches(it: *Run) void {
    const hidden = it.shape.hidden;
    const Sum = struct {
        it: *Run,
        pub fn run(self: *const @This(), p: usize, slot: usize) void {
            const to = self.it.unpacked[p * patch_values * PANEL ..][0 .. patch_values * PANEL];
            const other = self.it.scratch(slot)[0 .. patch_values * PANEL];
            Matrix.unpack(self.it.weights.patches[0], patch_values, self.it.shape.hidden, p, to);
            Matrix.unpack(self.it.weights.patches[1], patch_values, self.it.shape.hidden, p, other);
            for (to, other) |*a, b| a.* += b;
        }
    };
    it.crew.each(hidden / PANEL, &Sum{ .it = it });
    const matrix: Matrix = .{ .data = it.unpacked[0 .. patch_values * hidden], .inputs = patch_values, .outputs = hidden, .bias = it.weights.patch_bias };
    it.crew.each(it.parts(), &Embed{ .it = it, .matrix = matrix });
}

// ── A layer ─────────────────────────────────────────────────────────────────

/// Normalized rows to queries, keys and values, turned and laid out by head.
const Project = struct {
    it: *Run,
    matrix: Matrix,
    gain: [most_hidden]f32,
    bias: [most_hidden]f32,

    pub fn run(self: *const Project, part: usize, slot: usize) void {
        const it = self.it;
        const hidden = it.shape.hidden;
        const heads = it.shape.heads;
        const head_dim = it.shape.head();
        const value_columns = it.shape.valueColumns();
        const scratch = it.scratch(slot);
        const normal = scratch[0 .. rows_a_part * hidden];
        const all = scratch[rows_a_part * hidden ..][0 .. rows_a_part * hidden * 3];
        const first = part * rows_a_part;
        const count: usize = @min(rows_a_part, it.n - first);
        for (0..count) |k| normalize(it.x[(first + k) * hidden ..][0..hidden], self.gain[0..hidden], self.bias[0..hidden], normal[k * hidden ..][0..hidden]);
        self.matrix.multiply(it.isa, normal.ptr, hidden, count, all.ptr, hidden * 3);
        // The last panel is filled up with keys nobody asks for.
        for (count..std.mem.alignForward(usize, count, PANEL)) |k| @memset(all[k * hidden * 3 ..][0 .. hidden * 3], 0);
        for (0..std.mem.alignForward(usize, count, PANEL)) |k| {
            const i = first + k;
            const row = all[k * hidden * 3 ..][0 .. hidden * 3];
            for (0..heads) |h| {
                const query = row[h * head_dim ..][0..head_dim];
                const key = row[hidden + h * head_dim ..][0..head_dim];
                const value = row[hidden * 2 + h * head_dim ..][0..head_dim];
                if (k < count) {
                    const turn = it.turn[i * head_dim ..][0..head_dim];
                    rotate(query, turn);
                    rotate(key, turn);
                    @memcpy(it.queries[(h * it.room + i) * head_dim ..][0..head_dim], query);
                }
                const keys = it.keys[(h * it.room + i / PANEL * PANEL) * head_dim ..];
                for (key, 0..) |v, d| keys[d * PANEL + i % PANEL] = v;
                for (0..value_columns / PANEL) |c| {
                    const to = it.values[h * it.room * value_columns + (c * it.room + i) * PANEL ..][0..PANEL];
                    const from = value[c * PANEL ..][0..@min(PANEL, head_dim - c * PANEL)];
                    @memcpy(to[0..from.len], from);
                    @memset(to[from.len..], 0);
                }
            }
        }
    }

    /// The first half of a head with the second; `turn` has the cosines and
    /// then the sines. Each half is fours of numbers.
    fn rotate(v: []f32, turn: []const f32) void {
        const V = @Vector(4, f32);
        const half = v.len / 2;
        var i: usize = 0;
        while (i < half) : (i += 4) {
            const a: V = v[i..][0..4].*;
            const b: V = v[half + i ..][0..4].*;
            const c: V = turn[i..][0..4].*;
            const s: V = turn[half + i ..][0..4].*;
            v[i..][0..4].* = (a * c) - (b * s);
            v[half + i ..][0..4].* = (b * c) + (a * s);
        }
    }
};

const Attend = struct {
    it: *Run,

    pub fn run(self: *const Attend, part: usize, slot: usize) void {
        const it = self.it;
        const hidden = it.shape.hidden;
        const head_dim = it.shape.head();
        const value_columns = it.shape.valueColumns();
        const pieces = (it.n + query_rows - 1) / query_rows;
        const h = part / pieces;
        const first = (part % pieces) * query_rows;
        const count: usize = @min(query_rows, it.n - first);
        const width = std.mem.alignForward(usize, it.n, PANEL);
        const scores = it.scratch(slot)[0 .. query_rows * width];
        @memset(scores, 0);
        const queries = it.queries[(h * it.room + first) * head_dim ..].ptr;
        for (0..width / PANEL) |p| {
            kernels.addProduct(it.isa, count, head_dim, queries, head_dim, it.keys[(h * it.room + p * PANEL) * head_dim ..].ptr, scores.ptr + p * PANEL, width);
        }
        for (0..count) |r| weigh(scores[r * width ..][0..width], it.n, head_dim);
        for (0..value_columns / PANEL) |c| {
            var sums: [query_rows * PANEL]f32 = @splat(0);
            const panel = it.values[h * it.room * value_columns + c * it.room * PANEL ..].ptr;
            var i: usize = 0;
            while (i < it.n) : (i += depth_a_time) {
                kernels.addProduct(it.isa, count, @min(depth_a_time, it.n - i), scores.ptr + i, width, panel + i * PANEL, &sums, PANEL);
            }
            const some: usize = @min(PANEL, head_dim - c * PANEL);
            for (0..count) |r| @memcpy(it.attended[(first + r) * hidden + h * head_dim + c * PANEL ..][0..some], sums[r * PANEL ..][0..some]);
        }
    }

    /// Softmax of the scores over the root of a head's length. Shares below
    /// 1e-30 become zero: sums of them are numbers a CPU takes a hundred
    /// times longer for.
    fn weigh(row: []f32, n: usize, head_dim: usize) void {
        @memset(row[n..], -std.math.inf(f32));
        const scale: F8 = @splat(1 / @sqrt(@as(f32, @floatFromInt(head_dim))));
        var top: F8 = @splat(-std.math.inf(f32));
        var i: usize = 0;
        while (i < row.len) : (i += 8) top = @max(top, @as(F8, row[i..][0..8].*));
        const most: F8 = @splat(@reduce(.Max, top));
        var total: F8 = @splat(0);
        i = 0;
        while (i < row.len) : (i += 8) {
            const e = kernels.exp((@as(F8, row[i..][0..8].*) - most) * scale);
            const kept = @select(f32, e < @as(F8, @splat(1e-30)), @as(F8, @splat(0)), e);
            row[i..][0..8].* = kept;
            total += kept;
        }
        const share: F8 = @splat(1 / @reduce(.Add, total));
        i = 0;
        while (i < row.len) : (i += 8) row[i..][0..8].* = @as(F8, row[i..][0..8].*) * share;
    }
};

const Rejoin = struct {
    it: *Run,
    matrix: Matrix,

    pub fn run(self: *const Rejoin, part: usize, slot: usize) void {
        const it = self.it;
        const hidden = it.shape.hidden;
        const first = part * rows_a_part;
        const count: usize = @min(rows_a_part, it.n - first);
        const out = it.scratch(slot)[0 .. rows_a_part * hidden];
        self.matrix.multiply(it.isa, it.attended[first * hidden ..].ptr, hidden, count, out.ptr, hidden);
        for (it.x[first * hidden ..][0 .. count * hidden], out[0 .. count * hidden]) |*x, v| x.* += v;
    }
};

fn attention(it: *Run, layer: *const Layer) void {
    const hidden = it.shape.hidden;
    const matrices = unpackBoth(it, layer.qkv, hidden, hidden * 3, layer.out, hidden, hidden);
    var project: Project = .{ .it = it, .matrix = matrices[0], .gain = undefined, .bias = undefined };
    read(layer.ln1.weight, 0, project.gain[0..hidden]);
    read(layer.ln1.bias, 0, project.bias[0..hidden]);
    it.crew.each(it.parts(), &project);
    it.crew.each(it.shape.heads * ((it.n + query_rows - 1) / query_rows), &Attend{ .it = it });
    it.crew.each(it.parts(), &Rejoin{ .it = it, .matrix = matrices[1] });
}

const Feed = struct {
    it: *Run,
    up: Matrix,
    down: Matrix,
    gain: [most_hidden]f32,
    bias: [most_hidden]f32,

    pub fn run(self: *const Feed, part: usize, slot: usize) void {
        const it = self.it;
        const hidden = it.shape.hidden;
        const intermediate = it.shape.intermediate;
        const scratch = it.scratch(slot);
        const normal = scratch[0 .. rows_a_part * hidden];
        const wide = scratch[rows_a_part * hidden ..][0 .. rows_a_part * intermediate];
        const first = part * rows_a_part;
        const count: usize = @min(rows_a_part, it.n - first);
        for (0..count) |k| normalize(it.x[(first + k) * hidden ..][0..hidden], self.gain[0..hidden], self.bias[0..hidden], normal[k * hidden ..][0..hidden]);
        self.up.multiply(it.isa, normal.ptr, hidden, count, wide.ptr, intermediate);
        kernels.map(wide[0 .. count * intermediate], kernels.geluTanh);
        self.down.multiply(it.isa, wide.ptr, intermediate, count, normal.ptr, hidden);
        for (it.x[first * hidden ..][0 .. count * hidden], normal[0 .. count * hidden]) |*x, v| x.* += v;
    }
};

fn feedForward(it: *Run, layer: *const Layer) void {
    const hidden = it.shape.hidden;
    const intermediate = it.shape.intermediate;
    const matrices = unpackBoth(it, layer.up, hidden, intermediate, layer.down, intermediate, hidden);
    var feed: Feed = .{ .it = it, .up = matrices[0], .down = matrices[1], .gain = undefined, .bias = undefined };
    read(layer.ln2.weight, 0, feed.gain[0..hidden]);
    read(layer.ln2.bias, 0, feed.bias[0..hidden]);
    it.crew.each(it.parts(), &feed);
}

// ── The merger ──────────────────────────────────────────────────────────────

/// Its two matrices are larger than a layer's and its rows a quarter: a
/// panel at a time is unpacked, used for all rows and forgotten.
const Merge = struct {
    it: *Run,
    linear: Linear,
    outputs: usize,
    in: []const f32,
    out: []f32,
    gelu: bool,

    pub fn run(self: *const Merge, p: usize, slot: usize) void {
        const it = self.it;
        const joined = it.shape.joined();
        const panel = it.scratch(slot)[0 .. joined * PANEL];
        Matrix.unpack(self.linear.weight, joined, self.outputs, p, panel);
        const rows = it.n / 4;
        product(it.isa, panel.ptr, joined, self.linear.bias, PANEL, p * PANEL, self.in.ptr, joined, rows, self.out.ptr + p * PANEL, self.outputs);
        if (self.gelu) for (0..rows) |r| {
            for (self.out[r * self.outputs + p * PANEL ..][0..PANEL]) |*v| v.* = geluExact(v.*);
        };
    }
};

fn mergePatches(it: *Run) void {
    const hidden = it.shape.hidden;
    const joined = it.shape.joined();
    var gain: [most_hidden]f32 = undefined;
    var bias: [most_hidden]f32 = undefined;
    read(it.weights.post.weight, 0, gain[0..hidden]);
    read(it.weights.post.bias, 0, bias[0..hidden]);
    // Rows of four patches lie one after another already.
    for (0..it.n) |i| normalize(it.x[i * hidden ..][0..hidden], gain[0..hidden], bias[0..hidden], it.attended[i * hidden ..][0..hidden]);
    it.crew.each(joined / PANEL, &Merge{ .it = it, .linear = it.weights.first, .outputs = joined, .in = it.attended, .out = it.merged, .gelu = true });
    const width = it.weights.out_width;
    it.crew.each(width / PANEL, &Merge{ .it = it, .linear = it.weights.second, .outputs = width, .in = it.merged, .out = it.out, .gelu = false });
}

test "halves widen exactly" {
    var i: u32 = 0;
    while (i < 65536) : (i += 1) {
        const h: u16 = @intCast(i);
        if (h & 0x7c00 == 0x7c00) continue;
        const want: f32 = @as(f16, @bitCast(h));
        const got = widen(true, @splat(h))[5];
        try std.testing.expectEqual(@as(u32, @bitCast(want)), @as(u32, @bitCast(got)));
    }
}

test "exact GELU" {
    // x/2 (1 + erf(x/sqrt 2)), by Python's math.erf.
    for ([_][2]f32{ .{ 0, 0 }, .{ 1, 0.8413447460685429 }, .{ -1, -0.15865525393145707 }, .{ 2.5, 2.4844758366855 }, .{ -3, -0.004049694095 }, .{ 0.1, 0.05398278372770 } }) |pair| {
        try std.testing.expectApproxEqAbs(pair[1], geluExact(pair[0]), 3e-7);
    }
}
