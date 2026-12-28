//! The prompt for Wan: its pieces, and the encoder of UMT5, which reads
//! them. Written after transformers' modeling_umt5.py (Apache-2.0).
//!
//! It is needed once for a prompt, so its matrices are sent to the card one
//! after the other and never stay there.
const std = @import("std");
const gen = @import("image_gen");
const files = @import("files.sig");
const unigram = @import("unigram");
const device = gen.device;
const nn = gen.nn;
const weights = gen.weights;
const Device = device.Device;
pub const Error = files.Error;

pub const max_tokens = 512;
pub const max_layers = 48;
pub const max_width = 4096;
const max_heads = 128;
const buckets = 32;
const farthest = 128;
const epsilon = 1e-6;
const end_of_text = 1;

const Layer = struct {
    q: nn.Matrix,
    k: nn.Matrix,
    v: nn.Matrix,
    out: nn.Matrix,
    gate: nn.Matrix,
    up: nn.Matrix,
    down: nn.Matrix,
    norm: weights.Tensor,
    forward_norm: weights.Tensor,
    near: weights.Tensor,

    fn matrices(self: *const Layer) [7]*const nn.Matrix {
        return .{ &self.q, &self.k, &self.v, &self.out, &self.gate, &self.up, &self.down };
    }
};

/// About 13 MB: keep it static.
pub const Encoder = struct {
    file: files.Gguf = .{},
    width: usize = 0,
    hidden: usize = 0,
    heads: usize = 0,
    lanes: usize = 0,
    layer_count: usize = 0,
    layers: [max_layers]Layer = undefined,
    tokens: weights.Tensor = .{},
    token_count: usize = 0,
    last_norm: weights.Tensor = .{},
    pieces: unigram.Tokenizer = undefined,
    space: unigram.Workspace = undefined,
    clean: [unigram.max_text]u8 = undefined,

    pub fn open(self: *Encoder, bytes: []const u8) Error!void {
        try self.file.open(bytes);
        try self.opened();
    }
    /// The same when `file` is open already.
    pub fn opened(self: *Encoder) Error!void {
        const f = &self.file;
        const table = try f.shape("token_embd.weight");
        self.token_count = @intCast(table[0]);
        self.width = @intCast(table[table.len - 1]);
        const near = try f.shape("enc.blk.0.attn_rel_b.weight");
        self.heads = @intCast(near[near.len - 1]);
        const q = try f.shape("enc.blk.0.attn_q.weight");
        const inner: usize = @intCast(q[0]);
        self.hidden = @intCast((try f.shape("enc.blk.0.ffn_up.weight"))[0]);
        if (self.heads == 0 or self.heads > max_heads or inner % self.heads != 0 or (inner / self.heads) % 16 != 0 or self.width > max_width or self.width % 16 != 0 or self.hidden % 16 != 0 or self.token_count < 2) return weights.wrong("a reader of {d} by {d} numbers is not known here", .{ self.width, self.hidden });
        self.lanes = inner / self.heads;
        self.tokens = try f.tensor("token_embd.weight", &.{ self.token_count, self.width });
        self.last_norm = try f.tensor("enc.output_norm.weight", &.{self.width});
        self.layer_count = 0;
        while (self.layer_count < max_layers) : (self.layer_count += 1) {
            var n: weights.Name = .{};
            const i = self.layer_count;
            if (!f.has(try n.of("enc.blk.{d}.attn_q.weight", .{i}))) break;
            self.layers[i] = .{
                .q = try self.matrix(try n.of("enc.blk.{d}.attn_q.weight", .{i}), inner, self.width),
                .k = try self.matrix(try n.of("enc.blk.{d}.attn_k.weight", .{i}), inner, self.width),
                .v = try self.matrix(try n.of("enc.blk.{d}.attn_v.weight", .{i}), inner, self.width),
                .out = try self.matrix(try n.of("enc.blk.{d}.attn_o.weight", .{i}), self.width, inner),
                .gate = try self.matrix(try n.of("enc.blk.{d}.ffn_gate.weight", .{i}), self.hidden, self.width),
                .up = try self.matrix(try n.of("enc.blk.{d}.ffn_up.weight", .{i}), self.hidden, self.width),
                .down = try self.matrix(try n.of("enc.blk.{d}.ffn_down.weight", .{i}), self.width, self.hidden),
                .norm = try f.tensor(try n.of("enc.blk.{d}.attn_norm.weight", .{i}), &.{self.width}),
                .forward_norm = try f.tensor(try n.of("enc.blk.{d}.ffn_norm.weight", .{i}), &.{self.width}),
                .near = try f.tensor(try n.of("enc.blk.{d}.attn_rel_b.weight", .{i}), &.{ buckets, self.heads }),
            };
        }
        if (self.layer_count == 0) return weights.wrong("the file has no layers", .{});
    }
    fn matrix(self: *const Encoder, name: []const u8, outputs: u64, inputs: u64) Error!nn.Matrix {
        return .{ .from = try self.file.tensor(name, &.{ outputs, inputs }), .outputs = outputs, .inputs = inputs };
    }
    /// The model's list of pieces: a SentencePiece file. It stays open.
    pub fn openPieces(self: *Encoder, bytes: []const u8) Error!void {
        self.pieces.init(bytes) catch |err| return weights.wrong("the list of pieces: {t}", .{err});
        if (self.pieces.count > self.token_count) return weights.wrong("there are {d} pieces and {d} rows for them", .{ self.pieces.count, self.token_count });
    }

    pub const Split = struct { ids: []const u32, cut: bool };
    /// A prompt as the numbers of its pieces, the end marked.
    pub fn split(self: *Encoder, prompt: []const u8, out: *[max_tokens]u32) Split {
        const n = @min(prompt.len, self.clean.len);
        for (prompt[0..n], self.clean[0..n]) |c, *to| to.* = if (std.ascii.isWhitespace(c)) ' ' else c;
        const got = self.pieces.encode(&self.space, self.clean[0..n], out[0 .. max_tokens - 1]);
        out[got.count] = end_of_text;
        return .{ .ids = out[0 .. got.count + 1], .cut = got.truncated or n < prompt.len };
    }

    /// Memory that `encode` needs at most.
    pub fn need(self: *const Encoder, d: *const Device) u64 {
        const kind = device.width(d.operand);
        const n: u64 = max_tokens;
        const inner = self.heads * self.lanes;
        var most: u64 = 0;
        for (self.layers[0].matrices()) |m| most = @max(most, m.outputs * m.inputs * kind + m.bytes());
        return most + n * self.width * (4 + 4 + kind) + n * inner * (4 + 3 * kind) + self.heads * n * n * (4 + kind) + self.heads * 2 * n * 4 + n * self.hidden * (8 + kind) + (1 << 20);
    }

    /// What the model makes of a prompt: out[ids][width] on this processor.
    pub fn encode(self: *const Encoder, d: *Device, ids: []const u32, out: []f32) Error!void {
        const mark = d.used;
        defer d.used = mark;
        const n: u64 = ids.len;
        const w = self.width;
        const kind = device.width(d.operand);
        const x = try d.take(n * w * 4);
        for (ids, 0..) |id, i| self.tokens.read(@as(u64, id) * w, out[i * w ..][0..w]);
        try d.put(x, std.mem.sliceAsBytes(out[0..@intCast(n * w)]));
        for (self.layers[0..self.layer_count], 0..) |*l, i| {
            for (self.layers[i..@min(i + 3, self.layer_count)], 0..) |*next, ahead| {
                if (ahead == 2 or i == 0) for (next.matrices()) |m| device.Pages.soon(m.from.bytes);
            }
            const inside = d.used;
            defer d.used = inside;
            const in = try d.take(n * w * kind);
            const y = try d.take(n * w * 4);
            try nn.normed(d, x, n, w, epsilon, try nn.vector(d, l.norm), 0, in);
            try self.look(d, l, in, n, y);
            try d.run(.add, n * w, .{ .p = .{ x, y, 0, 0, 0, 0 } });
            try nn.normed(d, x, n, w, epsilon, try nn.vector(d, l.forward_norm), 0, in);
            {
                const deeper = d.used;
                defer d.used = deeper;
                const a = try d.take(n * self.hidden * 4);
                const b = try d.take(n * self.hidden * 4);
                const both = try d.take(n * self.hidden * kind);
                try l.gate.apply(d, in, n, a, 0);
                try l.up.apply(d, in, n, b, 0);
                try d.run(.gelu, n * self.hidden, .{ .p = .{ a, 0, b, both, 0, 0 }, .n = .{ @intCast(self.hidden), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
                try l.down.apply(d, both, n, y, 0);
            }
            try d.run(.add, n * w, .{ .p = .{ x, y, 0, 0, 0, 0 } });
            for (l.matrices()) |m| device.Pages.done(m.from.bytes);
            try d.breathe();
        }
        const last = try d.take(n * w * 4);
        const rms = try d.take(n * 4);
        try d.run(.row_rms, n, .{ .p = .{ x, rms, 0, 0, 0, 0 }, .n = .{ @intCast(w), 1, @intCast(w), 0, 0, 0, 0, 0, 0, 0 }, .f = .{ epsilon, 0 } });
        try d.run(.scaled, n * w, .{ .p = .{ x, rms, try nn.vector(d, self.last_norm), 0, last, 0 }, .n = .{ @intCast(w), nn.number(.f32), 0, 0, 0, 0, 0, 0, 0, 0 } });
        try d.get(std.mem.sliceAsBytes(out[0..@intCast(n * w)]), last);
    }

    /// All tokens look at all, and nearness counts; out[n][width] f32.
    fn look(self: *const Encoder, d: *Device, l: *const Layer, in: u64, n: u64, out: u64) Error!void {
        const mark = d.used;
        defer d.used = mark;
        const kind = device.width(d.operand);
        const lanes = self.lanes;
        const heads = self.heads;
        const inner = heads * lanes;
        const line = std.mem.alignForward(u64, n, 16);
        const y = try d.take(n * inner * 4);
        const q = try d.take(n * inner * kind);
        const k = try d.take(n * inner * kind);
        const v = try d.take(inner * line * kind);
        for ([_]*const nn.Matrix{ &l.q, &l.k }, [_]u64{ q, k }) |m, to| {
            try m.apply(d, in, n, y, 0);
            try d.run(.sort_heads, n * inner, .{ .p = .{ y, 0, 0, 0, to, 0 }, .n = .{ @intCast(lanes), @intCast(heads), 0, @intCast(inner), @intCast(n), nn.number(d.operand), 0, 0, 0, 0 } });
        }
        try l.v.apply(d, in, n, y, 0);
        try d.run(.turned, inner * line, .{ .p = .{ y, v, 0, 0, 0, 0 }, .n = .{ @intCast(n), @intCast(inner), @intCast(line), nn.number(.f32), nn.number(d.operand), 0, 0, 0, 0, 0 } });
        const scores = try d.take(heads * n * n * 4);
        const shares = try d.take(heads * n * line * kind);
        const near = try d.take(heads * (2 * n - 1) * 4);
        for (0..heads) |h| {
            var row: [2 * max_tokens]f32 = undefined;
            for (row[0..@intCast(2 * n - 1)], 0..) |*r, i| {
                var one: [1]f32 = undefined;
                l.near.read(bucket(@as(i32, @intCast(i)) - @as(i32, @intCast(n - 1))) * heads + h, &one);
                r.* = one[0];
            }
            try d.put(near + h * (2 * n - 1) * 4, std.mem.sliceAsBytes(row[0..@intCast(2 * n - 1)]));
            try d.multiply(.{ .rows = n, .inner = lanes, .columns = n, .x = q + h * n * lanes * kind, .w = k + h * n * lanes * kind, .out = scores + h * n * n * 4 });
        }
        try d.run(.soften, heads * n, .{ .p = .{ scores, near, shares, 0, 0, 0 }, .n = .{ @intCast(n), @intCast(n), @intCast(line), nn.number(d.operand), 0, 0, 0, 0, 0, 0 } });
        for (0..heads) |h| try d.multiply(.{ .rows = n, .inner = line, .columns = lanes, .x = shares + h * n * line * kind, .w = v + h * lanes * line * kind, .out = y + h * lanes * 4, .out_line = inner });
        try d.run(.convert, n * inner, .{ .p = .{ y, q, 0, 0, 0, 0 }, .n = .{ nn.number(.f32), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
        try l.out.apply(d, q, n, out, 0);
    }
};

/// Which row of the table a distance uses: near ones have their own, far
/// ones share. `from` is the key's place less the query's.
fn bucket(from: i32) u64 {
    const half = buckets / 2;
    const own = half / 2;
    const side: u64 = if (from > 0) half else 0;
    const far: u32 = @abs(from);
    if (far < own) return side + far;
    const ratio = @log(@as(f32, @floatFromInt(far)) / own) / @as(f32, @floatCast(@log(@as(f64, farthest / own)))) * (half - own);
    return side + @min(half - 1, own + @as(u64, @intFromFloat(ratio)));
}

test "distances" {
    // _relative_position_bucket of the reference
    for ([_][2]i32{ .{ 0, 0 }, .{ 1, 17 }, .{ -1, 1 }, .{ 7, 23 }, .{ 8, 24 }, .{ -8, 8 }, .{ 11, 24 }, .{ 12, 25 }, .{ -16, 10 }, .{ 100, 31 }, .{ -100, 15 }, .{ 500, 31 }, .{ -500, 15 } }) |c| {
        try std.testing.expectEqual(@as(u64, @intCast(c[1])), bucket(c[0]));
    }
}
