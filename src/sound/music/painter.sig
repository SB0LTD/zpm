//! The networks that make a song's latents out of noise: ACE-Step 1.5's
//! diffusion transformer, what reads its description and lyrics, and what
//! turns the planner's sounds into hints for each moment (and a finished
//! song into such sounds, for a new version of it).
//!
//! Each part is loaded for its own stage; between them lie only rows of
//! numbers in this computer's memory.
//!
//! After ACE-Step 1.5 (MIT License, Copyright (c) 2026 ACEStep),
//! modeling_acestep_v15_turbo.py. The rounding of the sounds is "Finite
//! Scalar Quantization" (2309.15505) as in vector-quantize-pytorch (MIT
//! License, Copyright (c) 2020 Phil Wang), residual_fsq.py, version 1.27.15.
const std = @import("std");
const gen = @import("image_gen");
const cards = @import("../cards.sig");
const network = @import("../network.sig");
const kernels = @import("../kernels.sig");
const brain = @import("../brain.sig");
const qwen = @import("qwen.sig");
const words = @import("words.sig");
const Sound = cards.Sound;
const Loader = network.Loader;
const Matrix = network.Matrix;
const nn = gen.nn;
const width = gen.device.width;
const epsilon = qwen.epsilon;
pub const Error = network.Error;

pub const wide = 2048;
const hidden = 6144;
pub const latents = 64;
pub const layers = 24;
/// Rows of latents that make one token of the transformer.
pub const patch = 2;
/// Rows of latents that make one of the planner's sounds.
pub const together = 5;
/// The colour of a voice or band is taken from so many rows.
const colour_rows = 750;
pub const max_text = 1024;
pub const max_lyrics = 4096;
/// Rows of conditions at most: lyrics, one of colour, description.
pub const max_conditions = max_text + max_lyrics + 1;

// ── What is read ────────────────────────────────────────────────────────

/// Qwen3-Embedding-0.6B (Apache-2.0): what a description means, and the
/// table of words that lyrics are looked up in.
pub const Reader = struct {
    stack: qwen.Stack = .{},
    table: gen.weights.Tensor = undefined,
    turns: u64 = 0,
    pub const size = 1024;
    const table_rows = 151_669;

    pub fn load(self: *Reader, l: *Loader, eight: bool) Error!void {
        if (!l.count) self.table = try l.file.tensor("embed_tokens.weight", &.{ table_rows, size });
        self.stack = try .load(l, "", 28, size, 3072, eight);
        self.turns = if (l.count) try l.s.d.take(max_text * qwen.lanes / 2 * 8) else try qwen.turns(l.s, max_text);
    }
    pub fn bytes(self: *const Reader, rows: u64) u64 {
        return self.stack.bytes(rows, false, 0) + rows * size * 8 + 1024;
    }
    /// Words as they stand in the table: out[token][size].
    pub fn look(self: *const Reader, ids: []const u32, out: []f32) void {
        for (ids, 0..) |id, i| self.table.read(@as(u64, id) * size, out[i * size ..][0..size]);
    }
    /// Words in their context: out[token][size].
    pub fn read(self: *const Reader, s: *const Sound, ids: []const u32, out: []f32) Error!void {
        const d = s.d;
        const mark = d.used;
        defer d.used = mark;
        std.debug.assert(ids.len <= max_text and out.len == ids.len * size);
        const x = try d.take(out.len * 4);
        self.look(ids, out);
        try s.send(x, out);
        try self.stack.run(s, x, .{ .tokens = ids.len, .turns = self.turns, .causal = true });
        try finished(s, &self.stack, x, ids.len, out);
    }
};
/// Rows through a stack's last norm, to this processor.
fn finished(s: *const Sound, stack: *const qwen.Stack, x: u64, rows: u64, out: []f32) Error!void {
    const mark = s.d.used;
    defer s.d.used = mark;
    const h = try s.d.take(rows * stack.width * width(s.d.operand));
    try stack.finish(s, x, rows, h);
    try s.d.run(.convert, rows * stack.width, .{ .p = .{ h, x, 0, 0, 0, 0 }, .n = .{ nn.number(s.d.operand), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
    try s.d.get(std.mem.sliceAsBytes(out), x);
}

/// What the painter looks at all the time: lyrics, colour, description.
pub const Conditions = struct {
    text: Matrix = .{},
    lyrics_in: network.Projection = .{},
    lyrics: qwen.Stack = .{},
    colour_in: network.Projection = .{},
    colour: qwen.Stack = .{},
    turns: u64 = 0,

    pub fn load(self: *Conditions, l: *Loader) Error!void {
        self.text = try l.matrix("", &.{"encoder.text_projector"}, &.{wide}, Reader.size, false);
        self.lyrics_in = try l.projection("encoder.lyric_encoder.embed_tokens", wide, Reader.size);
        self.lyrics = try .load(l, "encoder.lyric_encoder.", 8, wide, hidden, false);
        self.colour_in = try l.projection("encoder.timbre_encoder.embed_tokens", wide, latents);
        self.colour = try .load(l, "encoder.timbre_encoder.", 4, wide, hidden, false);
        const places = max_lyrics;
        self.turns = if (l.count) try l.s.d.take(places * qwen.lanes / 2 * 8) else try qwen.turns(l.s, places);
    }
    pub fn bytes(self: *const Conditions, rows: u64) u64 {
        const most = @max(rows, colour_rows);
        return self.lyrics.bytes(most, true, 0) + most * (wide * 4 + Reader.size * 8 + wide * 2) + 1024;
    }

    /// out[token][wide]
    pub fn describe(self: *const Conditions, s: *const Sound, said: []const f32, out: []f32) Error!void {
        const d = s.d;
        const mark = d.used;
        defer d.used = mark;
        const rows = said.len / Reader.size;
        const x = try d.take(rows * wide * 4);
        const h = try d.take(rows * Reader.size * width(d.operand));
        try s.send(x, said);
        try s.narrow(x, h, said.len);
        try self.text.apply(s, h, rows, x);
        try d.get(std.mem.sliceAsBytes(out), x);
    }
    pub fn sing(self: *const Conditions, s: *const Sound, said: []const f32, out: []f32) Error!void {
        return self.through(s, &self.lyrics_in, &self.lyrics, said, out);
    }
    /// The colour of a sound's first 30 seconds: one row.
    pub fn listen(self: *const Conditions, s: *const Sound, rows: []const f32, out: []f32) Error!void {
        const S = struct {
            var all: [colour_rows * wide]f32 = undefined;
        };
        std.debug.assert(rows.len == colour_rows * latents);
        try self.through(s, &self.colour_in, &self.colour, rows, &S.all);
        @memcpy(out, S.all[0..wide]);
    }
    fn through(self: *const Conditions, s: *const Sound, in: *const network.Projection, stack: *const qwen.Stack, said: []const f32, out: []f32) Error!void {
        const d = s.d;
        const mark = d.used;
        defer d.used = mark;
        const rows = said.len / in.m.inputs;
        const x = try d.take(rows * wide * 4);
        {
            const inside = d.used;
            defer d.used = inside;
            const h = try d.take(said.len * width(d.operand));
            try s.send(x, said);
            try s.narrow(x, h, said.len);
            try in.apply(s, h, rows, x);
        }
        try stack.run(s, x, .{ .tokens = rows, .turns = self.turns, .near = true });
        try finished(s, stack, x, rows, out);
    }
};

// ── The planner's sounds ────────────────────────────────────────────────

/// A sound's number is six small numbers: which of so many steps.
pub const levels = [_]u32{ 8, 8, 8, 5, 5, 5 };
pub const sounds = blk: {
    var n: u32 = 1;
    for (levels) |x| n *= x;
    break :blk n;
};
fn stepsOf(sound: u32) [levels.len]f32 {
    var out: [levels.len]f32 = undefined;
    var left = sound;
    for (&out, levels) |*x, n| {
        x.* = @as(f32, @floatFromInt(left % n)) * 2 / @as(f32, @floatFromInt(n - 1)) - 1;
        left /= n;
    }
    return out;
}
fn soundOf(x: [levels.len]f32) u32 {
    var sound: u32 = 0;
    var by: u32 = 1;
    for (x, levels) |raw, n| {
        sound += stepOf(raw, n) * by;
        by *= n;
    }
    return sound;
}
/// Which of `n` steps a number becomes.
pub fn stepOf(raw: f32, n: u32) u32 {
    const most: f32 = @floatFromInt(n - 1);
    const c = 1 + 1 / most;
    const soft = std.math.clamp(std.math.tanh(raw / c) * c, -1, 1);
    return @intFromFloat(@floor(most * (soft + 1) / 2 + 0.5));
}

pub const Hints = struct {
    // From latents to sounds.
    in: network.Projection = .{},
    again: network.Projection = .{},
    gather: qwen.Stack = .{},
    small: [levels.len][wide]f32 = undefined,
    small_bias: [levels.len]f32 = undefined,
    first: [wide]f32 = undefined,
    // And back.
    large: [wide][levels.len]f32 = undefined,
    large_bias: [wide]f32 = undefined,
    spread_in: network.Projection = .{},
    places: [together][wide]f32 = undefined,
    spread: qwen.Stack = .{},
    out: network.Projection = .{},
    turns: u64 = 0,
    listens: bool = false,
    rows: [piece * together * wide]f32 = undefined,
    /// The six numbers of each sound of the last piece `listen` heard, before
    /// they became steps: what music_check compares.
    before: [piece][levels.len]f32 = undefined,

    /// Sounds worked on at once.
    const piece = 256;

    /// `listens`: also what makes sounds of latents.
    pub fn load(self: *Hints, l: *Loader, listens: bool) Error!void {
        self.listens = listens;
        if (listens) {
            self.in = try l.projection("tokenizer.audio_acoustic_proj", wide, latents);
            self.again = try l.projection("tokenizer.attention_pooler.embed_tokens", wide, wide);
            self.gather = try .load(l, "tokenizer.attention_pooler.", 2, wide, hidden, false);
        }
        self.spread_in = try l.projection("detokenizer.embed_tokens", wide, wide);
        self.spread = try .load(l, "detokenizer.", 2, wide, hidden, false);
        self.out = try l.projection("detokenizer.proj_out", latents, wide);
        self.turns = if (l.count) try l.s.d.take(8 * qwen.lanes / 2 * 8) else try qwen.turns(l.s, 8);
        if (l.count) return;
        const f = l.file;
        (try f.tensor("detokenizer.special_tokens", &.{ 1, together, wide })).read(0, std.mem.bytesAsSlice(f32, std.mem.sliceAsBytes(&self.places)));
        (try f.tensor("tokenizer.quantizer.project_out.weight", &.{ wide, levels.len })).read(0, std.mem.bytesAsSlice(f32, std.mem.sliceAsBytes(&self.large)));
        (try f.tensor("tokenizer.quantizer.project_out.bias", &.{wide})).read(0, &self.large_bias);
        if (!listens) return;
        (try f.tensor("tokenizer.attention_pooler.special_token", &.{ 1, 1, wide })).read(0, &self.first);
        (try f.tensor("tokenizer.quantizer.project_in.weight", &.{ levels.len, wide })).read(0, std.mem.bytesAsSlice(f32, std.mem.sliceAsBytes(&self.small)));
        (try f.tensor("tokenizer.quantizer.project_in.bias", &.{levels.len})).read(0, &self.small_bias);
    }
    pub fn bytes(self: *const Hints) u64 {
        const rows = piece * (together + 1);
        return self.spread.bytes(rows, false, 0) + rows * wide * (4 + 4 + 2 + 4) + 4096;
    }

    /// Rows of latents, five for each sound.
    pub fn listen(self: *Hints, s: *const Sound, rows: []const f32, out: []u32) Error!void {
        std.debug.assert(self.listens and rows.len == out.len * together * latents);
        var at: usize = 0;
        while (at < out.len) : (at += piece) {
            // (a usize: @min alone gives the narrowest whole number that holds
            // `piece`, and the products below would run over in it)
            const n: usize = @min(piece, out.len - at);
            try self.some(s, rows[at * together * latents ..][0 .. n * together * latents], out[at..][0..n]);
            try s.d.breathe();
        }
    }
    fn some(self: *Hints, s: *const Sound, rows: []const f32, out: []u32) Error!void {
        const d = s.d;
        const mark = d.used;
        defer d.used = mark;
        const n = out.len;
        const all = n * together;
        std.debug.assert(rows.len == all * latents);
        const x = try d.take(n * (together + 1) * wide * 4);
        const y = try d.take(all * wide * 4);
        const h = try d.take(all * wide * width(d.operand));
        try s.send(x, rows);
        try s.narrow(x, h, rows.len);
        try self.in.apply(s, h, all, y);
        try s.narrow(y, h, all * wide);
        try self.again.apply(s, h, all, y);
        // [place][line]: a row of its own in front, that gathers the others.
        for (0..n) |i| @memcpy(self.rows[i * wide ..][0..wide], &self.first);
        try s.send(x, self.rows[0 .. n * wide]);
        try turned(s, y, n, together, x + n * wide * 4);
        try self.gather.run(s, x, .{ .tokens = together + 1, .lines = n, .turns = self.turns });
        try finished(s, &self.gather, x, n, self.rows[0 .. n * wide]);
        for (out, self.before[0..n], 0..) |*sound, *six, i| {
            six.* = self.small_bias;
            for (six, &self.small) |*v, *weights| {
                for (weights, self.rows[i * wide ..][0..wide]) |w, r| v.* += w * r;
            }
            sound.* = soundOf(six.*);
        }
    }

    /// Sounds to five rows of latents each.
    pub fn say(self: *Hints, s: *const Sound, from: []const u32, out: []f32) Error!void {
        std.debug.assert(out.len == from.len * together * latents);
        var at: usize = 0;
        while (at < from.len) : (at += piece) {
            const n: usize = @min(piece, from.len - at);
            try self.part(s, from[at..][0..n], out[at * together * latents ..][0 .. n * together * latents]);
            try s.d.breathe();
        }
    }
    fn part(self: *Hints, s: *const Sound, from: []const u32, out: []f32) Error!void {
        const d = s.d;
        const mark = d.used;
        defer d.used = mark;
        const n = from.len;
        const x = try d.take(n * together * wide * 4);
        const y = try d.take(n * together * wide * 4);
        const h = try d.take(n * together * wide * width(d.operand));
        for (from, 0..) |sound, i| {
            const six = stepsOf(sound);
            for (self.rows[i * wide ..][0..wide], &self.large, self.large_bias) |*v, *weights, b| {
                v.* = b;
                for (weights, six) |w, r| v.* += w * r;
            }
        }
        try s.send(x, self.rows[0 .. n * wide]);
        try s.narrow(x, h, n * wide);
        try self.spread_in.apply(s, h, n, y);
        // Each five times, each time with its place's own numbers.
        for (0..together) |place| for (0..n) |i| @memcpy(self.rows[(place * n + i) * wide ..][0..wide], &self.places[place]);
        try s.send(x, self.rows[0 .. n * together * wide]);
        for (0..together) |place| try s.add(x + place * n * wide * 4, y, n * wide);
        try self.spread.run(s, x, .{ .tokens = together, .lines = n, .turns = self.turns });
        try self.spread.finish(s, x, n * together, h);
        try self.out.apply(s, h, n * together, y);
        const got = self.rows[0 .. n * together * latents];
        try d.get(std.mem.sliceAsBytes(got), y);
        for (0..together) |place| for (0..n) |i| @memcpy(out[(i * together + place) * latents ..][0..latents], got[(place * n + i) * latents ..][0..latents]);
    }
};
/// [line][token] to [token][line], rows of `wide`.
fn turned(s: *const Sound, from: u64, lines: u64, tokens: u64, to: u64) Error!void {
    for (0..@intCast(tokens)) |t| {
        // An "image" of lines, of which one token's row each is taken.
        try s.run(.wave, lines * wide, .{
            .p = .{ from + t * wide * 4, 0, 0, to + t * lines * wide * 4, 0, 0 },
            .n = .{ wide, 0, @intCast(tokens), @intCast(lines), 0, @intCast(lines * tokens - t), 0, 0, 0, 0 },
        });
    }
}

// ── The transformer ─────────────────────────────────────────────────────

/// A matrix's outputs `first` to `first + n`.
fn outputsOf(m: *const Matrix, first: u64, n: u64) Matrix {
    var x = m.*;
    x.outputs = n;
    x.place += first * m.line * @as(u64, if (m.kind == .eight) 1 else 2);
    if (m.kind == .eight) x.factors += first * m.line / cards.group * 2;
    return x;
}

pub const Painter = struct {
    in: Matrix = .{},
    in_bias: u64 = 0,
    conditions: network.Projection = .{},
    layer: [layers]Layer = undefined,
    norm: u64 = 0,
    out: Matrix = .{},
    out_bias: u64 = 0,
    turns: u64 = 0,
    /// Shift, scale and gate of the attention, and of the forward part, for
    /// each layer; then shift and scale of the end.
    moves: u64 = 0,
    tables: [layers][6][wide]f32 = undefined,
    last_table: [2][wide]f32 = undefined,
    times: [2]Time = undefined,
    /// What the second of them says at all times.
    still: [7][wide]f32 = undefined,
    has_still: bool = false,
    /// Keys and values of the conditions: [layer][keys, values][head][row].
    seen: u64 = 0,
    seen_room: u64 = 0,
    seen_rows: u64 = 0,
    tokens: u64 = 0,
    eight: bool = false,
    move: [layers * 6 + 2][wide]f32 = undefined,

    const Layer = struct {
        first: u64,
        second: u64,
        third: u64,
        attention: qwen.Attention,
        cross: qwen.Attention,
        forward: qwen.Forward,
    };

    /// For so many rows of latents, and of conditions.
    pub fn load(self: *Painter, l: *Loader, rows: u64, conditions: u64, eight: bool) Error!void {
        const d = l.s.d;
        self.eight = eight;
        self.has_still = false;
        self.tokens = rows / patch;
        self.in = .{ .outputs = wide, .inputs = 3 * latents * patch, .line = 3 * latents * patch, .place = try d.take(wide * 3 * latents * patch * 2) };
        self.out = .{ .outputs = latents * patch, .inputs = wide, .line = wide, .place = try d.take(latents * patch * wide * 2) };
        self.in_bias = try l.vector("decoder.proj_in.1.bias", &.{wide});
        self.out_bias = try d.take(patch * latents * 4);
        if (!l.count) try self.ends(l);
        self.conditions = try l.projection("decoder.condition_embedder", wide, wide);
        for (&self.layer, 0..) |*x, i| {
            var buf: gen.weights.Name = .{};
            const own = try buf.of("decoder.layers.{d}.", .{i});
            var name: gen.weights.Name = .{};
            x.* = .{
                .first = try l.vector(try name.of("{s}self_attn_norm.weight", .{own}), &.{wide}),
                .second = try l.vector(try name.of("{s}cross_attn_norm.weight", .{own}), &.{wide}),
                .third = try l.vector(try name.of("{s}mlp_norm.weight", .{own}), &.{wide}),
                .attention = try .load(l, own, "self_attn", wide, eight),
                .cross = try .load(l, own, "cross_attn", wide, eight),
                .forward = try .load(l, own, wide, hidden, eight),
            };
            if (!l.count) (try l.file.tensor(try name.of("{s}scale_shift_table", .{own}), &.{ 1, 6, wide })).read(0, std.mem.bytesAsSlice(f32, std.mem.sliceAsBytes(&self.tables[i])));
        }
        self.norm = try l.vector("decoder.norm_out.weight", &.{wide});
        self.moves = try d.take((layers * 6 + 2) * wide * 4);
        self.seen_room = conditions;
        self.seen = try d.take(layers * 2 * qwen.key_line * conditions * width(d.operand));
        self.turns = if (l.count) try d.take(self.tokens * qwen.lanes / 2 * 8) else try qwen.turns(l.s, self.tokens);
        if (l.count) return;
        (try l.file.tensor("decoder.scale_shift_table", &.{ 1, 2, wide })).read(0, std.mem.bytesAsSlice(f32, std.mem.sliceAsBytes(&self.last_table)));
        try self.times[0].open(l.file, "decoder.time_embed");
        try self.times[1].open(l.file, "decoder.time_embed_r");
    }
    /// The convolutions at both ends, whose places are as far apart as they
    /// are wide: products, with weights in another order.
    fn ends(self: *Painter, l: *Loader) Error!void {
        const S = struct {
            var line: [@max(3 * latents * patch, wide)]u16 = undefined;
        };
        const n = 3 * latents;
        const in = try l.file.tensor("decoder.proj_in.1.weight", &.{ wide, n, patch });
        for (0..wide) |o| {
            for (0..n) |c| {
                var two: [patch]f32 = undefined;
                in.read((o * n + c) * patch, &two);
                for (two, 0..) |x, place| S.line[place * n + c] = kernels.toBrain(x);
            }
            try l.s.d.put(self.in.place + o * n * patch * 2, std.mem.sliceAsBytes(S.line[0 .. n * patch]));
        }
        const back = try l.file.tensor("decoder.proj_out.1.weight", &.{ wide, latents, patch });
        for (0..patch) |place| for (0..latents) |o| {
            for (0..wide) |c| {
                var one: [1]f32 = undefined;
                back.read((c * latents + o) * patch + place, &one);
                S.line[c] = kernels.toBrain(one[0]);
            }
            try l.s.d.put(self.out.place + (place * latents + o) * wide * 2, std.mem.sliceAsBytes(S.line[0..wide]));
        };
        var b: [latents]f32 = undefined;
        (try l.file.tensor("decoder.proj_out.1.bias", &.{latents})).read(0, &b);
        for (0..patch) |place| try l.s.send(self.out_bias + place * latents * 4, &b);
    }

    pub fn bytes(self: *const Painter, conditions: u64) u64 {
        const t = self.tokens;
        const work = qwen.Work.bytes(t, wide, hidden, t > qwen.reach + 1, 0, self.eight);
        const keep = conditions * (wide * (4 + 2 + 4) + qwen.heads * 4);
        return @max(work + t * (wide * 4 + 3 * latents * patch * 6 + 4), keep + 2 * hidden * wide * 2) + 8192;
    }

    /// What is looked at from now on: rows of `Conditions`.
    pub fn look(self: *Painter, s: *const Sound, rows: []const f32) Error!void {
        const d = s.d;
        const mark = d.used;
        defer d.used = mark;
        const n = rows.len / wide;
        std.debug.assert(n <= self.seen_room);
        self.seen_rows = n;
        const x = try d.take(rows.len * 4);
        const h = try d.take(rows.len * width(d.operand));
        const rms = try d.take(n * qwen.key_heads * 4);
        try s.send(x, rows);
        try s.narrow(x, h, rows.len);
        const y = try d.take(rows.len * 4);
        try self.conditions.apply(s, h, n, y);
        try s.narrow(y, h, rows.len);
        for (&self.layer, 0..) |*layer, i| {
            const both = outputsOf(&layer.cross.qkv, qwen.line, 2 * qwen.key_line);
            try both.apply(s, h, n, y);
            const to = self.seenOf(s, i);
            try qwen.sorted(s, y, 2 * qwen.key_line, rms, n, 1, layer.cross.k_norm, 0, qwen.key_heads, 0, to[0], n, 0);
            try qwen.sorted(s, y, 2 * qwen.key_line, rms, n, 1, 0, 0, qwen.key_heads, qwen.key_line, to[1], n, 0);
        }
        try d.breathe();
    }
    fn seenOf(self: *const Painter, s: *const Sound, i: usize) [2]u64 {
        const each = qwen.key_line * self.seen_room * width(s.d.operand);
        return .{ self.seen + 2 * i * each, self.seen + (2 * i + 1) * each };
    }

    /// The way from the noisy song x to noise at the time t (1: only noise).
    /// context, x and out: rows of latents.
    pub fn way(self: *Painter, s: *const Sound, context: []const f32, x: []const f32, t: f32, out: []f32) Error!void {
        const d = s.d;
        const mark = d.used;
        defer d.used = mark;
        const rows = x.len / latents;
        const tokens = rows / patch;
        const n = tokens * wide;
        std.debug.assert(rows % patch == 0 and tokens <= self.tokens and context.len == x.len and out.len == x.len);
        try self.at(s, t);
        const state = try d.take(n * 4);
        {
            const inside = d.used;
            defer d.used = inside;
            const S = struct {
                var some: [512][3 * latents]f32 = undefined;
            };
            const raw = try d.take(rows * 3 * latents * 4);
            var row: usize = 0;
            while (row < rows) : (row += S.some.len) {
                const part = S.some[0..@min(S.some.len, rows - row)];
                for (part, row..) |*to, i| {
                    @memcpy(to[0..latents], context[i * latents ..][0..latents]);
                    @memset(to[latents .. 2 * latents], 1);
                    @memcpy(to[2 * latents ..], x[i * latents ..][0..latents]);
                }
                try s.send(raw + row * 3 * latents * 4, std.mem.bytesAsSlice(f32, std.mem.sliceAsBytes(part)));
            }
            const h = try d.take(rows * 3 * latents * width(d.operand));
            try s.narrow(raw, h, rows * 3 * latents);
            try self.in.apply(s, h, tokens, state);
            try s.bias(state, self.in_bias, tokens, wide);
        }
        const near = tokens > qwen.reach + 1;
        const w: qwen.Work = try .take(s, tokens, wide, hidden, near, 0);
        const rms = try d.take(tokens * 4);
        for (&self.layer, 0..) |*layer, i| {
            const m = self.moves + i * 6 * wide * 4;
            try moved(s, state, rms, tokens, layer.first, m, w.h);
            try layer.attention.run(s, &w, .{ .tokens = tokens, .turns = self.turns, .near = near and i % 2 == 0 });
            try gated(s, state, w.y, m + 2 * wide * 4, n);

            try nn.normed(d, state, tokens, wide, epsilon, layer.second, 0, w.h);
            try outputsOf(&layer.cross.qkv, 0, qwen.line).apply(s, w.h, tokens, w.y);
            try qwen.sorted(s, w.y, qwen.line, w.rms, tokens, 1, layer.cross.q_norm, 0, qwen.heads, 0, w.q, tokens, 0);
            const seen = self.seenOf(s, i);
            try (nn.Attention{ .q = w.q, .k = seen[0], .v = seen[1], .heads = qwen.heads, .share = qwen.share, .lanes = qwen.lanes, .queries = tokens, .keys = self.seen_rows }).run(d, w.mixed);
            try s.narrow(w.mixed, w.q, tokens * qwen.line);
            try layer.cross.out.apply(s, w.q, tokens, w.y);
            try s.add(state, w.y, n);

            try moved(s, state, rms, tokens, layer.third, m + 3 * wide * 4, w.h);
            try layer.forward.run(s, &w, tokens);
            try gated(s, state, w.y, m + 5 * wide * 4, n);
            try d.breathe();
        }
        try moved(s, state, rms, tokens, self.norm, self.moves + layers * 6 * wide * 4, w.h);
        try self.out.apply(s, w.h, tokens, w.y);
        try s.bias(w.y, self.out_bias, tokens, patch * latents);
        try d.get(std.mem.sliceAsBytes(out), w.y);
    }
    fn moved(s: *const Sound, x: u64, rms: u64, rows: u64, gain: u64, shift: u64, out: u64) Error!void {
        try s.d.run(.row_rms, rows, .{ .p = .{ x, rms, 0, 0, 0, 0 }, .n = .{ wide, 1, wide, 0, 0, 0, 0, 0, 0, 0 }, .f = .{ epsilon, 0 } });
        return s.run(.moved, rows * wide, .{ .p = .{ x, rms, gain, shift, shift + wide * 4, out }, .n = .{ wide, nn.number(s.d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
    }
    fn gated(s: *const Sound, x: u64, y: u64, gate: u64, n: u64) Error!void {
        return s.d.run(.add_gated, n, .{ .p = .{ x, y, gate, gate, 0, 0 }, .n = .{ wide, 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
    }

    /// Moves all layers to a time.
    fn at(self: *Painter, s: *const Sound, t: f32) Error!void {
        const pool = s.d.pool;
        if (!self.has_still) {
            self.times[1].at(pool, 0, &self.still);
            self.has_still = true;
        }
        var now: [7][wide]f32 = undefined;
        self.times[0].at(pool, t, &now);
        for (&now, &self.still) |*a, *b| for (a, b) |*x, y| {
            x.* += y;
        };
        for (&self.tables, 0..) |*table, i| for (table, 0..) |*row, k| {
            for (&self.move[i * 6 + k], row, now[1 + k]) |*x, a, b| x.* = a + b;
        };
        for (&self.last_table, 0..) |*row, k| for (&self.move[layers * 6 + k], row, now[0]) |*x, a, b| {
            x.* = a + b;
        };
        try s.send(self.moves, std.mem.bytesAsSlice(f32, std.mem.sliceAsBytes(&self.move)));
    }
};

/// What a time means: one row for the end, six for the layers.
const Time = struct {
    matrix: [3]gen.weights.Tensor,
    bias: [3]gen.weights.Tensor,
    const waves = 256;
    const sizes = [3][2]u64{ .{ wide, waves }, .{ wide, wide }, .{ 6 * wide, wide } };

    fn open(self: *Time, file: *const network.File, comptime name: []const u8) Error!void {
        inline for (.{ ".linear_1", ".linear_2", ".time_proj" }, 0..) |own, i| {
            self.matrix[i] = try file.tensor(name ++ own ++ ".weight", &sizes[i]);
            self.bias[i] = try file.tensor(name ++ own ++ ".bias", &.{sizes[i][0]});
        }
    }
    fn at(self: *const Time, pool: anytype, t: f32, out: *[7][wide]f32) void {
        var x: [waves]f32 = undefined;
        wavesOf(t, &x);
        var a: [wide]f32 = undefined;
        self.product(pool, 0, &x, &a);
        for (&a) |*v| v.* = soft(v.*);
        self.product(pool, 1, &a, &out[0]);
        for (&a, out[0]) |*v, y| v.* = soft(y);
        self.product(pool, 2, &a, std.mem.bytesAsSlice(f32, std.mem.sliceAsBytes(out[1..])));
    }
    fn soft(x: f32) f32 {
        return x / (1 + @exp(-x));
    }
    /// As the model's own code does it, with the time, a thousand times it,
    /// and the waves themselves rounded to 8 bits of a number (bf16).
    fn wavesOf(t: f32, out: *[waves]f32) void {
        const scaled = brain.r(brain.r(t) * 1000);
        for (0..waves / 2) |i| {
            const x = scaled * @exp(-@as(f32, @log(10000.0)) * @as(f32, @floatFromInt(i)) / (waves / 2));
            out[i] = brain.r(@cos(x));
            out[waves / 2 + i] = brain.r(@sin(x));
        }
    }
    fn product(self: *const Time, pool: anytype, i: usize, x: []const f32, out: []f32) void {
        const Job = struct {
            matrix: *const gen.weights.Tensor,
            bias: *const gen.weights.Tensor,
            x: []const f32,
            out: []f32,
            const some = 128;
            pub fn run(j: *const @This(), part: usize) void {
                for (part * some..@min(j.out.len, (part + 1) * some)) |o| {
                    var b: [1]f32 = undefined;
                    j.bias.read(o, &b);
                    j.out[o] = b[0] + j.matrix.dot(o * j.x.len, j.x);
                }
            }
        };
        const job: Job = .{ .matrix = &self.matrix[i], .bias = &self.bias[i], .x = x, .out = out };
        pool.each((out.len + Job.some - 1) / Job.some, &job);
    }
};

test "music painter: a sound's number and its steps" {
    const t = std.testing;
    try t.expectEqual(@as(u32, 64_000), sounds);
    // By hand: 5 + 8 * 2 + 64 * 7 + 512 * 1 + 2560 * 4 + 12800 * 3 = 49621
    const x = stepsOf(49_621);
    const want = [_]f32{ 5 * 2.0 / 7.0 - 1, 2 * 2.0 / 7.0 - 1, 1, -0.5, 1, 0.5 };
    for (want, x) |a, b| try t.expectApproxEqAbs(a, b, 1e-6);
    // Before the tanh, each step must come back as itself.
    for ([_]u32{ 0, 1, 49_621, 63_999, 12_345 }) |sound| {
        var raw = stepsOf(sound);
        for (&raw, levels) |*v, n| {
            const c = 1 + 1 / @as(f32, @floatFromInt(n - 1));
            v.* = std.math.atanh(v.* / c) * c;
        }
        try t.expectEqual(sound, soundOf(raw));
    }
    // Far outside is the last step.
    try t.expectEqual(@as(u32, 63_999), soundOf(@splat(50)));
    try t.expectEqual(@as(u32, 0), soundOf(@splat(-50)));
}
test "music painter: what a time looks like" {
    var x: [256]f32 = undefined;
    Time.wavesOf(0, &x);
    try std.testing.expect(x[0] == 1 and x[127] == 1 and x[128] == 0 and x[255] == 0);
    // 0.3 is 0.30078125 in bf16, a thousand times it 300.78 -> 300.
    Time.wavesOf(0.3, &x);
    try std.testing.expectApproxEqAbs(@as(f32, @floatCast(@cos(300.0))), x[0], 0.003);
    try std.testing.expectApproxEqAbs(@as(f32, @floatCast(@sin(300.0 * @exp(-@log(10000.0) / 128.0)))), x[129], 0.003);
}
test "music painter: lines and tokens change places" {
    const S = struct {
        var pool: @import("task_pool").Pool = .{};
        var memory: [1 << 20]u8 align(4096) = undefined;
        var x: [6 * wide]f32 = undefined;
        var y: [6 * wide]f32 = undefined;
    };
    var d: gen.device.Device = .onProcessor(&S.pool, &S.memory);
    var s: Sound = undefined;
    try s.open(&d);
    for (&S.x, 0..) |*v, i| v.* = @floatFromInt(i);
    const a = try d.take(S.x.len * 4);
    const b = try d.take(S.x.len * 4);
    try s.send(a, &S.x);
    try turned(&s, a, 2, 3, b);
    try d.get(std.mem.sliceAsBytes(&S.y), b);
    for (0..2) |line| for (0..3) |token| {
        try std.testing.expectEqual(S.x[(line * 3 + token) * wide + 7], S.y[(token * 2 + line) * wide + 7]);
    };
}
