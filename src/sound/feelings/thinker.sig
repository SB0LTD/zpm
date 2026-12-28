//! The network of ZONOS3-Mini that turns words and a voice into codes of
//! sound, 15 rows a second, on the processor straight from its file.
//!
//! Eleven layers of 1024 numbers. Nine of them keep what was heard in a square
//! of fixed size that each row changes a little (a gated delta network); two
//! (3 and 7) look back at every row before. Behind each stands a feed-forward
//! part, from the second layer on two of 64 small ones, chosen by the row.
//! Nothing is added up along the way: each part reads a mixture of all that
//! was made before it, by weights that a learned question finds.
//!
//! Written anew after src/zonos3/reference/lm.py of
//! https://github.com/Zyphra/ZONOS3-Mini (MIT License, Copyright (c) 2026
//! Zyphra, Inc.); names as in Zyphra/ZONOS3-Mini's model.safetensors
//! (Apache-2.0).
const std = @import("std");
const gen = @import("image_gen");
const numbers = @import("numbers.sig");
const Pool = @import("task_pool").Pool;
const Brain = numbers.Brain;
const weights = gen.weights;

pub const wide = 1024;
pub const layers = 11;
/// Codes of a row, and what each can be: 0..4096, then two marks.
pub const books = 10;
pub const codes = 4096;
pub const over = 4096;
pub const nothing = 4097;
pub const book = 4098;
/// Numbers that tell voices apart.
pub const likeness = 192;

// Rows of the table for words that are no words.
pub const no_word = 8196;
const table_rows = 8251;
/// Loudness, how high the sound reaches, and how fast is spoken, all three
/// left open.
pub const open_loudness = 8208;
pub const open_reach = 8219;
pub const first_pace = 8220;
pub const open_pace = 8250;

/// A sentence with its voice, and what is said of it.
pub const max_rows = 1600;

const heads = 16;
const key_heads = 4;
const lanes = 32;
const key_line = key_heads * lanes;
const squares = 4;
const side = 128;
const inner = squares * side;
const taps = 4;
const experts = 64;
const narrow = 256;
const expert_wide = 1536;
const first_wide = 2048;
const epsilon = 1e-5;
/// Of a head's lanes, two by two.
const theta = 10_000.0;
const sources = 2 * layers + 1;

const looks_back = [layers]bool{ false, false, false, true, false, false, false, true, false, false, false };

pub const File = weights.SafetensorsOf(1536);

const Delta = struct {
    in: Brain,
    gate: Brain,
    decay: Brain,
    change: Brain,
    conv: []const u16,
    keep: []const u16,
    shift: []const u16,
    gain: []const u16,
    out: Brain,
};
const Look = struct { q: Brain, k: Brain, v: Brain, gate: Brain, out: Brain, sharp: []const u16 };
const Forward = struct {
    // The first layer's.
    gate: Brain = .{},
    up: Brain = .{},
    down: Brain = .{},
    // The others'.
    many_up: []const u16 = &.{},
    many_down: []const u16 = &.{},
    into: Brain = .{},
    back: Brain = .{},
    choose: Brain = .{},
    choose_gain: []const u16 = &.{},
    even: []const f32 = &.{},
};
const Layer = struct {
    gain: []const u16,
    forward_gain: []const u16,
    delta: Delta = undefined,
    look: Look = undefined,
    forward: Forward = .{},
};

const Binder = struct {
    file: *const File,
    room: weights.Name = .{},

    fn matrix(b: *Binder, layer: ?usize, comptime name: []const u8, outputs: usize, inputs: usize) weights.Error!Brain {
        return Brain.of(try b.file.tensor(try b.named(layer, name), &.{ outputs, inputs }), outputs, inputs);
    }
    fn line(b: *Binder, layer: ?usize, comptime name: []const u8, shape: []const u64) weights.Error![]const u16 {
        const t = try b.file.tensor(try b.named(layer, name), shape);
        const n: usize = @intCast(t.values);
        return (try Brain.of(t, 1, n)).w[0..n];
    }
    fn named(b: *Binder, layer: ?usize, comptime name: []const u8) weights.Error![]const u8 {
        return if (layer) |i| b.room.of("model.layers.{d}." ++ name, .{i}) else b.room.of(name, .{});
    }
};

/// What it was taught; the file stays where it is.
pub const Taught = struct {
    words: Brain,
    sounds: Brain,
    voice: Brain,
    voice_shift: []const u16,
    questions: Brain,
    gain: []const u16,
    head: Brain,
    layer: [layers]Layer,

    pub fn open(self: *Taught, file: *const File) weights.Error!void {
        var b: Binder = .{ .file = file };
        self.words = try b.matrix(null, "model.embed_tokens.weight", table_rows, wide);
        self.sounds = try b.matrix(null, "model.embed_audio_tokens.embed_audio_tokens.weight", books * book, wide);
        self.voice = try b.matrix(null, "model.speaker_proj.weight", wide, likeness);
        self.voice_shift = try b.line(null, "model.speaker_proj.bias", &.{wide});
        self.questions = try b.matrix(null, "model.depth_queries", sources, wide);
        self.gain = try b.line(null, "model.norm.weight", &.{wide});
        self.head = try b.matrix(null, "lm_head.weight", books * book, wide);
        for (&self.layer, looks_back, 0..) |*l, back, i| {
            l.* = .{
                .gain = try b.line(i, "input_layernorm.weight", &.{wide}),
                .forward_gain = try b.line(i, "post_attention_layernorm.weight", &.{wide}),
            };
            if (back) {
                l.look = .{
                    .q = try b.matrix(i, "self_attn.q_proj.weight", heads * lanes, wide),
                    .k = try b.matrix(i, "self_attn.k_proj.weight", key_line, wide),
                    .v = try b.matrix(i, "self_attn.v_proj.weight", key_line, wide),
                    .gate = try b.matrix(i, "self_attn.g_proj.weight", heads, wide),
                    .out = try b.matrix(i, "self_attn.o_proj.weight", wide, heads * lanes),
                    .sharp = try b.line(i, "self_attn.temperature", &.{heads}),
                };
            } else l.delta = .{
                .in = try b.matrix(i, "linear_attn.in_proj_qkv.weight", 3 * inner, wide),
                .gate = try b.matrix(i, "linear_attn.in_proj_z.weight", inner, wide),
                .decay = try b.matrix(i, "linear_attn.in_proj_a.weight", squares, wide),
                .change = try b.matrix(i, "linear_attn.in_proj_b.weight", squares, wide),
                .conv = try b.line(i, "linear_attn.conv1d.weight", &.{ 3 * inner, 1, taps }),
                .keep = try b.line(i, "linear_attn.A_log", &.{squares}),
                .shift = try b.line(i, "linear_attn.dt_bias", &.{squares}),
                .gain = try b.line(i, "linear_attn.norm.weight", &.{side}),
                .out = try b.matrix(i, "linear_attn.out_proj.weight", wide, inner),
            };
            l.forward = if (i == 0) .{
                .gate = try b.matrix(i, "mlp.gate_proj.weight", first_wide, wide),
                .up = try b.matrix(i, "mlp.up_proj.weight", first_wide, wide),
                .down = try b.matrix(i, "mlp.down_proj.weight", wide, first_wide),
            } else .{
                .many_up = try b.line(i, "mlp.experts.gate_up_proj", &.{ experts, 2 * expert_wide, narrow }),
                .many_down = try b.line(i, "mlp.experts.down_proj", &.{ experts, narrow, expert_wide }),
                .into = try b.matrix(i, "mlp.fc1_latent_proj.weight", narrow, wide),
                .back = try b.matrix(i, "mlp.fc2_latent_proj.weight", wide, narrow),
                .choose = try b.matrix(i, "mlp.gate.weight", experts, wide),
                .choose_gain = try b.line(i, "mlp.gate.norm.weight", &.{wide}),
                .even = try numbers.plain(try file.tensor(try b.named(i, "mlp.gate.balancing_biases"), &.{experts})),
            };
        }
    }
};

/// What it keeps of the rows so far, and its room to work: about 9 MB, keep
/// it static.
pub const Thinker = struct {
    taught: Taught,
    pool: *Pool,
    /// Rows read.
    at: usize,
    squares: [layers][squares][side * side]f32,
    before: [layers][taps - 1][3 * inner]f32,
    keys: [layers][key_heads][]f32,
    values: [layers][key_heads][]f32,
    kept: [2][2][key_heads][max_rows * lanes]f32,
    made: [sources][wide]f32,
    evened: [sources][wide]f32,
    mixed: [wide]f32,
    row: [wide]f32,
    long: [3 * inner]f32,
    longer: [2 * expert_wide]f32,
    scores: [max_rows]f32,

    pub fn open(self: *Thinker, file: *const File, pool: *Pool) weights.Error!void {
        self.pool = pool;
        try self.taught.open(file);
        var n: usize = 0;
        for (looks_back, 0..) |back, i| if (back) {
            for (0..key_heads) |h| {
                self.keys[i][h] = &self.kept[n][0][h];
                self.values[i][h] = &self.kept[n][1][h];
            }
            n += 1;
        };
        self.clear();
    }
    /// Another sentence begins.
    pub fn clear(self: *Thinker) void {
        self.at = 0;
        for (&self.squares) |*l| for (l) |*s| @memset(s, 0);
        for (&self.before) |*l| for (l) |*s| @memset(s, 0);
    }

    /// A row that is told by its place in the table for words, with no sound.
    pub fn told(self: *Thinker, word: u32) void {
        const empty: [books]u16 = @splat(nothing);
        self.read(word, &empty);
    }
    /// The row of a condition: nothing but its own line of the table.
    pub fn condition(self: *Thinker, line: u32) void {
        @memset(&self.row, 0);
        numbers.addBrain(&self.row, self.taught.words.row(line));
        self.think();
    }
    pub fn voice(self: *Thinker, who: *const [likeness]f32) void {
        numbers.product(self.pool, &self.taught.voice, who, &self.row);
        numbers.addBrain(&self.row, self.taught.voice_shift);
        self.think();
    }
    pub fn read(self: *Thinker, word: u32, sound: *const [books]u16) void {
        @memset(&self.row, 0);
        for (sound, 0..) |code, b| numbers.addBrain(&self.row, self.taught.sounds.row(b * book + code));
        numbers.addBrain(&self.row, self.taught.words.row(word));
        self.think();
    }

    /// The rows that were read lead to `made`; `row` is used up.
    fn think(self: *Thinker) void {
        std.debug.assert(self.at < max_rows);
        const t = &self.taught;
        numbers.evened(&self.row, &.{}, epsilon, &self.made[0]);
        var n: usize = 1;
        for (&t.layer, 0..) |*l, i| {
            self.gather(n, l.gain);
            if (looks_back[i]) self.lookBack(i, &l.look, &self.made[n]) else self.change(i, &l.delta, &self.made[n]);
            n += 1;
            self.gather(n, l.forward_gain);
            if (i == 0) self.first(&l.forward, &self.made[n]) else self.choose(&l.forward, &self.made[n]);
            n += 1;
        }
        self.at += 1;
    }
    /// A mixture of the first n parts, as the question before the next one
    /// wants it, brought to one size, into `mixed`.
    fn gather(self: *Thinker, n: usize, gain: []const u16) void {
        const question = self.taught.questions.row(n - 1);
        // (a part's own size does not count for how well it answers)
        numbers.evened(&self.made[n - 1], &.{}, epsilon, &self.evened[n - 1]);
        var share: [sources]f32 = undefined;
        for (share[0..n], self.evened[0..n]) |*s, *x| s.* = numbers.dotBrain(question, x);
        numbers.softmax(share[0..n]);
        @memset(&self.row, 0);
        for (share[0..n], self.made[0..n]) |s, *x| numbers.addTimes(&self.row, s, x);
        numbers.evened(&self.row, gain, epsilon, &self.mixed);
    }

    fn change(self: *Thinker, layer: usize, d: *const Delta, out: *[wide]f32) void {
        const x: []const f32 = &self.mixed;
        const long = &self.long;
        numbers.product(self.pool, &d.in, x, long);
        // Each number with its own three of the rows before.
        const before = &self.before[layer];
        for (0..3 * inner) |c| {
            const w = d.conv[c * taps ..][0..taps];
            const now = long[c];
            const sum = numbers.one(w[0]) * before[0][c] + numbers.one(w[1]) * before[1][c] + numbers.one(w[2]) * before[2][c] + numbers.one(w[3]) * now;
            before[0][c] = before[1][c];
            before[1][c] = before[2][c];
            before[2][c] = now;
            long[c] = numbers.silu(sum);
        }
        var gate: [inner]f32 = undefined;
        numbers.product(self.pool, &d.gate, x, &gate);
        var heard: [inner]f32 = undefined;
        for (0..squares) |h| {
            const q = long[h * side ..][0..side];
            const k = long[inner + h * side ..][0..side];
            const v = long[2 * inner + h * side ..][0..side];
            unit(q);
            unit(k);
            const slow = numbers.dotBrain(d.decay.row(h), x) + numbers.one(d.shift[h]);
            // softplus
            const soft = if (slow > 30) slow else @log(1 + @exp(slow));
            const stay = @exp(-@exp(numbers.one(d.keep[h])) * soft);
            const much = numbers.sigmoid(numbers.dotBrain(d.change.row(h), x));
            var said: [side]f32 = undefined;
            for (0..side) |r| {
                const line = self.squares[layer][h][r * side ..][0..side];
                for (line) |*s| s.* *= stay;
                numbers.addTimes(line, much * (v[r] - numbers.dot(line, k)), k);
                said[r] = numbers.dot(line, q) * (1 / @sqrt(@as(f32, side)));
            }
            const to = heard[h * side ..][0..side];
            numbers.evened(&said, d.gain, 1e-5, to);
            for (to, gate[h * side ..][0..side]) |*y, g| y.* *= numbers.silu(g);
        }
        numbers.product(self.pool, &d.out, &heard, out);
    }
    fn unit(x: []f32) void {
        const by = 1 / @sqrt(numbers.dot(x, x) + 1e-6);
        for (x) |*v| v.* *= by;
    }

    fn lookBack(self: *Thinker, layer: usize, l: *const Look, out: *[wide]f32) void {
        const x: []const f32 = &self.mixed;
        var q: [heads * lanes]f32 = undefined;
        var k: [key_line]f32 = undefined;
        var v: [key_line]f32 = undefined;
        numbers.product(self.pool, &l.q, x, &q);
        numbers.product(self.pool, &l.k, x, &k);
        numbers.product(self.pool, &l.v, x, &v);
        var turn: [lanes / 2][2]f32 = undefined;
        for (&turn, 0..) |*t, i| {
            const angle = @as(f64, @floatFromInt(self.at)) * std.math.pow(f64, theta, -@as(f64, @floatFromInt(2 * i)) / lanes);
            t.* = .{ @floatCast(@cos(angle)), @floatCast(@sin(angle)) };
        }
        for (0..key_heads) |h| {
            var even: [lanes]f32 = undefined;
            numbers.evened(k[h * lanes ..][0..lanes], &.{}, 1e-6, &even);
            turned(&even, &turn);
            @memcpy(self.keys[layer][h][self.at * lanes ..][0..lanes], &even);
            @memcpy(self.values[layer][h][self.at * lanes ..][0..lanes], v[h * lanes ..][0..lanes]);
        }
        const n = self.at + 1;
        var heard: [heads * lanes]f32 = undefined;
        for (0..heads) |h| {
            var ask: [lanes]f32 = undefined;
            numbers.evened(q[h * lanes ..][0..lanes], &.{}, 1e-6, &ask);
            const sharp = @abs(numbers.one(l.sharp[h])) / @sqrt(@as(f32, lanes));
            turned(&ask, &turn);
            const keys = self.keys[layer][h / (heads / key_heads)];
            const values = self.values[layer][h / (heads / key_heads)];
            const share = self.scores[0..n];
            for (share, 0..) |*s, i| s.* = sharp * numbers.dot(&ask, keys[i * lanes ..][0..lanes]);
            numbers.softmax(share);
            const to = heard[h * lanes ..][0..lanes];
            @memset(to, 0);
            for (share, 0..) |s, i| numbers.addTimes(to, s, values[i * lanes ..][0..lanes]);
            const gate = numbers.sigmoid(numbers.dotBrain(l.gate.row(h), x));
            for (to) |*y| y.* *= gate;
        }
        numbers.product(self.pool, &l.out, &heard, out);
    }

    fn first(self: *Thinker, f: *const Forward, out: *[wide]f32) void {
        var gate: [first_wide]f32 = undefined;
        var up: [first_wide]f32 = undefined;
        numbers.product(self.pool, &f.gate, &self.mixed, &gate);
        numbers.product(self.pool, &f.up, &self.mixed, &up);
        for (&up, gate) |*u, g| u.* *= numbers.silu(g);
        numbers.product(self.pool, &f.down, &up, out);
    }
    fn choose(self: *Thinker, f: *const Forward, out: *[wide]f32) void {
        numbers.evened(&self.mixed, f.choose_gain, epsilon, &self.row);
        var fits: [experts]f32 = undefined;
        numbers.product(self.pool, &f.choose, &self.row, &fits);
        // How often each is taken was kept even; how much it counts was not.
        const two = best(&fits, f.even);
        var share = [2]f32{ fits[two[0]], fits[two[1]] };
        numbers.softmax(&share);
        var small: [narrow]f32 = undefined;
        numbers.product(self.pool, &f.into, &self.mixed, &small);
        var sum: [narrow]f32 = @splat(0);
        for (two, share) |e, s| {
            const up: Brain = .{ .w = f.many_up[e * 2 * expert_wide * narrow ..].ptr, .outputs = 2 * expert_wide, .inputs = narrow };
            const down: Brain = .{ .w = f.many_down[e * narrow * expert_wide ..].ptr, .outputs = narrow, .inputs = expert_wide };
            numbers.product(self.pool, &up, &small, &self.longer);
            const gate = self.longer[0..expert_wide];
            for (gate, self.longer[expert_wide..]) |*g, u| g.* = numbers.silu(g.*) * u;
            var part: [narrow]f32 = undefined;
            numbers.product(self.pool, &down, gate, &part);
            numbers.addTimes(&sum, s, &part);
        }
        numbers.product(self.pool, &f.back, &sum, out);
    }
    fn best(fits: *const [experts]f32, even: []const f32) [2]usize {
        var two = [2]usize{ 0, 1 };
        if (fits[1] - even[1] > fits[0] - even[0]) two = .{ 1, 0 };
        for (2..experts) |i| {
            const x = fits[i] - even[i];
            if (x > fits[two[0]] - even[two[0]]) {
                // (one after the other: a list that is written from itself is written in place)
                two[1] = two[0];
                two[0] = i;
            } else if (x > fits[two[1]] - even[two[1]]) two[1] = i;
        }
        return two;
    }

    /// How well each code fits next, for each book, after the last row.
    pub fn next(self: *Thinker, out: *[books * book]f32) void {
        self.gather(sources, self.taught.gain);
        numbers.product(self.pool, &self.taught.head, &self.mixed, out);
        for (out) |*x| x.* = 15 * std.math.tanh(x.* / 15);
    }
};

/// Lanes two by two, by the angles of a place.
fn turned(x: *[lanes]f32, turn: *const [lanes / 2][2]f32) void {
    for (turn, 0..) |t, i| {
        const a = x[2 * i];
        const b = x[2 * i + 1];
        x[2 * i] = a * t[0] - b * t[1];
        x[2 * i + 1] = a * t[1] + b * t[0];
    }
}

test "feelings thinker: the two that fit best, less what evens them out" {
    var fits: [experts]f32 = @splat(0);
    var even: [experts]f32 = @splat(0);
    fits[5] = 3;
    fits[9] = 4;
    fits[40] = 9;
    even[40] = 5.5;
    try std.testing.expectEqual([2]usize{ 9, 40 }, Thinker.best(&fits, &even));
    even[9] = 2;
    try std.testing.expectEqual([2]usize{ 40, 5 }, Thinker.best(&fits, &even));
}
test "feelings thinker: turning keeps the length" {
    var x: [lanes]f32 = @splat(1);
    var turn: [lanes / 2][2]f32 = @splat(.{ 0, 1 });
    turn[0] = .{ 1, 0 };
    turned(&x, &turn);
    try std.testing.expectEqual([4]f32{ 1, 1, -1, 1 }, x[0..4].*);
}
