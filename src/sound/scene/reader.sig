//! The words of a scene for the painter: the encoder of FLAN-T5 large
//! (Apache-2.0), written after transformers' modeling_t5.py (Apache-2.0).
//!
//! It is needed once for a scene, so its matrices are sent to the card one
//! after the other and never stay there.
const std = @import("std");
const gen = @import("image_gen");
const unigram = @import("unigram");
const files = @import("files.sig");
const device = gen.device;
const nn = gen.nn;
const weights = gen.weights;
const Device = device.Device;
const Tensor = files.Tensor;
pub const Error = files.Error;

pub const wide = 1024;
pub const max_tokens = 512;
const layers = 24;
const heads = 16;
const lanes = 64;
const hidden = 2816;
const rows = 32128;
const buckets = 32;
const farthest = 128;
const epsilon = 1e-6;
const end_of_text = 1;
pub const unknown = 2;

const Layer = struct {
    q: nn.Matrix,
    k: nn.Matrix,
    v: nn.Matrix,
    out: nn.Matrix,
    gate: nn.Matrix,
    up: nn.Matrix,
    down: nn.Matrix,
    norm: Tensor,
    forward_norm: Tensor,

    fn matrices(self: *const Layer) [7]*const nn.Matrix {
        return .{ &self.q, &self.k, &self.v, &self.out, &self.gate, &self.up, &self.down };
    }
};

/// Memory that `read` needs at most beside its matrices, and those.
pub const work = 2 * hidden * wide * 4 + max_tokens * (wide * (4 + 4 + 4 + 4 + 4 * 4) + hidden * 12) + heads * max_tokens * (max_tokens * 8 + 8) + (1 << 20);

/// About 12 MB: keep it static.
pub const Reader = struct {
    file: files.File = .{},
    layer: [layers]Layer = undefined,
    tokens: Tensor = .{},
    near: Tensor = .{},
    last: Tensor = .{},
    pieces: unigram.Tokenizer = undefined,
    space: unigram.Workspace = undefined,

    /// t5_encoder.gguf and spiece.model. The bytes stay where they are.
    pub fn open(self: *Reader, bytes: []const u8, list: []const u8) Error!void {
        weights.file_name = "t5_encoder.gguf";
        const f = &self.file;
        try f.open(bytes);
        self.tokens = try f.tensor("token_embd.weight", &.{ rows, wide });
        self.near = try f.tensor("enc.blk.0.attn_rel_b.weight", &.{ buckets, heads });
        self.last = try f.tensor("enc.output_norm.weight", &.{wide});
        for (&self.layer, 0..) |*l, i| {
            var own: files.Name = .{};
            const prefix = try own.of("enc.blk.{d}.", .{i});
            l.* = .{
                .q = try self.matrix(prefix, "attn_q", wide, wide),
                .k = try self.matrix(prefix, "attn_k", wide, wide),
                .v = try self.matrix(prefix, "attn_v", wide, wide),
                .out = try self.matrix(prefix, "attn_o", wide, wide),
                .gate = try self.matrix(prefix, "ffn_gate", hidden, wide),
                .up = try self.matrix(prefix, "ffn_up", hidden, wide),
                .down = try self.matrix(prefix, "ffn_down", wide, hidden),
                .norm = try self.gain(prefix, "attn_norm"),
                .forward_norm = try self.gain(prefix, "ffn_norm"),
            };
        }
        weights.file_name = "spiece.model";
        self.pieces.init(list) catch |err| return weights.wrong("the list of pieces: {t}", .{err});
        if (self.pieces.unknown != unknown) return weights.wrong("the list of pieces is another model's", .{});
        if (self.pieces.count > rows) return weights.wrong("there are {d} pieces and {d} rows for them", .{ self.pieces.count, rows });
    }
    fn matrix(self: *const Reader, prefix: []const u8, comptime name: []const u8, out: u64, in: u64) Error!nn.Matrix {
        var buf: files.Name = .{};
        return .{ .from = try self.file.tensor(try buf.of("{s}" ++ name ++ ".weight", .{prefix}), &.{ out, in }), .outputs = out, .inputs = in };
    }
    fn gain(self: *const Reader, prefix: []const u8, comptime name: []const u8) Error!Tensor {
        var buf: files.Name = .{};
        return self.file.tensor(try buf.of("{s}" ++ name ++ ".weight", .{prefix}), &.{wide});
    }

    pub const Split = struct { ids: []const u32, cut: bool };
    /// A text as the numbers of its pieces, the end marked.
    pub fn split(self: *Reader, text: []const u8, out: *[max_tokens]u32) Split {
        const got = self.pieces.encode(&self.space, text, out[0 .. max_tokens - 1]);
        out[got.count] = end_of_text;
        return .{ .ids = out[0 .. got.count + 1], .cut = got.truncated };
    }

    /// What the network makes of a text: out[ids][wide] on this processor.
    /// The products are of bf16 on the card: the network's numbers grow
    /// beyond what f16 can hold.
    pub fn read(self: *const Reader, d: *Device, ids: []const u32, out: []f32) Error!void {
        const was = d.operand;
        defer d.operand = was;
        if (d.card != null) d.operand = .bf16;
        const mark = d.used;
        defer d.used = mark;
        const n: u64 = ids.len;
        std.debug.assert(n != 0 and n <= max_tokens and out.len == n * wide);
        const kind = device.width(d.operand);
        const x = try d.take(n * wide * 4);
        for (ids, 0..) |id, i| self.tokens.read(@as(u64, id) * wide, out[i * wide ..][0..wide]);
        try d.put(x, std.mem.sliceAsBytes(out));
        const near = try self.nearness(d, n);
        for (&self.layer) |*l| {
            const inside = d.used;
            defer d.used = inside;
            const in = try d.take(n * wide * kind);
            const y = try d.take(n * wide * 4);
            try nn.normed(d, x, n, wide, epsilon, try nn.vector(d, l.norm), 0, in);
            try look(d, l, near, in, n, y);
            try d.run(.add, n * wide, .{ .p = .{ x, y, 0, 0, 0, 0 } });
            try nn.normed(d, x, n, wide, epsilon, try nn.vector(d, l.forward_norm), 0, in);
            {
                const deeper = d.used;
                defer d.used = deeper;
                const a = try d.take(n * hidden * 4);
                const b = try d.take(n * hidden * 4);
                const both = try d.take(n * hidden * kind);
                try l.gate.apply(d, in, n, a, 0);
                try l.up.apply(d, in, n, b, 0);
                try d.run(.gelu, n * hidden, .{ .p = .{ a, 0, b, both, 0, 0 }, .n = .{ hidden, nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
                try l.down.apply(d, both, n, y, 0);
            }
            try d.run(.add, n * wide, .{ .p = .{ x, y, 0, 0, 0, 0 } });
            for (l.matrices()) |m| device.Pages.done(m.from.bytes);
            try d.breathe();
        }
        const made = try d.take(n * wide * 4);
        const rms = try d.take(n * 4);
        try d.run(.row_rms, n, .{ .p = .{ x, rms, 0, 0, 0, 0 }, .n = .{ wide, 1, wide, 0, 0, 0, 0, 0, 0, 0 }, .f = .{ epsilon, 0 } });
        try d.run(.scaled, n * wide, .{ .p = .{ x, rms, try nn.vector(d, self.last), 0, made, 0 }, .n = .{ wide, nn.number(.f32), 0, 0, 0, 0, 0, 0, 0, 0 } });
        try d.get(std.mem.sliceAsBytes(out), made);
    }
    /// What each distance adds to the scores, the same in every layer:
    /// [head][key - query + n - 1].
    fn nearness(self: *const Reader, d: *Device, n: u64) Error!u64 {
        const each: usize = @intCast(2 * n - 1);
        const to = try d.take(heads * each * 4);
        var table: [buckets * heads]f32 = undefined;
        self.near.read(0, &table);
        for (0..heads) |h| {
            var row: [2 * max_tokens]f32 = undefined;
            for (row[0..each], 0..) |*r, i| r.* = table[bucket(@as(i32, @intCast(i)) - @as(i32, @intCast(n - 1))) * heads + h];
            try d.put(to + h * each * 4, std.mem.sliceAsBytes(row[0..each]));
        }
        return to;
    }

    /// All tokens look at all; out[n][wide] f32.
    fn look(d: *Device, l: *const Layer, near: u64, in: u64, n: u64, out: u64) Error!void {
        const mark = d.used;
        defer d.used = mark;
        const kind = device.width(d.operand);
        const line = std.mem.alignForward(u64, n, 16);
        const y = try d.take(n * wide * 4);
        const q = try d.take(n * wide * kind);
        const k = try d.take(n * wide * kind);
        const v = try d.take(wide * line * kind);
        for ([_]*const nn.Matrix{ &l.q, &l.k }, [_]u64{ q, k }) |m, to| {
            try m.apply(d, in, n, y, 0);
            try d.run(.sort_heads, n * wide, .{ .p = .{ y, 0, 0, 0, to, 0 }, .n = .{ lanes, heads, 0, wide, @intCast(n), nn.number(d.operand), 0, 0, 0, 0 } });
        }
        try l.v.apply(d, in, n, y, 0);
        try d.run(.turned, wide * line, .{ .p = .{ y, v, 0, 0, 0, 0 }, .n = .{ @intCast(n), wide, @intCast(line), nn.number(.f32), nn.number(d.operand), 0, 0, 0, 0, 0 } });
        const scores = try d.take(heads * n * n * 4);
        const shares = try d.take(heads * n * line * kind);
        for (0..heads) |h| try d.multiply(.{ .rows = n, .inner = lanes, .columns = n, .x = q + h * n * lanes * kind, .w = k + h * n * lanes * kind, .out = scores + h * n * n * 4 });
        try d.run(.soften, heads * n, .{ .p = .{ scores, near, shares, 0, 0, 0 }, .n = .{ @intCast(n), @intCast(n), @intCast(line), nn.number(d.operand), 0, 0, 0, 0, 0, 0 } });
        for (0..heads) |h| try d.multiply(.{ .rows = n, .inner = line, .columns = lanes, .x = shares + h * n * line * kind, .w = v + h * lanes * line * kind, .out = y + h * lanes * 4, .out_line = wide });
        try d.run(.convert, n * wide, .{ .p = .{ y, q, 0, 0, 0, 0 }, .n = .{ nn.number(.f32), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
        try l.out.apply(d, q, n, out, 0);
    }
};

/// Which row of the table a distance uses: near ones have their own, far
/// ones share. `from` is the key's place less the query's.
fn bucket(from: i32) usize {
    const half = buckets / 2;
    const own = half / 2;
    const side: usize = if (from > 0) half else 0;
    const far: u32 = @abs(from);
    if (far < own) return side + far;
    const ratio = @log(@as(f32, @floatFromInt(far)) / own) / @as(f32, @floatCast(@log(@as(f64, farthest / own)))) * (half - own);
    return side + @min(half - 1, own + @as(usize, @intFromFloat(ratio)));
}

test "scenes: which distances share a row" {
    // _relative_position_bucket of the reference
    for ([_][2]i32{ .{ 0, 0 }, .{ 1, 17 }, .{ -1, 1 }, .{ 7, 23 }, .{ 8, 24 }, .{ -8, 8 }, .{ 11, 24 }, .{ 12, 25 }, .{ -16, 10 }, .{ 100, 31 }, .{ -100, 15 }, .{ 500, 31 }, .{ -500, 15 } }) |c| {
        try std.testing.expectEqual(@as(usize, @intCast(c[1])), bucket(c[0]));
    }
}
