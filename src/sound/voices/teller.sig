//! A text to the numbers that the painter reads, 25 a second, said by a
//! given voice with a given intensity: a language model of 30 layers.
//!
//!   who speaks   one row from the impression (impression.sig)
//!   how          32 rows that a small attention makes of the numbers of the
//!                voice's first six seconds
//!   intensity    one row
//!   the text     letters.sig's numbers, each with a row for its place
//!   the sound    number by number, each with a row for its place
//!
//! With guidance two lines are read side by side, the second one without the
//! text's letters, and the first is moved away from it.
//!
//! The numbers are drawn as t3.py's `inference` draws them. For the second
//! version of the model for 23 languages its makers' program also watched
//! three heads that look at the letter being said: no end before the text's,
//! and none too late (`Course`). For the third version it does not.
//!
//! After Chatterbox's T3 (MIT License, Copyright (c) 2025 Resemble AI:
//! models/t3/t3.py, modules/cond_enc.py, modules/perceiver.py, and
//! inference/alignment_stream_analyzer.py before their change #516). Its layers are
//! Llama's (paper 2302.13971; turns by place as in Llama 3.1's description of
//! "rope_scaling"), the small attention is that of the paper "Perceiver"
//! (2103.03206). Written anew here.
const std = @import("std");
const gen = @import("image_gen");
const cards = @import("../cards.sig");
const network = @import("../network.sig");
const hand = @import("hand.sig");
const kernels = @import("kernels.sig");
const impression = @import("impression.sig");
const letters = @import("letters.sig");
const Hand = hand.Hand;
const Device = hand.Device;
const Sound = cards.Sound;
const Matrix = network.Matrix;
const Tensor = gen.weights.Tensor;
const Pool = @import("task_pool").Pool;
const nn = gen.nn;
const width = gen.device.width;
pub const Error = network.Error;

pub const wide = 1024;
const hidden = 4096;
const layers = 30;
const heads = 16;
const lanes = 64;
const line = heads * lanes;
const epsilon = 1e-5;
/// What the network can say; of these the painter knows the first 6561.
pub const numbers = 8194;
pub const sounds = 6561;
const start = 6561;
pub const stop = 6562;
/// Rows of letters: English alone, or 23 languages.
const few_letters = 704;
const many_letters = 2454;
/// Rows before the text, and numbers of the voice's recording that are read.
pub const before = 1 + queries + 1;
const queries = 32;
pub const max_prompt = 150;
/// Of a piece of text, and of what is said for it: 40 seconds.
pub const max_text = 900;
pub const max_said = 1000;
/// Places a line has in the memory.
const places = before + max_text + 2 + max_said;
const forward_rows = 512;

/// A voice as the teller knows it: all rows before the text but the last.
pub const Voice = struct {
    rows: [(before - 1) * wide]f32 = undefined,
};

pub const Ask = struct {
    intensity: f32 = 0.5,
    guidance: f32 = 0.5,
    temperature: f32 = 0.8,
    /// What was said before is less likely by this factor. Null: as the
    /// makers have it, 1.2, and 2 for the second version of 23 languages.
    again: ?f32 = null,
    /// Less likely ones than this part of the likeliest are never taken.
    least: f32 = 0.05,
    /// Of what is left only the likeliest that have this part of the
    /// likeliness together. 1: all, as the makers have it.
    top: f32 = 1,
    seed: u64 = 0,
};
pub const Watch = struct {
    context: *anyopaque,
    say: *const fn (*anyopaque, done: u64, total: u64) error{Cancelled}!void,
};

/// (layer, head) whose looks follow the text: LLAMA_ALIGNED_HEADS.
const eyes = [_]struct { layer: usize, head: u64 }{ .{ .layer = 12, .head = 15 }, .{ .layer = 13, .head = 11 }, .{ .layer = 9, .head = 2 } };

/// Values of all their looks, at most.
pub const looks_most = eyes.len * max_text;

/// How far in the text the voice is, by where these heads look, and what
/// follows from it: the makers' AlignmentStreamAnalyzer.step.
pub const Course = struct {
    /// Of the text, with the marks around it.
    letters: usize,
    frame: usize = 0,
    /// The letter being said.
    at: usize = 0,
    /// It came to the last ones.
    over: bool = false,
    /// Looks at each of the last three letters since then.
    tail: [3]f32 = @splat(0),
    /// Looks back into the text since then.
    back: f32 = 0,
    number: u16 = numbers,
    same: usize = 0,

    pub const Advice = enum {
        /// The network may end or go on.
        free,
        /// The text is not over.
        on,
        /// It is, or the voice does not get on.
        end,
    };
    /// Before each number but the first, where no end is allowed (nothing but
    /// the first letter can have been looked at): `looks` has the rows of `eyes`, one
    /// behind the other, each a share for a letter. `last` was taken before.
    pub fn next(c: *Course, looks: []const f32, last: u16) Advice {
        const n = c.letters;
        std.debug.assert(looks.len == eyes.len * n);
        c.frame += 1;
        c.same = if (last == c.number) c.same + 1 else 1;
        c.number = last;
        // It can not be further than one letter a number.
        var here: usize = 0;
        var most: f32 = 0;
        var back: f32 = 0;
        var tail: [3]f32 = @splat(0);
        for (0..@min(n, c.frame + 1)) |i| {
            var sum: f32 = 0;
            for (0..eyes.len) |k| sum += looks[k * n + i];
            const x = sum / @as(f32, @floatFromInt(eyes.len));
            if (x > most) {
                most = x;
                here = i;
            }
            if (i + 5 < n) back = @max(back, x);
            if (i + 3 >= n) tail[i + 3 - n] = x;
        }
        // A look far away is a slip, and no step.
        if (here + 4 > c.at and here < c.at + 7) c.at = here;
        if (c.over) {
            c.back += back;
            for (&c.tail, tail) |*x, y| x.* += y;
        }
        c.over = c.over or c.at + 3 >= n;
        // A fifth of a second at the last letters, or as much back in the text.
        if (c.over and (c.back > 5 or @max(c.tail[0], c.tail[1], c.tail[2]) >= 5)) return .end;
        // The same number twice, wherever in the text.
        if (c.same >= 2) return .end;
        if (n > 5 and here + 3 < n) return .on;
        return .free;
    }
};

const Layer = struct {
    first: u64,
    second: u64,
    qkv: Matrix,
    out: Matrix,
    both: Matrix,
    down: Matrix,
};

pub const Teller = struct {
    file: network.File = undefined,
    bytes: []const u8 = &.{},
    /// The second version of the model for 23 languages: with `Course`, and its own `again`.
    /// The files do not differ in shape, so whoever opened one says it.
    second: bool = false,
    // Read on this processor, row by row.
    text: Tensor = .{},
    text_places: Tensor = .{},
    said: Tensor = .{},
    said_places: Tensor = .{},
    intensity: [wide]f32 = undefined,

    layers: [layers]Layer = undefined,
    norm: u64 = 0,
    head: Matrix = .{},
    turns: u64 = 0,
    /// [layer][line][head][place][lane]
    keys: u64 = 0,
    values: u64 = 0,
    /// The last place's rows, before the last norm: [line][wide].
    last: u64 = 0,
    /// What `eyes` looked at last in the first line: [eye][letter], close
    /// together.
    looks: u64 = 0,
    used: u64 = 0,
    /// Letters of the text at work.
    letters: u64 = 0,
    /// The last text came to no end of its own: there was no more room, or
    /// `Course` ended it before its last letters.
    endless: bool = false,
    /// 2 with guidance.
    lines: u64 = 1,
    logits: [2][numbers]f32 = undefined,
    heard: [numbers]bool = undefined,

    /// t3_cfg.safetensors or t3_mtl23ls_v3.safetensors. The bytes stay where
    /// they are while it is used.
    pub fn read(self: *Teller, bytes: []const u8, many: bool) Error!void {
        gen.weights.file_name = if (many) "t3_mtl23ls" else "t3_cfg.safetensors";
        self.bytes = bytes;
        try self.file.open(bytes);
        const f = &self.file;
        self.text = try f.tensor("text_emb.weight", &.{ @as(u64, if (many) many_letters else few_letters), wide });
        self.text_places = try f.tensor("text_pos_emb.emb.weight", &.{ 2050, wide });
        self.said = try f.tensor("speech_emb.weight", &.{ numbers, wide });
        self.said_places = try f.tensor("speech_pos_emb.emb.weight", &.{ 4100, wide });
        (try f.tensor("cond_enc.emotion_adv_fc.weight", &.{ wide, 1 })).read(0, &self.intensity);
    }
    /// Memory for all that stays, and what loading needs beside.
    pub fn need(self: *Teller, pool: *Pool, on_card: bool) Error!u64 {
        var dry: Device = .{ .pool = pool, .base = 4096, .size = 1 << 50 };
        dry.operand = if (on_card) .bf16 else .f32;
        const s: Sound = .{ .d = &dry };
        var l: network.Loader = .{ .s = &s, .file = &self.file, .count = true };
        try self.load(&l);
        return dry.used + 4096;
    }
    /// How many numbers `load` tells of in all.
    pub fn total(self: *const Teller) u64 {
        return self.bytes.len / 4;
    }
    /// How a matrix is stored that an adapter may change: outputs, inputs.
    /// Null: no such matrix.
    pub fn shapeOf(name: []const u8) ?[2]u64 {
        const rest = std.mem.cutPrefix(u8, name, "tfmr.layers.") orelse return null;
        const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return null;
        if ((std.fmt.parseInt(u32, rest[0..dot], 10) catch return null) >= layers) return null;
        const parts = [_]struct { []const u8, u64, u64 }{
            .{ "self_attn.q_proj", line, wide },
            .{ "self_attn.k_proj", line, wide },
            .{ "self_attn.v_proj", line, wide },
            .{ "self_attn.o_proj", wide, line },
            .{ "mlp.gate_proj", hidden, wide },
            .{ "mlp.up_proj", hidden, wide },
            .{ "mlp.down_proj", wide, hidden },
        };
        for (parts) |p| if (std.mem.eql(u8, rest[dot + 1 ..], p[0])) return .{ p[1], p[2] };
        return null;
    }
    /// With adapters (`l.lora`) it needs more only while the matrices come in,
    /// and then the memory of the keys and values, which `need` counts and
    /// which is taken after them, is still free.
    pub fn load(self: *Teller, l: *network.Loader) Error!void {
        const d = l.s.d;
        const was = brain(d);
        defer d.operand = was;
        for (&self.layers, 0..) |*x, i| {
            var buf: gen.weights.Name = .{};
            const own = try buf.of("tfmr.layers.{d}.", .{i});
            var name: gen.weights.Name = .{};
            x.* = .{
                .first = try l.vector(try name.of("{s}input_layernorm.weight", .{own}), &.{wide}),
                .second = try l.vector(try name.of("{s}post_attention_layernorm.weight", .{own}), &.{wide}),
                .qkv = try l.matrix(own, &.{ "self_attn.q_proj", "self_attn.k_proj", "self_attn.v_proj" }, &.{ line, line, line }, wide, false),
                .out = try l.matrix(own, &.{"self_attn.o_proj"}, &.{wide}, line, false),
                .both = try l.matrix(own, &.{ "mlp.gate_proj", "mlp.up_proj" }, &.{ hidden, hidden }, wide, false),
                .down = try l.matrix(own, &.{"mlp.down_proj"}, &.{wide}, hidden, false),
            };
        }
        self.norm = try l.vector("tfmr.norm.weight", &.{wide});
        self.head = try l.matrix("", &.{"speech_head"}, &.{numbers}, wide, false);
        const store = layers * 2 * line * places * width(d.operand);
        self.keys = try d.take(store);
        self.values = try d.take(store);
        self.last = try d.take(2 * wide * 4);
        self.looks = try d.take(looks_most * 4);
        self.turns = try d.take(places * lanes / 2 * 8);
        if (!l.count) try self.turn(d);
    }
    /// The products here are of bf16 on the card, while the painter's are of
    /// f16. Returns what was set before.
    fn brain(d: *Device) gen.device.Type {
        defer if (d.card != null) {
            d.operand = .bf16;
        };
        return d.operand;
    }
    fn turn(self: *const Teller, d: *Device) Error!void {
        var part: [128][lanes / 2][2]f32 = undefined;
        var at: u64 = 0;
        while (at < places) : (at += part.len) {
            const some: usize = @intCast(@min(part.len, places - at));
            for (part[0..some], 0..) |*row, i| for (row, 0..) |*t, k| {
                const angle = @as(f64, @floatFromInt(at + i)) * speed(k);
                t.* = .{ @floatCast(@cos(angle)), @floatCast(@sin(angle)) };
            };
            try d.put(self.turns + at * @sizeOf(@TypeOf(part[0])), std.mem.sliceAsBytes(part[0..some]));
        }
    }

    // ── A voice ─────────────────────────────────────────────────────────

    /// `who`: of impression.sig. `said`: numbers of the recording's first
    /// six seconds.
    pub fn know(self: *const Teller, pool: *Pool, who: *const [impression.values]f32, said: []const u16, out: *Voice) Error!void {
        const f = &self.file;
        const S = struct {
            var read: [max_prompt * wide]f32 align(32) = undefined;
            var asked: [queries * wide]f32 align(32) = undefined;
        };
        std.debug.assert(said.len <= max_prompt);
        const first = out.rows[0..wide];
        (try f.tensor("cond_enc.spkr_enc.bias", &.{wide})).read(0, first);
        const w = try f.tensor("cond_enc.spkr_enc.weight", &.{ wide, impression.values });
        for (first, 0..) |*y, i| {
            var row: [impression.values]f32 = undefined;
            w.read(i * impression.values, &row);
            y.* += impression.dot(&row, who);
        }
        const rows = S.read[0 .. said.len * wide];
        for (said, 0..) |number, i| self.saidRow(number, i, rows[i * wide ..][0..wide]);
        (try f.tensor("cond_enc.perceiver.pre_attention_query", &.{ 1, queries, wide })).read(0, &S.asked);
        const to = out.rows[wide..];
        try self.look(pool, &S.asked, rows, to);
        @memcpy(&S.asked, to);
        try self.look(pool, &S.asked, &S.asked, to);
    }
    /// The small attention: out = x + what each row of x finds in y.
    fn look(self: *const Teller, pool: *Pool, x: []const f32, y: []const f32, out: []f32) Error!void {
        const own = "cond_enc.perceiver.attn.";
        const parts = 4;
        const each = wide / parts;
        const S = struct {
            var normed: [2][max_prompt * wide]f32 align(32) = undefined;
            var q: [queries * wide]f32 align(32) = undefined;
            var k: [max_prompt * wide]f32 align(32) = undefined;
            var v: [max_prompt * wide]f32 align(32) = undefined;
            var mixed: [queries * wide]f32 align(32) = undefined;
        };
        const f = &self.file;
        var gain: [wide]f32 = undefined;
        var shift: [wide]f32 = undefined;
        (try f.tensor(own ++ "norm.weight", &.{wide})).read(0, &gain);
        (try f.tensor(own ++ "norm.bias", &.{wide})).read(0, &shift);
        const n = x.len / wide;
        const m = y.len / wide;
        const a = S.normed[0][0..x.len];
        const b = S.normed[1][0..y.len];
        even(x, &gain, &shift, a);
        even(y, &gain, &shift, b);
        try self.project(pool, own ++ "to_q", a, S.q[0..x.len]);
        try self.project(pool, own ++ "to_k", b, S.k[0..y.len]);
        try self.project(pool, own ++ "to_v", b, S.v[0..y.len]);
        for (0..n) |i| for (0..parts) |p| {
            const to = S.mixed[i * wide + p * each ..][0..each];
            @memset(to, 0);
            if (m == 0) continue;
            var share: [@max(queries, max_prompt)]f32 = undefined;
            var most: f32 = -std.math.inf(f32);
            for (share[0..m], 0..) |*s, j| {
                s.* = impression.dot(S.q[i * wide + p * each ..][0..each], S.k[j * wide + p * each ..][0..each]) / @sqrt(@as(f32, each));
                most = @max(most, s.*);
            }
            var sum: f32 = 0;
            for (share[0..m]) |*s| {
                s.* = @exp(s.* - most);
                sum += s.*;
            }
            for (share[0..m], 0..) |s, j| for (to, S.v[j * wide + p * each ..][0..each]) |*o, z| {
                o.* += s / sum * z;
            };
        };
        try self.project(pool, own ++ "proj_out", S.mixed[0..x.len], out);
        for (out, x) |*o, z| o.* += z;
    }
    fn even(x: []const f32, gain: *const [wide]f32, shift: *const [wide]f32, out: []f32) void {
        var i: usize = 0;
        while (i < x.len) : (i += wide) {
            const row = x[i..][0..wide];
            var sum: f64 = 0;
            for (row) |v| sum += v;
            const mean = sum / wide;
            var off: f64 = 0;
            for (row) |v| off += (v - mean) * (v - mean);
            const by = 1 / @sqrt(off / wide + epsilon);
            for (out[i..][0..wide], row, gain, shift) |*o, v, g, s| o.* = @as(f32, @floatCast((v - mean) * by)) * g + s;
        }
    }
    /// out[row] = bias + w x[row], both sides `wide`.
    fn project(self: *const Teller, pool: *Pool, comptime name: []const u8, x: []const f32, out: []f32) Error!void {
        const Product = struct {
            w: Tensor,
            bias: [wide]f32,
            x: []const f32,
            out: []f32,
            const some = 32;
            pub fn run(p: *const @This(), part: usize) void {
                for (part * some..(part + 1) * some) |i| {
                    var row: [wide]f32 align(32) = undefined;
                    p.w.read(i * wide, &row);
                    for (0..p.x.len / wide) |r| p.out[r * wide + i] = p.bias[i] + impression.dot(p.x[r * wide ..][0..wide], &row);
                }
            }
        };
        var p: Product = .{ .w = try self.file.tensor(name ++ ".weight", &.{ wide, wide }), .bias = undefined, .x = x, .out = out };
        (try self.file.tensor(name ++ ".bias", &.{wide})).read(0, &p.bias);
        pool.each(wide / Product.some, &p);
    }

    // ── A text ──────────────────────────────────────────────────────────

    fn saidRow(self: *const Teller, number: u16, at: usize, out: *[wide]f32) void {
        var more: [wide]f32 = undefined;
        self.said.read(@as(u64, number) * wide, out);
        self.said_places.read(at * wide, &more);
        for (out, more) |*x, y| x.* += y;
    }
    /// All that stands before the first number: [place][line][wide].
    /// `ids`: of letters.sig, with the marks around them.
    pub fn begin(self: *Teller, h: *const Hand, v: *const Voice, intensity: f32, ids: []const u16, guided: bool) Error!void {
        const d = h.d;
        const was = brain(d);
        defer d.operand = was;
        const mark = d.used;
        defer d.used = mark;
        std.debug.assert(ids.len != 0 and ids.len <= max_text);
        self.lines = if (guided) 2 else 1;
        self.used = 0;
        self.letters = ids.len;
        @memset(&self.heard, false);
        self.heard[start] = true;
        const tokens = before + ids.len + 2;
        const x = try d.take(tokens * self.lines * wide * 4);
        for (0..tokens) |i| {
            var both: [2][wide]f32 = undefined;
            const row = &both[0];
            const other = &both[1];
            if (i < before - 1) {
                row.* = v.rows[i * wide ..][0..wide].*;
            } else if (i == before - 1) {
                for (row, self.intensity) |*y, w| y.* = w * intensity;
            } else if (i < before + ids.len) {
                const at = i - before;
                const id = ids[at];
                if (id >= self.text.values / wide) return error.WrongModel;
                self.text.read(@as(u64, id) * wide, row);
                self.text_places.read(at * wide, other);
                for (row, other) |*y, z| y.* += z;
            } else {
                // (its makers' program gives the start twice)
                self.saidRow(start, 0, row);
            }
            if (i < before or i >= before + ids.len) other.* = row.*;
            try h.s.send(x + i * self.lines * wide * 4, std.mem.bytesAsSlice(f32, std.mem.sliceAsBytes(both[0..@intCast(self.lines)])));
        }
        try self.run(h, x, tokens);
        try h.s.copy(x + (tokens - 1) * self.lines * wide * 4, self.last, self.lines * wide);
    }
    /// How well each number would come next, in `logits[0]`.
    pub fn ask(self: *Teller, h: *const Hand, guidance: f32) Error!void {
        const d = h.d;
        const was = brain(d);
        defer d.operand = was;
        const mark = d.used;
        defer d.used = mark;
        const x = try d.take(self.lines * wide * width(d.operand));
        const y = try d.take(self.lines * numbers * 4);
        try nn.normed(d, self.last, self.lines, wide, epsilon, self.norm, 0, x);
        try self.head.apply(&h.s, x, self.lines, y);
        try d.get(std.mem.sliceAsBytes(self.logits[0..@intCast(self.lines)]), y);
        if (self.lines == 2) for (&self.logits[0], self.logits[1]) |*a, b| {
            a.* += guidance * (a.* - b);
        };
    }
    /// The number that was taken; `at` counts them from 0.
    pub fn follow(self: *Teller, h: *const Hand, number: u16, at: usize) Error!void {
        const d = h.d;
        const was = brain(d);
        defer d.operand = was;
        self.heard[number] = true;
        var both: [2][wide]f32 = undefined;
        self.saidRow(number, at + 1, &both[0]);
        both[1] = both[0];
        try h.s.send(self.last, std.mem.bytesAsSlice(f32, std.mem.sliceAsBytes(both[0..@intCast(self.lines)])));
        try self.run(h, self.last, 1);
    }

    /// After `follow`, for the second version: what the eyes looked at.
    pub fn looked(self: *const Teller, h: *const Hand, out: *[looks_most]f32) Error![]f32 {
        std.debug.assert(self.second);
        const all = out[0..@intCast(eyes.len * self.letters)];
        try h.d.get(std.mem.sliceAsBytes(all), self.looks);
        return all;
    }

    /// Says the text. Returns its numbers; `endless` if no end was found.
    pub fn say(self: *Teller, h: *const Hand, v: *const Voice, ids: []const u16, a: *const Ask, watch: ?Watch, out: []u16) Error![]u16 {
        var random = std.Random.DefaultPrng.init(std.hash.Wyhash.hash(a.seed, "teller"));
        const r = random.random();
        const most: usize = @min(out.len, max_said);
        // About two numbers for a letter: only for the bar.
        const about: usize = @min(most, @max(25, 2 * ids.len));
        const again = a.again orelse @as(f32, if (self.second) 2 else 1.2);
        self.endless = true;
        try self.begin(h, v, a.intensity, ids, a.guidance != 0);
        var course: Course = .{ .letters = ids.len };
        var n: usize = 0;
        var last: u16 = start;
        for (0..most) |i| {
            try self.ask(h, a.guidance);
            if (self.second) {
                var room: [looks_most]f32 = undefined;
                const advice: Course.Advice = if (i != 0) course.next(try self.looked(h, &room), last) else if (ids.len > 5) .on else .free;
                switch (advice) {
                    .free => {},
                    .on => self.logits[0][stop] = -std.math.inf(f32),
                    .end => {
                        self.endless = !course.over;
                        return out[0..n];
                    },
                }
            }
            const number = pick(&self.logits[0], &self.heard, a, again, r);
            if (number == stop) {
                self.endless = false;
                return out[0..n];
            }
            last = number;
            // One that is no sound is heard as any other; only the painter,
            // which does not know it, does not get it.
            if (number < sounds) {
                out[n] = number;
                n += 1;
            }
            if (watch) |w| try w.say(w.context, @min(i + 1, about), about);
            try h.d.breathe();
            if (i + 1 < most) try self.follow(h, number, i);
        }
        return out[0..n];
    }

    // ── The layers ──────────────────────────────────────────────────────

    /// x[token][line][wide], f32, in place; behind the `used` places before.
    /// Many tokens only into an empty memory.
    fn run(self: *Teller, h: *const Hand, x: u64, tokens: u64) Error!void {
        const s = &h.s;
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        if (self.used + tokens > places) return error.OutOfMemory;
        std.debug.assert(tokens == 1 or self.used == 0);
        const lines = self.lines;
        const rows = tokens * lines;
        const all = heads * lines;
        const kind = width(d.operand);
        const step = tokens == 1;
        const seen = self.used + tokens;
        // Heads of 128 lanes, half of them empty, where many tokens look.
        const room = rows * heads * @as(u64, if (step) lanes else kernels.wide);
        const n = try d.take(rows * wide * kind);
        const y = try d.take(rows * 3 * line * 4);
        const q = try d.take(room * kind);
        const k = if (step) 0 else try d.take(room * kind);
        const v = if (step) 0 else try d.take(room * kind);
        const mixed = try d.take(room * 4);
        const scores = if (step) try d.take(all * seen * 4) else 0;
        const inner: u64 = @min(rows, forward_rows);
        const both = try d.take(inner * 2 * hidden * 4);
        const gated = try d.take(inner * hidden * kind);
        const each = 2 * line * places * kind;
        const own = self.turns + self.used * lanes / 2 * 8;
        for (&self.layers, 0..) |*layer, i| {
            const keys = self.keys + i * each;
            const values = self.values + i * each;
            try nn.normed(d, x, rows, wide, epsilon, layer.first, 0, n);
            try layer.qkv.apply(s, n, rows, y);
            try sort(h, y, own, tokens, lines, line, keys, places, self.used);
            try sort(h, y, 0, tokens, lines, 2 * line, values, places, self.used);
            if (step) {
                try sort(h, y, own, 1, lines, 0, q, 1, 0);
                try s.run(.scores, all * seen, .{ .p = .{ q, keys, scores, 0, 0, 0 }, .n = .{ @intCast(seen), lanes, 1, places, nn.number(d.operand), 0, 0, 0, 0, 0 }, .f = .{ 1 / @sqrt(@as(f32, lanes)), 0 } });
                try s.run(.shares, all, .{ .p = .{ scores, 0, 0, 0, 0, 0 }, .n = .{ @intCast(seen), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
                if (self.second) for (eyes, 0..) |eye, seat| if (eye.layer == i) {
                    try s.copy(scores + (eye.head * seen + before) * 4, self.looks + seat * self.letters * 4, self.letters);
                };
                try s.run(.mixed, all * lanes, .{ .p = .{ scores, values, mixed, 0, 0, 0 }, .n = .{ @intCast(seen), lanes, 1, places, nn.number(d.operand), 0, 0, 0, 0, 0 } });
                try s.narrow(mixed, q, rows * line);
            } else {
                // The attention divides by the root of its lanes, which are
                // twice as many here.
                try split(h, y, own, tokens, lines, 0, q, @sqrt(2.0));
                try split(h, y, own, tokens, lines, line, k, 1);
                try split(h, y, 0, tokens, lines, 2 * line, v, 1);
                try (nn.Attention{ .q = q, .k = k, .v = v, .heads = all, .lanes = kernels.wide, .queries = tokens, .keys = tokens, .causal = true, .room = 64 << 20 }).run(d, mixed);
                // (the queries are done with)
                try h.run(.gather, rows * line, .{ .p = .{ mixed, q, 0, 0, 0, 0 }, .n = .{ lanes, heads, nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0 } });
            }
            try layer.out.apply(s, q, rows, y);
            try s.add(x, y, rows * wide);
            try nn.normed(d, x, rows, wide, epsilon, layer.second, 0, n);
            var row: u64 = 0;
            while (row < rows) : (row += inner) {
                const some = @min(inner, rows - row);
                try layer.both.apply(s, n + row * wide * kind, some, both);
                try s.run(.gate, some * hidden, .{ .p = .{ both, gated, 0, 0, 0, 0 }, .n = .{ hidden, nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
                try layer.down.apply(s, gated, some, y + row * wide * 4);
            }
            try s.add(x, y, rows * wide);
            if (rows > 64) try d.breathe();
        }
        self.used = seen;
    }
    /// Heads of 64 lanes behind the ones there: [line][head][place][lane].
    fn sort(h: *const Hand, y: u64, turns: u64, tokens: u64, lines: u64, first: u64, out: u64, room: u64, from: u64) Error!void {
        return h.s.run(.sorted, heads * lines * tokens * lanes, .{
            .p = .{ y, turns, out, 0, 0, 0 },
            .n = .{ lanes, @intCast(heads * lines), @intCast(first), 3 * line, @intCast(tokens), nn.number(h.d.operand), @intCast(room), @intCast(from), heads, 0 },
        });
    }
    /// And made 128 wide with zeros.
    fn split(h: *const Hand, y: u64, turns: u64, tokens: u64, lines: u64, first: u64, out: u64, by: f32) Error!void {
        const values = heads * tokens * kernels.wide;
        for (0..@intCast(lines)) |i| try h.run(.part, values, .{
            .p = .{ y + i * 3 * line * 4, turns, out + i * values * width(h.d.operand), 0, 0, 0 },
            .n = .{ lanes, heads, @intCast(tokens), nn.number(h.d.operand), @intCast(first), @intCast(lines * 3 * line), 0, 0, 0, 0 },
            .f = .{ by, 0 },
        });
    }
};

/// Turns of a pair of lanes from one place to the next. Llama 3.1 slows down
/// the slow ones: eight times beyond 8192 places a turn, not at all below
/// 2048, and in between something of both.
fn speed(pair: usize) f64 {
    const plain = std.math.pow(f64, 500_000, -@as(f64, @floatFromInt(2 * pair)) / lanes);
    const long = 2 * std.math.pi / plain;
    if (long < 8192.0 / 4.0) return plain;
    if (long > 8192.0) return plain / 8;
    const part = (8192 / long - 1) / (4 - 1);
    return (1 - part) * plain / 8 + part * plain;
}

/// One of the numbers at random: what was heard is less likely, then the
/// temperature, then the least part of the likeliest, then the likeliest that
/// are enough together (`top`).
fn pick(logits: *[numbers]f32, heard: *const [numbers]bool, a: *const Ask, again: f32, r: std.Random) u16 {
    var most = -std.math.inf(f32);
    var best: u16 = stop;
    for (logits, heard, 0..) |*x, was, i| {
        if (was) x.* = if (x.* > 0) x.* / again else x.* * again;
        if (x.* > most) {
            most = x.*;
            best = @intCast(i);
        }
    }
    if (a.temperature < 0.01) return best;
    var sum: f64 = 0;
    for (logits) |*x| {
        const y = @exp((x.* - most) / a.temperature);
        x.* = if (y >= a.least) y else 0;
        sum += x.*;
    }
    if (a.top < 1) {
        var sorted: [numbers]f32 = logits.*;
        std.sort.pdq(f32, &sorted, {}, std.sort.desc(f32));
        const enough = sum * a.top;
        var have: f64 = 0;
        const limit = for (sorted) |x| {
            have += x;
            if (have >= enough) break x;
        } else 0;
        sum = 0;
        for (logits) |*x| {
            if (x.* < limit) x.* = 0;
            sum += x.*;
        }
    }
    var left = r.float(f64) * sum;
    for (logits, 0..) |x, i| {
        if (x == 0) continue;
        left -= x;
        if (left <= 0) return @intCast(i);
    }
    return best;
}

test "voices: the teller's turns and choices" {
    const t = std.testing;
    // By the formula: the first pair as it is, the last one eight times slower.
    try t.expectApproxEqAbs(@as(f64, 1), speed(0), 1e-12);
    try t.expectApproxEqRel(@as(f64, 3.0140e-6 / 8.0), speed(31), 1e-3);
    // 500000^(-15/32) is 2.1311e-3: 2948 places a turn, in between.
    const plain = std.math.pow(f64, 500_000, -15.0 / 32.0);
    try t.expect(speed(15) < plain and speed(15) > plain / 8);
    var random = std.Random.DefaultPrng.init(3);
    var x: [numbers]f32 = undefined;
    var heard: [numbers]bool = @splat(false);
    var a: Ask = .{ .temperature = 1, .least = 0.2 };
    var counts: [3]usize = @splat(0);
    for (0..4000) |_| {
        @memset(&x, -20);
        x[7] = 2;
        x[9] = 2 - @log(3.0);
        // Ten times less likely than the first.
        x[11] = 2 - @log(10.0);
        switch (pick(&x, &heard, &a, 2, random.random())) {
            7 => counts[0] += 1,
            9 => counts[1] += 1,
            else => counts[2] += 1,
        }
    }
    try t.expectEqual(@as(usize, 0), counts[2]);
    // One of four, give or take five deviations.
    try t.expect(counts[1] > 1000 - 137 and counts[1] < 1000 + 137);
    // The first alone has two thirds of what is left.
    a = .{ .temperature = 1, .least = 0, .top = 0.6 };
    for (0..50) |_| {
        @memset(&x, -20);
        x[7] = 2;
        x[9] = 2 - @log(3.0);
        x[11] = 2 - @log(10.0);
        try t.expectEqual(@as(u16, 7), pick(&x, &heard, &a, 2, random.random()));
    }
    a.temperature = 0;
    heard[7] = true;
    @memset(&x, -20);
    x[7] = 2;
    x[9] = 1.5;
    try t.expectEqual(@as(u16, 9), pick(&x, &heard, &a, 2, random.random()));
}

test "voices: the way through a text" {
    const t = std.testing;
    const S = struct {
        /// All three look at one letter.
        fn at(place: usize, out: *[30]f32) []const f32 {
            @memset(out, 0);
            for (0..3) |k| out[k * 10 + place] = 1;
            return out;
        }
    };
    var x: [30]f32 = undefined;
    // Letter by letter to the end, then a fifth of a second there.
    var c: Course = .{ .letters = 10, .frame = 5 };
    for (1..7) |i| {
        try t.expectEqual(Course.Advice.on, c.next(S.at(i, &x), @intCast(i)));
        try t.expectEqual(i, c.at);
    }
    try t.expectEqual(Course.Advice.free, c.next(S.at(8, &x), 7));
    try t.expect(c.over);
    for (8..12) |i| try t.expectEqual(Course.Advice.free, c.next(S.at(9, &x), @intCast(i)));
    try t.expectEqual(Course.Advice.end, c.next(S.at(9, &x), 12));
    // Not further than its numbers, and no step from a slip far away.
    c = .{ .letters = 10 };
    _ = c.next(S.at(9, &x), 1);
    try t.expect(c.at == 0 and !c.over);
    for (2..12) |i| _ = c.next(S.at(1, &x), @intCast(i));
    try t.expectEqual(@as(usize, 1), c.at);
    try t.expectEqual(Course.Advice.free, c.next(S.at(9, &x), 12));
    try t.expect(c.at == 1 and !c.over);
    // Over, and then again from the beginning.
    c = .{ .letters = 10, .frame = 30, .at = 8, .over = true };
    for (0..5) |i| try t.expect(c.next(S.at(1, &x), @intCast(i)) == .on);
    try t.expectEqual(Course.Advice.end, c.next(S.at(1, &x), 5));
    // One number twice.
    c = .{ .letters = 10 };
    try t.expect(c.next(S.at(1, &x), 5) == .on);
    try t.expect(c.next(S.at(1, &x), 6) == .on);
    try t.expectEqual(Course.Advice.end, c.next(S.at(1, &x), 6));
    try t.expect(!c.over);
}
