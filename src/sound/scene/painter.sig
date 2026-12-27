//! From noise to the latents of a scene, 25 for a second: the network of
//! Dasheng-AudioGen (paper 2605.27838) and what stands before it. Written
//! after its makers' dit.py, attention.py, modules.py, content_adapter.py,
//! scheduler.py and modeling_dasheng_audiogen.py (Apache-2.0, Xiaomi's
//! mispeech).
//!
//!   the reader's rows -> adapt -> the description and how long it lasts
//!   noise -> 16 blocks -> 1 block -> 16 blocks that also get what the
//!   first ones made, last first -> the way to go
//!
//! Each step is asked for twice, with and without the description. Without
//! it all that a token can look at is the same row, so that what it finds is
//! always the same: it is worked out once for each block.
const std = @import("std");
const gen = @import("image_gen");
const files = @import("files.sig");
const hand = @import("../voices/hand.sig");
const nn = gen.nn;
const Hand = hand.Hand;
const Loader = files.Loader;
const Kept = files.Kept;
const Name = files.Name;
const bytesOf = gen.device.width;
pub const Error = files.Error || error{
    /// Numbers grew beyond what 16 bits hold.
    NotSound,
};

/// Numbers of a latent, and how many of them last a second.
pub const latent = 1280;
pub const per_second = 25;
/// Rows of the reader and of the description.
pub const words = 1024;
pub const max_words = 512;
/// Twelve seconds; the makers' recordings last ten.
pub const max_rows = 300;
pub const max_steps = 100;

const wide = 1536;
const heads = 24;
const lanes = 64;
/// Heads as the attention takes them.
const broad = 128;
const hidden = 4 * wide;
const half = 16;
const count_blocks = 2 * half + 1;
const epsilon = 1e-5;
/// Rows for a step and block: shift and scale before the attention, the same
/// before the gated part, and how much of each is added.
const ada_rows = 6;
const lines = 2;
const waves = 256;

const Block = struct {
    q: Kept,
    k: Kept,
    v: Kept,
    out: Kept,
    q_norm: u64,
    k_norm: u64,
    cross_norm: u64,
    cross_q: Kept,
    cross_q_norm: u64,
    cross_out: Kept,
    /// What goes through the curve, and what it is multiplied with.
    bent: Kept,
    plain: Kept,
    /// Of `bent`, then of `plain`.
    bias: u64,
    down: Kept,
    /// Only in the last blocks.
    skip_norm: u64 = 0,
    skip: Kept = .{},

    fn load(l: *Loader, own: []const u8, last: bool) Error!Block {
        var x: Block = .{
            .q = try l.matrix(own, "attn.to_q", false, wide, wide),
            .k = try l.matrix(own, "attn.to_k", false, wide, wide),
            .v = try l.matrix(own, "attn.to_v", false, wide, wide),
            .out = try l.matrix(own, "attn.proj", true, wide, wide),
            .q_norm = try l.affine(own, "attn.norm_q", lanes),
            .k_norm = try l.affine(own, "attn.norm_k", lanes),
            .cross_norm = try l.affine(own, "norm2", wide),
            .cross_q = try l.matrix(own, "cross_attn.to_q", false, wide, wide),
            .cross_q_norm = try l.affine(own, "cross_attn.norm_q", lanes),
            .cross_out = try l.matrix(own, "cross_attn.proj", true, wide, wide),
            .bent = undefined,
            .plain = undefined,
            .bias = undefined,
            .down = try l.matrix(own, "mlp.net.2", true, wide, hidden),
        };
        var name: Name = .{};
        const both = try l.file.tensor(try name.of("{s}mlp.net.0.proj.weight", .{own}), &.{ 2 * hidden, wide });
        x.plain = try l.hold(files.piece(both, 0, hidden * wide), hidden, wide);
        x.bent = try l.hold(files.piece(both, hidden * wide, hidden * wide), hidden, wide);
        const bias = try l.file.tensor(try name.of("{s}mlp.net.0.proj.bias", .{own}), &.{2 * hidden});
        x.bias = try l.floats(files.piece(bias, hidden, hidden));
        // (each vector begins at a round place; hidden * 4 bytes are one)
        const behind = try l.floats(files.piece(bias, 0, hidden));
        std.debug.assert(behind == x.bias + hidden * 4);
        if (last) {
            x.skip_norm = try l.affine(own, "skip_norm", 2 * wide);
            x.skip = try l.matrix(own, "skip_linear", true, wide, 2 * wide);
        }
        return x;
    }
};

fn blockName(i: usize, buf: *Name) Error![]const u8 {
    if (i < half) return buf.of("backbone.in_blocks.{d}.", .{i});
    if (i == half) return "backbone.mid_block.";
    return buf.of("backbone.out_blocks.{d}.", .{i - half - 1});
}

/// 1 at first, 0 at the end: the noise that is left. Slow at first ("sway
/// sampling" with -1).
pub fn level(i: usize, steps: usize) f32 {
    const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps));
    return 1 - (t - (@cos(std.math.pi / 2.0 * t) - 1 + t));
}
/// The network knows a thousand whole times.
pub fn timeOf(x: f32) f32 {
    return @trunc(x * 1000);
}
/// What the network reads of a time.
pub fn waveRow(time: f32, out: *[waves]f32) void {
    for (0..waves / 2) |i| {
        const angle = time * @exp(-@log(@as(f32, 10000)) * @as(f32, @floatFromInt(i)) / (waves / 2));
        out[i] = @cos(angle);
        out[waves / 2 + i] = @sin(angle);
    }
}

pub const Painter = struct {
    file: *const files.File = undefined,
    blocks: [count_blocks]Block = undefined,
    embed: Kept = .{},
    last: Kept = .{},
    smooth: hand.Filter = .{},
    turns: u64 = 0,

    // Of the scene at work, on the device as long as its mark holds.
    tokens: u64 = 0,
    steps: u64 = 0,
    /// [step][block][ada_rows][wide]
    ada: u64 = 0,
    /// [step][2][wide]
    ada_last: u64 = 0,
    /// [block][head][token][broad], sorted keys and values of the description.
    keys: u64 = 0,
    values: u64 = 0,
    /// [block][line][wide]: added to every token.
    more: u64 = 0,

    /// Memory for a scene of the largest size beside what stays.
    pub fn need(on_card: bool) u64 {
        const kind: u64 = if (on_card) 2 else 4;
        const all = max_rows * lines;
        const stays = max_steps * (count_blocks * ada_rows + 2) * wide * 4 + count_blocks * (2 * heads * max_words * broad * kind + lines * wide * 4);
        // The widest moment is the gated part, or a matrix of the times.
        const step = half * all * wide * 4 + all * wide * (4 + kind) + 2 * all * hidden * (8 + kind) + hidden * wide * kind;
        const attention = 4 * all * wide * 4 + 6 * all * heads * broad * 4 + 2 * lines * heads * max_rows * max_rows * 4;
        const clocks = 6 * wide * wide * (2 + kind) + max_steps * (6 * wide + wide) * 8;
        const description = 4 * (max_words + 1) * wide * 8 + 2 * heads * max_words * 15 * 8 + 2 * wide * wide * 6;
        return stays + step + attention + clocks + description + (8 << 20);
    }
    pub fn load(self: *Painter, l: *Loader) Error!void {
        self.file = l.file;
        self.embed = try l.hold(try l.file.tensor("backbone.patch_embed.proj.weight", &.{ wide, latent, 1 }), wide, latent);
        self.embed.bias = try l.vector("", "backbone.patch_embed.proj.bias", &.{wide});
        for (&self.blocks, 0..) |*b, i| {
            var buf: Name = .{};
            b.* = try Block.load(l, try blockName(i, &buf), i > half);
        }
        self.last = try l.matrix("", "backbone.final_block.linear", true, latent, wide);
        self.smooth = try l.filter("", "backbone.final_block.final_layer", latent, latent, 3);
        const d = l.h.d;
        self.turns = try d.take(max_rows * lanes / 2 * 8);
        if (l.count) return;
        for (&S.turn, 0..) |*row, i| for (row, 0..) |*t, k| {
            const angle = @as(f64, @floatFromInt(i)) * std.math.pow(f64, 10000, -@as(f64, @floatFromInt(k)) / (lanes / 2));
            t.* = .{ @floatCast(@cos(angle)), @floatCast(@sin(angle)) };
        };
        try d.put(self.turns, std.mem.sliceAsBytes(&S.turn));
    }
    /// For matrices that are needed for a moment.
    fn loader(self: *const Painter, h: *const Hand) Loader {
        return .{ .h = h, .file = self.file, .on_card = h.d.card != null };
    }

    // ── The description ─────────────────────────────────────────────────

    /// The reader's rows as the network was taught to get them, and how many
    /// seconds such a scene lasts. `x`: [tokens][words], changed in place.
    pub fn adapt(self: *const Painter, h: *const Hand, x: []f32) Error!f32 {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const kind = nn.number(d.operand);
        const size = bytesOf(d.operand);
        const n: u64 = x.len / words;
        std.debug.assert(n != 0 and n <= max_words and x.len == n * words);
        const own_heads = words / lanes;
        const prompt = 14;
        var l = self.loader(h);
        const in = try d.take(@max(n, prompt) * words * size);
        const y = try d.take(n * words * 4);
        try h.s.send(y, x);
        try h.narrow(y, n * words, in);
        const text = try d.take(n * words * 4);
        try (try l.matrix("", "content_encoder.text_encoder.proj", true, words, words)).apply(h, in, n, text);

        // The text looks at the row of words that says what is asked for.
        const asked = try l.vector("", "instruction_embedding", &.{ 1, prompt, words });
        const three = try l.file.tensor("content_adapter.attn.in_proj_weight", &.{ 3 * words, words });
        const shift = try l.file.tensor("content_adapter.attn.in_proj_bias", &.{3 * words});
        const q = try d.take(own_heads * n * broad * size);
        const k = try d.take(own_heads * prompt * broad * size);
        const v = try d.take(own_heads * prompt * broad * size);
        for ([_]u64{ text, asked, asked }, [_]u64{ n, prompt, prompt }, [_]u64{ q, k, v }, 0..) |from, rows, to, i| {
            var m = try l.hold(files.piece(three, i * words * words, words * words), words, words);
            m.bias = try l.floats(files.piece(shift, i * words, words));
            try h.narrow(from, rows * words, in);
            const z = try d.take(rows * words * 4);
            try m.apply(h, in, rows, z);
            try sorted(h, z, 0, to, rows, 1, own_heads, if (i == 0) @sqrt(2.0) else 1);
        }
        const mixed = try d.take(n * own_heads * broad * 4);
        try (nn.Attention{ .q = q, .k = k, .v = v, .heads = own_heads, .lanes = broad, .queries = n, .keys = prompt }).run(d, mixed);
        try h.run(.gather, n * words, .{ .p = .{ mixed, in, 0, 0, 0, 0 }, .n = .{ lanes, own_heads, kind, 0, 0, 0, 0, 0, 0, 0 } });
        try (try l.matrix("", "content_adapter.attn.out_proj", true, words, words)).apply(h, in, n, y);
        try h.s.add(text, y, n * words);
        try h.norm(text, n, words, epsilon, try l.affine("", "content_adapter.norm", words), .f32, y);

        // How long, from the mean of all.
        var mean: [words]f32 = undefined;
        try d.get(std.mem.sliceAsBytes(x), y);
        for (&mean, 0..) |*m, c| {
            var sum: f64 = 0;
            for (0..@intCast(n)) |row| sum += x[row * words + c];
            m.* = @floatCast(sum / @as(f64, @floatFromInt(n)));
        }
        try h.narrow(y, n * words, in);
        var last = try l.hold(try l.file.tensor("content_adapter.content_proj.weight", &.{ words, words, 1 }), words, words);
        last.bias = try l.vector("", "content_adapter.content_proj.bias", &.{words});
        try last.apply(h, in, n, y);
        try d.get(std.mem.sliceAsBytes(x), y);
        try h.s.send(y, &mean);
        try h.narrow(y, words, in);
        try (try l.matrix("", "content_adapter.global_duration_mlp.0", true, words, words)).apply(h, in, 1, y);
        try h.bend(y, .relu, 0, 1, words, d.operand, in);
        try (try l.matrix("", "content_adapter.global_duration_mlp.3", true, 1, words)).apply(h, in, 1, y);
        var length: [1]f32 = undefined;
        try d.get(std.mem.sliceAsBytes(&length), y);
        for (x) |z| if (!std.math.isFinite(z)) return error.NotSound;
        const seconds = @exp(length[0]) - 1;
        return if (std.math.isFinite(seconds)) seconds else error.NotSound;
    }

    /// Heads out of rows of them, sorted and made `broad`.
    fn sorted(h: *const Hand, x: u64, turns: u64, out: u64, tokens: u64, some_lines: u64, some_heads: u64, by: f32) Error!void {
        return h.run(.heads, some_lines * some_heads * tokens * broad, .{
            .p = .{ x, turns, out, 0, 0, 0 },
            .n = .{ lanes, @intCast(some_heads), @intCast(tokens), nn.number(h.d.operand), 0, @intCast(some_heads * lanes), 0, 0, 0, 0 },
            .f = .{ by, 0 },
        });
    }

    /// Works out all that is the same for every step or every token. `text`:
    /// of `adapt`. It lies on the device until the caller sets `used` back.
    pub fn begin(self: *Painter, h: *const Hand, text: []const f32, steps: usize) Error!void {
        const d = h.d;
        std.debug.assert(steps != 0 and steps <= max_steps);
        self.tokens = text.len / words;
        self.steps = steps;
        const each = heads * self.tokens * broad * bytesOf(d.operand);
        self.ada = try d.take(self.steps * count_blocks * ada_rows * wide * 4);
        self.ada_last = try d.take(self.steps * 2 * wide * 4);
        self.keys = try d.take(count_blocks * each);
        self.values = try d.take(count_blocks * each);
        self.more = try d.take(count_blocks * lines * wide * 4);
        try self.times(h);
        try self.describe(h, text, each);
    }

    const S = struct {
        var turn: [max_rows][lanes / 2][2]f32 = undefined;
        var rows: [max_steps * ada_rows * wide]f32 = undefined;
        var turned: [ada_rows * wide]f32 = undefined;
        var sent: [(max_words + 1) * words]f32 = undefined;
        var affine: [4][wide]f32 = undefined;
    };
    fn times(self: *const Painter, h: *const Hand) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const n = self.steps;
        const some: usize = @intCast(n);
        var l = self.loader(h);
        const in = try d.take(n * wide * bytesOf(d.operand));
        const y = try d.take(n * ada_rows * wide * 4);
        for (0..some) |i| waveRow(timeOf(level(i, some)), S.rows[i * waves ..][0..waves]);
        try h.s.send(y, S.rows[0 .. some * waves]);
        try h.narrow(y, n * waves, in);
        for ([_]Kept{
            try l.matrix("", "backbone.time_embed.mlp.0", true, wide, waves),
            try l.matrix("", "backbone.time_embed.mlp.2", true, wide, wide),
        }) |m| {
            try m.apply(h, in, n, y);
            try h.bend(y, .silu, 0, 1, n * wide, d.operand, in);
        }
        for (0..count_blocks) |i| {
            const inside = d.used;
            defer d.used = inside;
            var buf: Name = .{};
            const own = try blockName(i, &buf);
            try (try l.matrix(own, "adaln.time_ada", true, ada_rows * wide, wide)).apply(h, in, n, y);
            const rows = S.rows[0 .. some * ada_rows * wide];
            try d.get(std.mem.sliceAsBytes(rows), y);
            var name: Name = .{};
            inline for (.{ "norm1.bias", "norm1.weight", "norm3.bias", "norm3.weight" }, 0..) |end, k| {
                (try self.file.tensor(try name.of("{s}" ++ end, .{own}), &.{wide})).read(0, &S.affine[k]);
            }
            for (0..some) |s| {
                folded(rows[s * ada_rows * wide ..][0 .. ada_rows * wide], &S.affine, &S.turned);
                try h.s.send(self.ada + (s * count_blocks + i) * ada_rows * wide * 4, &S.turned);
            }
            try d.breathe();
        }
        try (try l.matrix("", "backbone.time_ada_final", true, 2 * wide, wide)).apply(h, in, n, y);
        const rows = S.rows[0 .. some * 2 * wide];
        try d.get(std.mem.sliceAsBytes(rows), y);
        (try self.file.tensor("backbone.final_block.norm.bias", &.{wide})).read(0, &S.affine[0]);
        (try self.file.tensor("backbone.final_block.norm.weight", &.{wide})).read(0, &S.affine[1]);
        for (0..some) |s| {
            const row = rows[s * 2 * wide ..][0 .. 2 * wide];
            under(row[0..wide], row[wide..], &S.affine[0], &S.affine[1]);
        }
        try h.s.send(self.ada_last, rows);
    }
    /// (x * scale + shift) * (1 + more) + further, as one scale and shift.
    fn under(further: *[wide]f32, more: *[wide]f32, shift: *const [wide]f32, scale: *const [wide]f32) void {
        for (further, more, shift, scale) |*a, *b, s, z| {
            a.* += s * (1 + b.*);
            b.* = z * (1 + b.*);
        }
    }
    /// The network's order is shift, scale and gate of the attention, then
    /// of the gated part.
    fn folded(x: *[ada_rows * wide]f32, norms: *const [4][wide]f32, out: *[ada_rows * wide]f32) void {
        const to = [ada_rows]usize{ 0, 1, 4, 2, 3, 5 };
        for (to, 0..) |place, i| @memcpy(out[place * wide ..][0..wide], x[i * wide ..][0..wide]);
        under(out[0..wide], out[wide..][0..wide], &norms[0], &norms[1]);
        under(out[2 * wide ..][0..wide], out[3 * wide ..][0..wide], &norms[2], &norms[3]);
        for (out[4 * wide ..][0..wide]) |*g| g.* = std.math.tanh(1 - g.*);
        for (out[5 * wide ..][0..wide]) |*g| g.* = 1 - g.*;
    }

    fn describe(self: *const Painter, h: *const Hand, text: []const f32, each: u64) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const size = bytesOf(d.operand);
        const kind = nn.number(d.operand);
        const n = self.tokens;
        // One row of zeros behind it stands for no description.
        const all = n + 1;
        var l = self.loader(h);
        const in = try d.take(all * wide * size);
        const y = try d.take(all * wide * 4);
        const e = try d.take(all * wide * 4);
        @memcpy(S.sent[0..text.len], text);
        @memset(S.sent[text.len..][0..words], 0);
        try h.s.send(y, S.sent[0 .. text.len + words]);
        try h.narrow(y, all * words, in);
        try (try l.matrix("", "backbone.context_embed.0", true, wide, words)).apply(h, in, all, y);
        try h.bend(y, .silu, 0, 1, all * wide, d.operand, in);
        try (try l.matrix("", "backbone.context_embed.2", true, wide, wide)).apply(h, in, all, e);
        // What could follow in time, and here never does: nothing at all,
        // and a row that says so.
        const along = try d.take(2 * words * 4);
        @memset(S.sent[0..words], 0);
        (try self.file.tensor("dummy_ta_embed", &.{words})).read(0, S.sent[words..][0..words]);
        try h.s.send(along, S.sent[0 .. 2 * words]);

        for (&self.blocks, 0..) |*b, i| {
            const inside = d.used;
            defer d.used = inside;
            var buf: Name = .{};
            const own = try blockName(i, &buf);
            const more = self.more + i * lines * wide * 4;
            try h.norm(along, 2, words, epsilon, try l.affine(own, "ta_context_norm", words), d.operand, in);
            try (try l.matrix(own, "ta_context_projection", false, wide, words)).apply(h, in, 2, more);

            try h.norm(e, all, wide, epsilon, try l.affine(own, "norm_context", wide), d.operand, in);
            try (try l.matrix(own, "cross_attn.to_k", false, wide, wide)).apply(h, in, n, y);
            try h.norm(y, n * heads, lanes, epsilon, try l.affine(own, "cross_attn.norm_k", lanes), .f32, y);
            try sorted(h, y, 0, self.keys + i * each, n, 1, heads, 1);
            try (try l.matrix(own, "cross_attn.to_v", false, wide, wide)).apply(h, in, all, y);
            try sorted(h, y, 0, self.values + i * each, n, 1, heads, 1);
            try d.run(.convert, wide, .{ .p = .{ y + n * wide * 4, in, 0, 0, 0, 0 }, .n = .{ nn.number(.f32), kind, 0, 0, 0, 0, 0, 0, 0, 0 } });
            try b.cross_out.apply(h, in, 1, y);
            try h.s.add(more, y, wide);
            try d.breathe();
        }
    }

    // ── The steps ───────────────────────────────────────────────────────

    /// Which way to go from x, [rows][latent], without the description and
    /// with it: out[line][row][latent].
    pub fn ask(self: *const Painter, h: *const Hand, x: []const f32, step: usize, out: []f32) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const n: u64 = x.len / latent;
        std.debug.assert(n != 0 and n <= max_rows and x.len == n * latent and out.len == lines * x.len and step < self.steps);
        const all = lines * n;
        const y = try d.take(all * wide * 4);
        const in = try d.take(all * wide * bytesOf(d.operand));
        const kept = try d.take(half * all * wide * 4);
        const spare = try d.take(n * latent * 4);
        try h.s.send(spare, x);
        try h.narrow(spare, n * latent, in);
        try self.embed.apply(h, in, n, y);
        try h.s.copy(y, y + n * wide * 4, n * wide);
        for (0..count_blocks) |i| {
            if (i > half) try self.join(h, &self.blocks[i], y, kept + (count_blocks - 1 - i) * all * wide * 4, all);
            try self.think(h, i, step, y, n);
            if (i < half) try h.s.copy(y, kept + i * all * wide * 4, all * wide);
        }
        try h.norm(y, all, wide, epsilon, self.ada_last + step * 2 * wide * 4, d.operand, in);
        try self.last.apply(h, in, all, y);
        for (0..lines) |line| {
            const part = line * n * latent;
            try h.slide(&self.smooth, y + part * 4, n, n, .{ .before = 1 }, spare);
            try d.get(std.mem.sliceAsBytes(out[@intCast(part)..][0..x.len]), spare);
        }
        // (asks whether to stop)
        try d.breathe();
    }
    fn join(_: *const Painter, h: *const Hand, b: *const Block, x: u64, kept: u64, rows: u64) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const both = try d.take(rows * 2 * wide * 4);
        const in = try d.take(rows * 2 * wide * bytesOf(d.operand));
        try h.run(.beside, rows * 2 * wide, .{ .p = .{ x, kept, both, 0, 0, 0 }, .n = .{ wide, wide, 0, 0, 0, 0, 0, 0, 0, 0 } });
        try h.norm(both, rows, 2 * wide, epsilon, b.skip_norm, d.operand, in);
        try b.skip.apply(h, in, rows, x);
    }
    /// x[line][row][wide], in place.
    fn think(self: *const Painter, h: *const Hand, i: usize, step: usize, x: u64, n: u64) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const b = &self.blocks[i];
        const kind = nn.number(d.operand);
        const size = bytesOf(d.operand);
        const all = lines * n;
        const ada = self.ada + (step * count_blocks + i) * ada_rows * wide * 4;
        const gates = ada + 4 * wide * 4;
        const in = try d.take(all * wide * size);
        const y = try d.take(all * wide * 4);
        {
            const inside = d.used;
            defer d.used = inside;
            try h.norm(x, all, wide, epsilon, ada, d.operand, in);
            const each = lines * heads * n * broad;
            const q = try d.take(each * size);
            const k = try d.take(each * size);
            const v = try d.take(each * size);
            try b.q.apply(h, in, all, y);
            try h.norm(y, all * heads, lanes, epsilon, b.q_norm, .f32, y);
            // The attention divides by the root of its lanes, which are
            // twice as many here, half of them empty.
            try sorted(h, y, self.turns, q, n, lines, heads, @sqrt(2.0));
            try b.k.apply(h, in, all, y);
            try h.norm(y, all * heads, lanes, epsilon, b.k_norm, .f32, y);
            try sorted(h, y, self.turns, k, n, lines, heads, 1);
            try b.v.apply(h, in, all, y);
            try sorted(h, y, 0, v, n, lines, heads, 1);
            const mixed = try d.take(each * 4);
            try (nn.Attention{ .q = q, .k = k, .v = v, .heads = lines * heads, .lanes = broad, .queries = n, .keys = n, .room = 2 * lines * heads * max_rows * max_rows }).run(d, mixed);
            try h.run(.merged, all * wide, .{ .p = .{ mixed, 0, in, 0, 0, 0 }, .n = .{ lanes, heads, @intCast(n), lines, kind, 0, 0, 0, 0, 0 } });
            try b.out.apply(h, in, all, y);
            try d.run(.add_gated, all * wide, .{ .p = .{ x, y, gates, 0, 0, 0 }, .n = .{ wide, 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
        }
        const with = x + n * wide * 4;
        for ([_]u64{ x, with }, 0..) |to, line| try h.s.bias(to, self.more + (i * lines + line) * wide * 4, n, wide);
        {
            const inside = d.used;
            defer d.used = inside;
            const each = heads * self.tokens * broad * size;
            try h.norm(with, n, wide, epsilon, b.cross_norm, d.operand, in);
            try b.cross_q.apply(h, in, n, y);
            try h.norm(y, n * heads, lanes, epsilon, b.cross_q_norm, .f32, y);
            const q = try d.take(heads * n * broad * size);
            try sorted(h, y, 0, q, n, 1, heads, @sqrt(2.0));
            const mixed = try d.take(n * heads * broad * 4);
            try (nn.Attention{ .q = q, .k = self.keys + i * each, .v = self.values + i * each, .heads = heads, .lanes = broad, .queries = n, .keys = self.tokens, .room = 2 * lines * heads * max_rows * max_rows }).run(d, mixed);
            try h.run(.gather, n * wide, .{ .p = .{ mixed, in, 0, 0, 0, 0 }, .n = .{ lanes, heads, kind, 0, 0, 0, 0, 0, 0, 0 } });
            try b.cross_out.apply(h, in, n, y);
            try h.s.add(with, y, n * wide);
        }
        const large = try d.take(all * 2 * hidden * 4);
        const both = try d.take(all * hidden * size);
        try h.norm(x, all, wide, epsilon, ada + 2 * wide * 4, d.operand, in);
        try b.bent.product(h, in, all, large, 2 * hidden);
        try b.plain.product(h, in, all, large + hidden * 4, 2 * hidden);
        try h.s.bias(large, b.bias, all, 2 * hidden);
        try h.run(.joined, all * hidden, .{ .p = .{ large, both, 0, 0, 0, 0 }, .n = .{ hidden, kind, 1, 0, 0, 0, 0, 0, 0, 0 } });
        try b.down.apply(h, both, all, y);
        try d.run(.add_gated, all * wide, .{ .p = .{ x, y, gates + wide * 4, 0, 0, 0 }, .n = .{ wide, 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
    }

    /// One step on: x to less noise. `way` has room for both answers.
    pub fn advance(self: *const Painter, h: *const Hand, x: []f32, step: usize, guidance: f32, way: []f32) Error!void {
        try self.ask(h, x, step, way);
        const steps: usize = @intCast(self.steps);
        const by = level(step + 1, steps) - level(step, steps);
        var good = true;
        for (x, way[0..x.len], way[x.len..]) |*z, without, with| {
            z.* += by * (without + guidance * (with - without));
            good = good and std.math.isFinite(z.*);
        }
        if (!good) return error.NotSound;
    }
};

test "scenes: times from noise to sound" {
    const t = std.testing;
    try t.expectEqual(@as(f32, 1000), timeOf(level(0, 25)));
    try t.expect(@abs(level(25, 25)) < 1e-6);
    // The cosine of a quarter turn: slow at first.
    for (0..26) |i| try t.expectApproxEqAbs(@cos(std.math.pi / 2.0 * @as(f32, @floatFromInt(i)) / 25), level(i, 25), 1e-6);
    var row: [waves]f32 = undefined;
    waveRow(500, &row);
    try t.expectApproxEqAbs(@as(f32, @cos(500.0)), row[0], 1e-4);
    try t.expectApproxEqAbs(@as(f32, @sin(500.0)), row[waves / 2], 1e-4);
    // exp(-ln(10000) / 2) = 0.01
    try t.expectApproxEqAbs(@as(f32, @cos(5.0)), row[waves / 4], 1e-4);
}

test "scenes: two scales and shifts in one" {
    const S = struct {
        var further: [wide]f32 = @splat(0.25);
        var more: [wide]f32 = @splat(0.5);
        const shift: [wide]f32 = @splat(-2);
        const scale: [wide]f32 = @splat(3);
    };
    Painter.under(&S.further, &S.more, &S.shift, &S.scale);
    // (7 * 3 - 2) * 1.5 + 0.25
    try std.testing.expectApproxEqAbs(@as(f32, 28.75), 7 * S.more[5] + S.further[5], 1e-5);
}
