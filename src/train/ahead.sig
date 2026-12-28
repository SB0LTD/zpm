//! Heads that guess the next words of a large model from what that model has
//! worked out already, there and back. Three kinds with public descriptions:
//!
//! `eagle3` (arXiv 2503.01840; SafeAILab/EAGLE, Apache-2.0): what three
//! layers of the large model made goes through `fc` into one layer more, whose
//! attention reads the next word beside it. Its own output goes back in for
//! the word after that. It has a last matrix of its own, over the words that
//! are common.
//!
//! `mtp` (DeepSeek-V3, arXiv 2412.19437, 2.2; as Qwen3.5 keeps it: vLLM,
//! Apache-2.0, models/qwen3_5_mtp.py): the last output of the large model and
//! the next word go through `fc` into one layer more, and the large model's
//! own last matrix makes a word of it.
//!
//! `dspark` (arXiv 2607.05147; deepseek-ai/DeepSpec, MIT; NVIDIA NeMo
//! Automodel, Apache-2.0): a few layers look at what five layers of the large
//! model made and guess a block of words at once. A matrix of low rank then
//! says what follows the word before, and a last number how sure a guess is.
//!
//! The large model stays as it is, and so do its table of words and, but for
//! `eagle3`, its last matrix.
const std = @import("std");
const kernels = @import("tts_kokoro").kernels;
const matrix = @import("matrix.sig");
const model = @import("model.sig");
const random = @import("random.sig");
const Memory = @import("memory.sig").Memory;
const Pool = @import("task_pool").Pool;

pub const Kind = enum { mtp, eagle3, dspark };
pub const most_layers = 8;
pub const most_taps = 8;
/// Words guessed at once, or rounds of one head.
pub const most_ahead = 16;
/// Rows whose scores are worked on at once.
const some_rows = 16;
const no = model.no_param;

pub const Shape = struct {
    kind: Kind,
    width: usize,
    layers: usize = 1,
    heads: usize,
    groups: usize,
    head: usize,
    inner: usize,
    eps: f64,
    qk_norm: bool = false,
    /// As in model.sig: behind the query of a head comes a gate.
    gated: bool = false,
    /// How many outputs of the large model it reads. `mtp`: the last, normed.
    taps: usize = 1,
    /// Words that it can guess, and words of the large model.
    words: usize,
    vocab: usize,
    /// Of `dspark`: of the matrix for the word before; words of a block; the
    /// word that stands for one not guessed yet.
    rank: usize = 0,
    block: usize = 7,
    mask: u32 = 0,
    /// The large model's factor on its scores.
    out_gain: f64 = 1,

    /// What a layer's queries, keys and values are made from.
    fn into(s: *const Shape) usize {
        return if (s.kind == .eagle3) 2 * s.width else s.width;
    }
    fn query(s: *const Shape) usize {
        return s.heads * s.head * @as(usize, if (s.gated) 2 else 1);
    }
};

/// The losses of the makers. `eagle3` and `mtp`: the cross entropy with what
/// the large model holds likely, each round counting 0.8 of the one before.
/// `dspark`: the word itself, the distance of the chances, and whether the
/// guess would be taken; places count exp(-k / 4).
const round_decay = 0.8;
const word_part = 0.1;
const distance_part = 0.9;
const sure_part = 1.0;
const block_decay = 4.0;

pub fn Head(comptime F: type) type {
    const M = matrix.Matrix(F);
    return struct {
        const Self = @This();

        shape: Shape,
        pool: *Pool,
        isa: kernels.Isa = .portable,
        /// The large model's words, one row each.
        table: matrix.Rows(F),
        /// Its last matrix, in the rows of the words that can be guessed.
        big_out: matrix.Rows(F),
        /// Which words those are; empty: all.
        ids: []const u32 = &.{},
        /// Turns per place, one for each pair of a head.
        turns: []const f64,
        stop: ?struct { context: *anyopaque, ask: *const fn (*anyopaque) bool } = null,
        /// Beside a running model: its table and its last matrix, which are
        /// not here. Then `table` and `big_out` are not looked at.
        outside: ?Outside = null,

        params: []model.Param(F) = &.{},
        layers: [most_layers]Layer = undefined,
        fc: u32 = no,
        /// Before `fc`, of the next word and of the last output (`mtp`), or
        /// behind it (`dspark`, the first of them).
        before: [2]u32 = @splat(no),
        last: u32 = no,
        own_out: u32 = no,
        prior: u32 = no,
        after: u32 = no,
        sure: u32 = no,
        sure_bias: u32 = no,

        // Room, by row unless something else is said.
        most_rows: usize = 0,
        most_keys: usize = 0,
        rounds: usize = 0,
        learns: bool = false,
        /// Blocks of the text that is worked on.
        blocks_now: usize = 0,
        views: []View = &.{},
        /// The place of each key in the text.
        spots: []u32 = &.{},
        cos: []F = &.{},
        sin: []F = &.{},
        embeds: []F = &.{},
        joined: []F = &.{},
        normed: []F = &.{},
        d_normed: []F = &.{},
        d_made: []F = &.{},
        context: []F = &.{},
        context0: []F = &.{},
        d_context: []F = &.{},
        work: [most_layers]Work = @splat(.{}),
        keys: [most_layers]Keys = @splat(.{}),
        scores: []F = &.{},
        d_x: []F = &.{},
        d_h: []F = &.{},
        d_mid: []F = &.{},
        d_h2: []F = &.{},
        d_inner: [3][]F = @splat(&.{}),
        d_core: []F = &.{},
        d_gates: []F = &.{},
        d_q: []F = &.{},
        d_fused: []F = &.{},
        d_keys: Keys = .{},
        d_k0: []F = &.{},
        asks: []Ask = &.{},
        anchors: []u32 = &.{},
        /// What the certainty learns is no way for a pull: a test that moves the numbers keeps it as it was.
        held: []F = &.{},
        said: []F = &.{},
        wanted: []F = &.{},
        some: [3][]F = @splat(&.{}),
        some_prior: [2][]F = @splat(&.{}),

        pub const Outside = struct {
            context: *anyopaque,
            word: *const fn (*anyopaque, token: u32, out: []F) void,
            scores: *const fn (*anyopaque, rows: usize, x: []const F, to: []F) void,
        };
        const Layer = struct { first: u32, other: u32 = no, second: u32, q: u32 = no, k: u32 = no, wq: u32, wk: u32, wv: u32, wo: u32, wg: u32, wu: u32, wd: u32 };
        /// What a row looks at: the keys before `end`, and `count` more, the
        /// first of them `more`, each `step` behind the last.
        const View = struct { end: u32, more: u32 = 0, step: u32 = 1, count: u32 = 0 };
        const Keys = struct { k: []F = &.{}, v: []F = &.{} };
        const Work = struct {
            x: []F = &.{},
            h: []F = &.{},
            fused: []F = &.{},
            q0: []F = &.{},
            q: []F = &.{},
            gates: []F = &.{},
            /// By key.
            k0: []F = &.{},
            core: []F = &.{},
            seen: []F = &.{},
            mid: []F = &.{},
            h2: []F = &.{},
            g: []F = &.{},
            u: []F = &.{},
            z: []F = &.{},
            made: []F = &.{},
        };
        /// A row whose word is asked for: the place of the text where the large
        /// model says that word, the word before it and the word itself.
        const Ask = struct { row: u32, place: u32, prior: u32 = 0, word: u32 = 0, weight: F = 1 };

        /// A text and what the large model made of it.
        pub const Text = struct {
            tokens: []const u32,
            /// `taps` outputs for each token.
            taps: []const F,
            /// The last output for each token, normed.
            last: []const F,
            /// Whether the word after a token is one to learn.
            counts: []const bool,
        };

        // ── What it is made of ──────────────────────────────────────────────

        const Maker = struct {
            memory: *Memory,
            head: *Self,
            n: usize = 0,
            fn param(k: *Maker, comptime f: []const u8, args: anytype, height: usize, wide: usize) error{NotEnoughMemory}!u32 {
                const text = try k.memory.take(u8, 100);
                const p = &k.head.params[k.n];
                p.* = .{ .name = std.fmt.bufPrint(text, f, args) catch unreachable, .rows = height, .cols = wide, .w = try k.memory.take(F, height * wide), .decay = height > 1 };
                k.n += 1;
                return @intCast(k.n - 1);
            }
            fn gain(k: *Maker, comptime f: []const u8, args: anytype, wide: usize) error{NotEnoughMemory}!u32 {
                const at = try k.param(f, args, 1, wide);
                @memset(k.head.params[at].w, 1);
                return at;
            }
        };
        /// Names as in the files of the makers. The matrices begin with small
        /// chance numbers, the norms with ones. No `seed`: they come from a file.
        pub fn make(self: *Self, memory: *Memory, seed: ?u64) error{NotEnoughMemory}!void {
            const s = &self.shape;
            const w = s.width;
            std.debug.assert(s.layers <= most_layers and s.taps <= most_taps);
            self.isa = .detect();
            self.params = try memory.take(model.Param(F), s.layers * 12 + 9);
            var k: Maker = .{ .memory = memory, .head = self };
            const lead: []const u8 = if (s.kind == .mtp) "mtp." else "";
            const joins = if (s.kind == .mtp) 2 * w else s.taps * w;
            self.fc = try k.param("{s}fc.weight", .{lead}, w, joins);
            switch (s.kind) {
                .mtp => self.before = .{ try k.gain("mtp.pre_fc_norm_embedding.weight", .{}, w), try k.gain("mtp.pre_fc_norm_hidden.weight", .{}, w) },
                .dspark => self.before[0] = try k.gain("hidden_norm.weight", .{}, w),
                .eagle3 => {},
            }
            for (self.layers[0..s.layers], 0..) |*l, i| {
                l.* = .{
                    .first = try k.gain("{s}layers.{d}.input_layernorm.weight", .{ lead, i }, w),
                    .second = try k.gain("{s}layers.{d}.post_attention_layernorm.weight", .{ lead, i }, w),
                    .wq = try k.param("{s}layers.{d}.self_attn.q_proj.weight", .{ lead, i }, s.query(), s.into()),
                    .wk = try k.param("{s}layers.{d}.self_attn.k_proj.weight", .{ lead, i }, s.groups * s.head, s.into()),
                    .wv = try k.param("{s}layers.{d}.self_attn.v_proj.weight", .{ lead, i }, s.groups * s.head, s.into()),
                    .wo = try k.param("{s}layers.{d}.self_attn.o_proj.weight", .{ lead, i }, w, s.heads * s.head),
                    .wg = try k.param("{s}layers.{d}.mlp.gate_proj.weight", .{ lead, i }, s.inner, w),
                    .wu = try k.param("{s}layers.{d}.mlp.up_proj.weight", .{ lead, i }, s.inner, w),
                    .wd = try k.param("{s}layers.{d}.mlp.down_proj.weight", .{ lead, i }, w, s.inner),
                };
                if (s.kind == .eagle3) l.other = try k.gain("layers.{d}.hidden_norm.weight", .{i}, w);
                if (!s.qk_norm) continue;
                l.q = try k.gain("{s}layers.{d}.self_attn.q_norm.weight", .{ lead, i }, s.head);
                l.k = try k.gain("{s}layers.{d}.self_attn.k_norm.weight", .{ lead, i }, s.head);
            }
            self.last = try k.gain("{s}norm.weight", .{lead}, w);
            if (s.kind == .eagle3) self.own_out = try k.param("lm_head.weight", .{}, s.words, w);
            if (s.kind == .dspark) {
                self.prior = try k.param("markov_head.markov_w1.weight", .{}, s.vocab, s.rank);
                self.after = try k.param("markov_head.markov_w2.weight", .{}, s.words, s.rank);
                self.sure = try k.param("confidence_head.proj.weight", .{}, 1, w + s.rank);
                self.sure_bias = try k.param("confidence_head.proj.bias", .{}, 1, 1);
                self.params[self.sure].decay = true;
            }
            self.params = self.params[0..k.n];
            const from = seed orelse return;
            for (self.params, 0..) |*p, i| {
                if (p.rows == 1) {
                    if (i == self.sure or i == self.sure_bias) @memset(p.w, 0);
                    continue;
                }
                const key = random.keyOf(from, &.{ 0xa4ead, i });
                // The words' own matrix begins at nothing, so that the first
                // guesses are those of the layers.
                for (p.w, 0..) |*x, j| x.* = if (i == self.after) 0 else @floatCast(0.02 * normal(key, j));
            }
        }
        fn normal(key: u64, at: u64) f64 {
            return @sqrt(-2 * @log(1 - random.unit(key, 2 * at))) * @cos(2 * std.math.pi * random.unit(key, 2 * at + 1));
        }

        /// Room for `most_rows` rows at once that look at up to `most_keys`
        /// keys, whose places in the text are below `most_place`.
        pub fn prepare(self: *Self, memory: *Memory, most_rows: usize, most_keys: usize, most_place: usize, rounds: usize, learns: bool) error{NotEnoughMemory}!void {
            const s = &self.shape;
            const n = most_rows;
            const w = s.width;
            const all = s.heads * s.head;
            const few = s.groups * s.head;
            self.most_rows = n;
            self.most_keys = most_keys;
            self.rounds = rounds;
            self.learns = learns;
            self.views = try memory.take(View, n);
            self.spots = try memory.take(u32, most_keys);
            self.cos = try memory.take(F, most_place * self.turns.len);
            self.sin = try memory.take(F, self.cos.len);
            for (0..most_place) |p| for (self.turns, 0..) |turn, i| {
                const angle = @as(f64, @floatFromInt(p)) * turn;
                self.cos[p * self.turns.len + i] = @floatCast(@cos(angle));
                self.sin[p * self.turns.len + i] = @floatCast(@sin(angle));
            };
            self.embeds = try memory.take(F, n * w);
            self.normed = try memory.take(F, n * w);
            if (s.kind == .mtp) self.joined = try memory.take(F, n * 3 * w);
            if (s.kind == .dspark) {
                self.context = try memory.take(F, if (learns) most_keys * w else n * w);
                self.context0 = try memory.take(F, self.context.len);
            }
            self.scores = try memory.take(F, s.groups * most_keys);
            self.asks = try memory.take(Ask, n);
            self.anchors = try memory.take(u32, n / @max(1, s.block) + 1);
            for (self.work[0..s.layers], 0..) |*k, i| {
                const same = i > 0 and !learns;
                if (same) {
                    k.* = self.work[0];
                    continue;
                }
                k.* = .{
                    .x = try memory.take(F, n * w),
                    .h = try memory.take(F, n * s.into()),
                    .q0 = try memory.take(F, n * all),
                    .q = try memory.take(F, n * all),
                    .k0 = try memory.take(F, (if (learns) most_keys else n) * few),
                    .core = try memory.take(F, n * all),
                    .mid = try memory.take(F, n * w),
                    .h2 = try memory.take(F, n * w),
                    .g = try memory.take(F, n * s.inner),
                    .u = try memory.take(F, n * s.inner),
                    .z = try memory.take(F, n * s.inner),
                    .made = try memory.take(F, n * w),
                };
                if (s.gated) {
                    k.fused = try memory.take(F, n * 2 * all);
                    k.gates = try memory.take(F, n * all);
                    k.seen = try memory.take(F, n * all);
                } else k.seen = k.core;
            }
            self.said = try memory.take(F, some_rows * s.words);
            self.some[0] = try memory.take(F, some_rows * w);
            if (s.rank > 0) self.some_prior[0] = try memory.take(F, some_rows * s.rank);
            if (!learns) return;
            for (self.keys[0..s.layers]) |*k| k.* = .{ .k = try memory.take(F, most_keys * few), .v = try memory.take(F, most_keys * few) };
            self.wanted = try memory.take(F, some_rows * s.words);
            self.some[1] = try memory.take(F, some_rows * w);
            self.some[2] = try memory.take(F, some_rows * w);
            if (s.rank > 0) self.some_prior[1] = try memory.take(F, some_rows * s.rank);
            self.d_normed = try memory.take(F, n * w);
            self.d_made = try memory.take(F, n * w);
            if (s.kind == .dspark) self.d_context = try memory.take(F, most_keys * w);
            self.d_x = try memory.take(F, n * w);
            self.d_h = try memory.take(F, @max(n, most_keys) * s.into());
            self.d_mid = try memory.take(F, n * w);
            self.d_h2 = try memory.take(F, @max(n * w, if (s.kind == .mtp) n * 2 * w else 0));
            for (&self.d_inner) |*x| x.* = try memory.take(F, n * s.inner);
            self.d_core = try memory.take(F, n * all);
            self.d_q = try memory.take(F, n * all);
            if (s.gated) {
                self.d_gates = try memory.take(F, n * all);
                self.d_fused = try memory.take(F, n * 2 * all);
            }
            self.d_keys = .{ .k = try memory.take(F, most_keys * few), .v = try memory.take(F, most_keys * few) };
            self.d_k0 = try memory.take(F, most_keys * few);
        }

        // ── Parts ───────────────────────────────────────────────────────────

        fn check(self: *const Self) error{Stopped}!void {
            if (self.stop) |s| if (s.ask(s.context)) return error.Stopped;
        }
        fn gainAt(self: *const Self, param: u32) []const F {
            return self.params[param].w;
        }
        /// to = from x the matrix.
        fn through(self: *Self, rows: usize, from: []const F, param: u32, to: []F) void {
            const p = &self.params[param];
            @memset(to[0 .. rows * p.rows], 0);
            (M.Product{ .rows = rows, .cols = p.rows, .depth = p.cols, .a = from.ptr, .a_stride = p.cols, .b = .of(p.w.ptr, p.cols), .b_turned = true, .c = to.ptr, .c_stride = p.rows }).run(self.isa, self.pool);
        }
        /// The pull through it is added to `d_from`, and the matrix learns.
        fn throughBack(self: *Self, rows: usize, from: []const F, param: u32, d_to: []const F, d_from: ?[]F) void {
            const p = &self.params[param];
            if (d_from) |d| (M.Product{ .rows = rows, .cols = p.cols, .depth = p.rows, .a = d_to.ptr, .a_stride = p.rows, .b = .of(p.w.ptr, p.cols), .c = d.ptr, .c_stride = p.cols }).run(self.isa, self.pool);
            (M.Product{ .rows = p.rows, .cols = p.cols, .depth = rows, .a = d_to.ptr, .a_stride = p.rows, .a_turned = true, .b = .of(from.ptr, p.cols), .c = p.g.ptr, .c_stride = p.cols }).run(self.isa, self.pool);
        }
        /// `n` rows of `wide` numbers, `from_line` and `to_line` apart.
        fn normRows(self: *Self, n: usize, wide: usize, from: []const F, from_line: usize, param: u32, to: []F, to_line: usize) void {
            for (0..n) |i| M.norm(from[i * from_line ..][0..wide], self.gainAt(param), @floatCast(self.shape.eps), to[i * to_line ..][0..wide]);
        }
        fn normRowsBack(self: *Self, n: usize, wide: usize, from: []const F, from_line: usize, param: u32, d_to: []const F, to_line: usize, d_from: []F) void {
            const g = self.params[param].g;
            for (0..n) |i| M.normBack(from[i * from_line ..][0..wide], self.gainAt(param), @floatCast(self.shape.eps), d_to[i * to_line ..][0..wide], d_from[i * from_line ..][0..wide], g);
        }
        /// Heads turned by the place of their row.
        fn turnRows(self: *Self, n: usize, heads: usize, x: []F, spots: []const u32, way: F) void {
            const h = self.shape.head;
            const half = self.turns.len;
            for (0..n) |i| {
                const c = self.cos[spots[i] * half ..][0..half];
                const z = self.sin[spots[i] * half ..][0..half];
                for (0..heads) |j| {
                    const y = x[(i * heads + j) * h ..][0..h];
                    for (y[0..half], y[half..][0..half], c, z) |*a, *b, cv, sv| {
                        const u = a.* * cv - b.* * sv * way;
                        b.* = b.* * cv + a.* * sv * way;
                        a.* = u;
                    }
                }
            }
        }
        fn addUp(to: []F, from: []const F) void {
            M.add(to, from, 1);
        }
        fn dot(x: []const F, y: []const F) F {
            const width = 8;
            const V = @Vector(width, F);
            var sum: V = @splat(0);
            var i: usize = 0;
            while (i + width <= x.len) : (i += width) sum += @as(V, x[i..][0..width].*) * @as(V, y[i..][0..width].*);
            var total: F = @reduce(.Add, sum);
            while (i < x.len) : (i += 1) total += x[i] * y[i];
            return total;
        }
        /// The attention of some rows, a group of heads at a time: groups have
        /// keys of their own.
        const Look = struct {
            m: *Self,
            work: *const Work,
            keys: Keys,
            lo: usize,
            hi: usize,
            back: bool,

            fn keyOf(view: *const View, i: usize) usize {
                return if (i < view.end) i else view.more + (i - view.end) * view.step;
            }
            pub fn run(j: *const Look, group: usize) void {
                const m = j.m;
                const s = &m.shape;
                const h = s.head;
                const each = s.heads / s.groups;
                const line = s.groups * h;
                const root: F = @floatCast(1 / @sqrt(@as(f64, @floatFromInt(h))));
                const room = m.scores[group * m.most_keys ..][0..m.most_keys];
                for (j.lo..j.hi) |row| {
                    const view = &m.views[row];
                    const shares = room[0 .. view.end + view.count];
                    for (group * each..(group + 1) * each) |n| {
                        const at = (row * s.heads + n) * h;
                        const q = j.work.q[at..][0..h];
                        for (shares, 0..) |*x, i| x.* = dot(q, j.keys.k[keyOf(view, i) * line + group * h ..][0..h]) * root;
                        _ = M.softmax(shares);
                        const y = j.work.core[at..][0..h];
                        if (!j.back) {
                            @memset(y, 0);
                            for (shares, 0..) |x, i| M.add(y, j.keys.v[keyOf(view, i) * line + group * h ..][0..h], x);
                            continue;
                        }
                        const d = m.d_core[at..][0..h];
                        const d_q = m.d_q[at..][0..h];
                        const mean = dot(d, y);
                        for (shares, 0..) |x, i| {
                            const key = keyOf(view, i) * line + group * h;
                            const pull = x * (dot(d, j.keys.v[key..][0..h]) - mean) * root;
                            M.add(m.d_keys.v[key..][0..h], d, x);
                            M.add(m.d_keys.k[key..][0..h], q, pull);
                            M.add(d_q, j.keys.k[key..][0..h], pull);
                        }
                    }
                }
            }
        };
        /// The second half between its matrices, by row.
        const Gate = struct {
            m: *Self,
            work: *const Work,
            lo: usize,
            back: bool,
            pub fn run(j: *const Gate, i: usize) void {
                const n = j.m.shape.inner;
                const g = j.work.g[(j.lo + i) * n ..][0..n];
                const u = j.work.u[(j.lo + i) * n ..][0..n];
                if (!j.back) return M.gate(g, u, j.work.z[(j.lo + i) * n ..][0..n]);
                const d = &j.m.d_inner;
                M.gateBack(g, u, d[2][(j.lo + i) * n ..][0..n], d[0][(j.lo + i) * n ..][0..n], d[1][(j.lo + i) * n ..][0..n]);
            }
        };

        /// Keys and values of `n` rows of `h`, from the key `at` on.
        fn keysFrom(self: *Self, l: *const Layer, work: *const Work, keys: Keys, h: []const F, at: usize, n: usize) void {
            const s = &self.shape;
            const few = s.groups * s.head;
            const k = keys.k[at * few ..][0 .. n * few];
            self.through(n, h, l.wv, keys.v[at * few ..]);
            if (l.k == no) self.through(n, h, l.wk, k) else {
                // Without learning one row's room is as good as another's.
                const start = if (self.learns) at * few else 0;
                const k0 = work.k0[start..][0 .. n * few];
                self.through(n, h, l.wk, k0);
                self.normRows(n * s.groups, s.head, k0, s.head, l.k, k, s.head);
            }
            self.turnRows(n, s.groups, k, self.spots[at..], 1);
        }
        /// The pull on the same keys goes back to `d_h`.
        fn keysBack(self: *Self, l: *const Layer, work: *const Work, h: []const F, at: usize, n: usize, d_h: []F) void {
            const s = &self.shape;
            const few = s.groups * s.head;
            const d_k = self.d_keys.k[at * few ..][0 .. n * few];
            self.turnRows(n, s.groups, d_k, self.spots[at..], -1);
            var d = d_k;
            if (l.k != no) {
                d = self.d_k0[0 .. n * few];
                @memset(d, 0);
                self.normRowsBack(n * s.groups, s.head, work.k0[at * few ..], s.head, l.k, d_k, s.head, d);
            }
            self.throughBack(n, h, l.wk, d, d_h);
            self.throughBack(n, h, l.wv, self.d_keys.v[at * few ..], d_h);
        }

        /// The rows `lo` to `hi` through layer `i`, from `x` to `made`; their
        /// keys are written from the key `at` on.
        fn layerUp(self: *Self, i: usize, lo: usize, hi: usize, keys: Keys, at: usize) void {
            const s = &self.shape;
            const l = &self.layers[i];
            const k = &self.work[i];
            const w = s.width;
            const wide = s.into();
            const n = hi - lo;
            const all = s.heads * s.head;
            const h = k.h[lo * wide ..];
            if (s.kind == .eagle3) {
                self.normRows(n, w, self.embeds[lo * w ..], w, l.first, h, wide);
                self.normRows(n, w, k.x[lo * w ..], w, l.other, h[w..], wide);
            } else self.normRows(n, w, k.x[lo * w ..], w, l.first, h, wide);
            const q = k.q[lo * all ..][0 .. n * all];
            const q0 = if (l.q == no) q else k.q0[lo * all ..][0 .. n * all];
            if (s.gated) {
                const fused = k.fused[lo * 2 * all ..];
                self.through(n, h, l.wq, fused);
                for (0..n * s.heads) |j| {
                    @memcpy(q0[j * s.head ..][0..s.head], fused[2 * j * s.head ..][0..s.head]);
                    @memcpy(k.gates[lo * all + j * s.head ..][0..s.head], fused[(2 * j + 1) * s.head ..][0..s.head]);
                }
            } else self.through(n, h, l.wq, q0);
            if (l.q != no) self.normRows(n * s.heads, s.head, q0, s.head, l.q, q, s.head);
            self.keysFrom(l, k, keys, h, at, n);
            self.turnRows(n, s.heads, q, self.spots[at..], 1);
            self.pool.each(s.groups, &Look{ .m = self, .work = k, .keys = keys, .lo = lo, .hi = hi, .back = false });
            if (s.gated) for (k.seen[lo * all .. hi * all], k.core[lo * all .. hi * all], k.gates[lo * all .. hi * all]) |*o, c, g| {
                o.* = c / (1 + @exp(-g));
            };
            const mid = k.mid[lo * w ..][0 .. n * w];
            self.through(n, k.seen[lo * all ..], l.wo, mid);
            addUp(mid, k.x[lo * w ..][0 .. n * w]);
            const h2 = k.h2[lo * w ..];
            self.normRows(n, w, mid, w, l.second, h2, w);
            self.through(n, h2, l.wg, k.g[lo * s.inner ..]);
            self.through(n, h2, l.wu, k.u[lo * s.inner ..]);
            self.pool.each(n, &Gate{ .m = self, .work = k, .lo = lo, .back = false });
            const made = k.made[lo * w ..][0 .. n * w];
            self.through(n, k.z[lo * s.inner ..], l.wd, made);
            addUp(made, mid);
        }
        /// From the pull `d_made` on what these rows made to `d_x`, the pull on
        /// what went in. The pulls on keys of rows below `lo` are added up.
        fn layerDown(self: *Self, i: usize, lo: usize, hi: usize, at: usize) void {
            const s = &self.shape;
            const l = &self.layers[i];
            const k = &self.work[i];
            const w = s.width;
            const wide = s.into();
            const n = hi - lo;
            const all = s.heads * s.head;
            const d_made = self.d_made[lo * w ..][0 .. n * w];
            const d_mid = self.d_mid[lo * w ..][0 .. n * w];
            @memcpy(d_mid, d_made);
            for (&self.d_inner) |x| @memset(x[lo * s.inner .. hi * s.inner], 0);
            self.throughBack(n, k.z[lo * s.inner ..], l.wd, d_made, self.d_inner[2][lo * s.inner ..]);
            self.pool.each(n, &Gate{ .m = self, .work = k, .lo = lo, .back = true });
            const d_h2 = self.d_h2[0 .. n * w];
            @memset(d_h2, 0);
            self.throughBack(n, k.h2[lo * w ..], l.wg, self.d_inner[0][lo * s.inner ..], d_h2);
            self.throughBack(n, k.h2[lo * w ..], l.wu, self.d_inner[1][lo * s.inner ..], d_h2);
            self.normRowsBack(n, w, k.mid[lo * w ..], w, l.second, d_h2, w, d_mid);

            const d_core = self.d_core[lo * all .. hi * all];
            @memset(d_core, 0);
            self.throughBack(n, k.seen[lo * all ..], l.wo, d_mid, d_core);
            if (s.gated) for (d_core, self.d_gates[lo * all .. hi * all], k.core[lo * all .. hi * all], k.gates[lo * all .. hi * all]) |*d, *o, c, g| {
                const open = 1 / (1 + @exp(-g));
                o.* = d.* * c * open * (1 - open);
                d.* *= open;
            };
            const d_q = self.d_q[lo * all .. hi * all];
            @memset(d_q, 0);
            self.pool.each(s.groups, &Look{ .m = self, .work = k, .keys = self.keys[i], .lo = lo, .hi = hi, .back = true });
            self.turnRows(n, s.heads, d_q, self.spots[at..], -1);
            // The room of `d_core` is free again.
            var d = d_q;
            if (l.q != no) {
                @memset(d_core, 0);
                self.normRowsBack(n * s.heads, s.head, k.q0[lo * all ..], s.head, l.q, d_q, s.head, d_core);
                d = d_core;
            }
            const h = k.h[lo * wide ..];
            const d_h = self.d_h[0 .. n * wide];
            @memset(d_h, 0);
            if (s.gated) {
                const fused = self.d_fused[0 .. n * 2 * all];
                for (0..n * s.heads) |j| {
                    @memcpy(fused[2 * j * s.head ..][0..s.head], d[j * s.head ..][0..s.head]);
                    @memcpy(fused[(2 * j + 1) * s.head ..][0..s.head], self.d_gates[lo * all + j * s.head ..][0..s.head]);
                }
                self.throughBack(n, h, l.wq, fused, d_h);
            } else self.throughBack(n, h, l.wq, d, d_h);
            self.keysBack(l, k, h, at, n, d_h);
            const d_x = self.d_x[lo * w ..][0 .. n * w];
            @memcpy(d_x, d_mid);
            if (s.kind != .eagle3) return self.normRowsBack(n, w, k.x[lo * w ..], w, l.first, d_h, wide, d_x);
            self.normRowsBack(n, w, k.x[lo * w ..], w, l.other, d_h[w..], wide, d_x);
            // The table does not learn, but the norm behind it does.
            @memset(d_h2, 0);
            self.normRowsBack(n, w, self.embeds[lo * w ..], w, l.first, d_h, wide, d_h2);
        }

        fn wordInto(self: *Self, token: u32, row: usize) void {
            const w = self.shape.width;
            const to = self.embeds[row * w ..][0..w];
            if (self.outside) |o| return o.word(o.context, token, to);
            const got = self.table.part(token, 0, to);
            if (got.ptr != @as([*]align(1) const F, @ptrCast(to.ptr))) for (to, got) |*o, x| {
                o.* = x;
            };
        }

        // ── Rounds: `eagle3` and `mtp` ──────────────────────────────────────

        /// Rows `lo` to `hi`, whose next words are in `embeds`, from `from`:
        /// outputs of the large model, or of the round before.
        fn enter(self: *Self, lo: usize, hi: usize, from: []const F, begins: bool) void {
            const w = self.shape.width;
            const n = hi - lo;
            const x = self.work[0].x[lo * w ..];
            if (self.shape.kind == .eagle3) {
                if (begins) self.through(n, from, self.fc, x) else @memcpy(x[0 .. n * w], from[0 .. n * w]);
                return;
            }
            // First what goes in, then what came in: the way back needs both.
            const joined = self.joined[lo * 2 * w ..];
            const came = self.joined[(self.most_rows * 2 + lo) * w ..][0 .. n * w];
            @memcpy(came, from[0 .. n * w]);
            self.normRows(n, w, self.embeds[lo * w ..], w, self.before[0], joined, 2 * w);
            self.normRows(n, w, came, w, self.before[1], joined[w..], 2 * w);
            self.through(n, joined, self.fc, x);
        }
        /// What the next round begins with.
        fn fedOn(self: *const Self) []const F {
            return if (self.shape.kind == .eagle3) self.work[0].made else self.normed;
        }
        /// All rounds over a text. Row t of round r has seen the text up to t
        /// and r words more; it guesses the word at t + r + 2.
        fn roundsUp(self: *Self, text: *const Text) error{Stopped}!void {
            const w = self.shape.width;
            const n = text.tokens.len - 1;
            std.debug.assert(n * self.rounds <= self.most_rows and n * self.rounds <= self.most_keys);
            for (0..self.rounds) |r| {
                if (r >= n) break;
                try self.check();
                const lo = r * n;
                const hi = lo + n - r;
                for (lo..hi, 0..) |row, t| {
                    self.wordInto(text.tokens[t + r + 1], row);
                    self.spots[row] = @intCast(t + r);
                    self.views[row] = .{ .end = @intCast(t + 1), .more = @intCast(n + t), .step = @intCast(n), .count = @intCast(r) };
                }
                self.enter(lo, hi, if (r == 0) text.taps else self.fedOn()[(lo - n) * w ..], r == 0);
                self.layerUp(0, lo, hi, self.keys[0], lo);
                self.normRows(hi - lo, w, self.work[0].made[lo * w ..], w, self.last, self.normed[lo * w ..], w);
            }
        }
        fn roundsDown(self: *Self, text: *const Text) error{Stopped}!void {
            const s = &self.shape;
            const w = s.width;
            const n = text.tokens.len - 1;
            const few = s.groups * s.head;
            var r = @min(self.rounds, n);
            const rows = r * n;
            @memset(self.d_made[0 .. rows * w], 0);
            @memset(self.d_keys.k[0 .. rows * few], 0);
            @memset(self.d_keys.v[0 .. rows * few], 0);
            while (r > 0) {
                r -= 1;
                try self.check();
                const lo = r * n;
                const hi = lo + n - r;
                self.normRowsBack(hi - lo, w, self.work[0].made[lo * w ..], w, self.last, self.d_normed[lo * w ..], w, self.d_made[lo * w ..]);
                self.layerDown(0, lo, hi, lo);
                const d_x = self.d_x[lo * w ..][0 .. (hi - lo) * w];
                if (s.kind == .eagle3) {
                    if (r == 0) self.throughBack(hi - lo, text.taps, self.fc, d_x, null) else addUp(self.d_made[(lo - n) * w ..][0..d_x.len], d_x);
                    continue;
                }
                const d_in = self.d_h2[0 .. 2 * d_x.len];
                @memset(d_in, 0);
                self.throughBack(hi - lo, self.joined[lo * 2 * w ..], self.fc, d_x, d_in);
                @memset(d_x, 0);
                self.normRowsBack(hi - lo, w, self.embeds[lo * w ..], w, self.before[0], d_in, 2 * w, d_x);
                @memset(d_x, 0);
                self.normRowsBack(hi - lo, w, self.joined[(self.most_rows * 2 + lo) * w ..], w, self.before[1], d_in[w..], 2 * w, d_x);
                if (r > 0) addUp(self.d_normed[(lo - n) * w ..][0..d_x.len], d_x);
            }
        }

        // ── Blocks: `dspark` ────────────────────────────────────────────────

        /// What the blocks look at, from the places `at` on, in every layer.
        fn contextUp(self: *Self, taps: []const F, n: usize) void {
            const w = self.shape.width;
            self.through(n, taps, self.fc, self.context0);
            self.normRows(n, w, self.context0, w, self.before[0], self.context, w);
        }
        /// A block behind each of the first `count` anchors. Row b * block + k
        /// guesses the word k + 1 behind the anchor.
        fn blocksUp(self: *Self, text: *const Text, count: usize) error{Stopped}!void {
            const s = &self.shape;
            const w = s.width;
            const b = s.block;
            const rows = count * b;
            var n: usize = 0;
            for (self.anchors[0..count]) |a| n = @max(n, a);
            std.debug.assert(rows <= self.most_rows and n + rows <= self.most_keys);
            for (self.spots[0..n], 0..) |*x, i| x.* = @intCast(i);
            for (self.anchors[0..count], 0..) |a, i| for (0..b) |k| {
                const row = i * b + k;
                self.wordInto(if (k == 0) text.tokens[a] else s.mask, row);
                self.spots[n + row] = @intCast(a + k);
                self.views[row] = .{ .end = a, .more = @intCast(n + i * b), .count = @intCast(b) };
            };
            self.contextUp(text.taps, n);
            for (0..s.layers) |i| {
                try self.check();
                const from = if (i == 0) self.embeds else self.work[i - 1].made;
                @memcpy(self.work[i].x[0 .. rows * w], from[0 .. rows * w]);
                self.keysFrom(&self.layers[i], &self.work[i], self.keys[i], self.context, 0, n);
                self.layerUp(i, 0, rows, self.keys[i], n);
            }
            self.normRows(rows, w, self.work[s.layers - 1].made, w, self.last, self.normed, w);
        }
        fn blocksDown(self: *Self, text: *const Text, count: usize) error{Stopped}!void {
            const s = &self.shape;
            const w = s.width;
            const few = s.groups * s.head;
            const rows = count * s.block;
            var n: usize = 0;
            for (self.anchors[0..count]) |a| n = @max(n, a);
            @memset(self.d_made[0 .. rows * w], 0);
            @memset(self.d_context[0 .. n * w], 0);
            self.normRowsBack(rows, w, self.work[s.layers - 1].made, w, self.last, self.d_normed, w, self.d_made);
            var i = s.layers;
            while (i > 0) {
                i -= 1;
                try self.check();
                @memset(self.d_keys.k[0 .. (n + rows) * few], 0);
                @memset(self.d_keys.v[0 .. (n + rows) * few], 0);
                self.layerDown(i, 0, rows, n);
                self.keysBack(&self.layers[i], &self.work[i], self.context, 0, n, self.d_context);
                @memcpy(self.d_made[0 .. rows * w], self.d_x[0 .. rows * w]);
            }
            const d = self.d_h[0 .. n * w];
            @memset(d, 0);
            self.normRowsBack(n, w, self.context0, w, self.before[0], self.d_context, w, d);
            self.throughBack(n, text.taps, self.fc, d, null);
        }

        // ── Words ───────────────────────────────────────────────────────────

        fn outOf(self: *const Self) matrix.Rows(F) {
            return if (self.own_out == no) self.big_out else .of(self.params[self.own_out].w.ptr, self.shape.width);
        }
        fn scoresOf(self: *Self, n: usize, from: []const F, by: matrix.Rows(F), gain: f64, to: []F) void {
            const s = &self.shape;
            @memset(to[0 .. n * s.words], 0);
            (M.Product{ .rows = n, .cols = s.words, .depth = s.width, .scale = @floatCast(gain), .a = from.ptr, .a_stride = s.width, .b = by, .b_turned = true, .c = to.ptr, .c_stride = s.words }).run(self.isa, self.pool);
        }
        /// The factor on the head's own scores.
        fn gainOwn(self: *const Self) f64 {
            return if (self.own_out == no) self.shape.out_gain else 1;
        }
        /// `said` gets the scores of these rows; `some[0]` what they came from.
        fn sayPlain(self: *Self, asked: []const Ask) void {
            const s = &self.shape;
            const w = s.width;
            for (asked, 0..) |a, i| @memcpy(self.some[0][i * w ..][0..w], self.normed[a.row * w ..][0..w]);
            if (self.own_out == no and self.outside != null) {
                const o = self.outside.?;
                o.scores(o.context, asked.len, self.some[0], self.said);
            } else self.scoresOf(asked.len, self.some[0], self.outOf(), self.gainOwn(), self.said);
        }
        /// With what the words before add.
        fn say(self: *Self, asked: []const Ask) void {
            self.sayPlain(asked);
            if (self.shape.rank == 0) return;
            for (asked, 0..) |a, i| self.know(i, a.prior);
            self.addPrior(0, asked.len);
        }
        /// The word before the `i`th row.
        fn know(self: *Self, i: usize, prior: u32) void {
            const n = self.shape.rank;
            @memcpy(self.some_prior[0][i * n ..][0..n], self.params[self.prior].w[prior * n ..][0..n]);
        }
        /// What follows the words before is added to the scores.
        fn addPrior(self: *Self, first: usize, n: usize) void {
            const s = &self.shape;
            (M.Product{ .rows = n, .cols = s.words, .depth = s.rank, .a = self.some_prior[0][first * s.rank ..].ptr, .a_stride = s.rank, .b = .of(self.params[self.after].w.ptr, s.rank), .b_turned = true, .c = self.said[first * s.words ..].ptr, .c_stride = s.words }).run(self.isa, self.pool);
        }
        /// How sure a guess of `dspark` is, before the curve.
        fn sureness(self: *const Self, i: usize) F {
            const w = self.shape.width;
            const by = self.params[self.sure].w;
            return dot(self.some[0][i * w ..][0..w], by[0..w]) + dot(self.some_prior[0][i * self.shape.rank ..][0..self.shape.rank], by[w..]) + self.params[self.sure_bias].w[0];
        }
        /// Loss of a row; `said` becomes the pull on its scores.
        const Judge = struct {
            m: *Self,
            asked: []const Ask,
            losses: *[some_rows]f64,
            /// Of `dspark`: how much of the guess the large model would take.
            taken: *[some_rows]F,
            pub fn run(j: *const Judge, i: usize) void {
                const s = &j.m.shape;
                const a = &j.asked[i];
                const x = j.m.said[i * s.words ..][0..s.words];
                const p = j.m.wanted[i * s.words ..][0..s.words];
                _ = M.softmax(p);
                if (s.kind != .dspark) {
                    var along: f64 = 0;
                    for (p, x) |want, score| along += @as(f64, want) * score;
                    j.losses[i] = (M.softmax(x) - along) * a.weight;
                    for (x, p) |*o, want| o.* = (o.* - want) * a.weight;
                    return;
                }
                const own: f64 = x[a.word];
                const loss = M.softmax(x) - own;
                var apart: f64 = 0;
                var mean: f64 = 0;
                for (x, p) |q, want| {
                    apart += @abs(q - want);
                    mean += if (q > want) q else -q;
                }
                j.taken[i] = @floatCast(std.math.clamp(1 - 0.5 * apart, 0, 1));
                j.losses[i] = (word_part * loss + distance_part * apart) * a.weight;
                const m: F = @floatCast(mean);
                for (x, p, 0..) |*o, want, v| {
                    const q = o.*;
                    const side: F = if (q > want) 1 else -1;
                    o.* = (word_part * (q - @as(F, if (v == a.word) 1 else 0)) + distance_part * q * (side - m)) * a.weight;
                }
            }
        };
        /// The losses of `asks`, summed with their weights; learning, the
        /// pulls on `normed` in `d_normed`.
        fn judge(self: *Self, text: *const Text, asked: []const Ask, rows: usize, learn: bool) error{Stopped}!f64 {
            const s = &self.shape;
            const w = s.width;
            var total: f64 = 0;
            if (learn) @memset(self.d_normed[0 .. rows * w], 0);
            var first: usize = 0;
            while (first < asked.len) : (first += some_rows) {
                try self.check();
                const part = asked[first..@min(asked.len, first + some_rows)];
                self.say(part);
                for (part, 0..) |a, i| @memcpy(self.some[1][i * w ..][0..w], text.last[a.place * w ..][0..w]);
                self.scoresOf(part.len, self.some[1], self.big_out, s.out_gain, self.wanted);
                var losses: [some_rows]f64 = undefined;
                var taken: [some_rows]F = undefined;
                self.pool.each(part.len, &Judge{ .m = self, .asked = part, .losses = &losses, .taken = &taken });
                for (losses[0..part.len]) |x| total += x;
                const d = self.some[2][0 .. part.len * w];
                @memset(d, 0);
                if (learn) {
                    const gain: F = @floatCast(self.gainOwn());
                    (M.Product{ .rows = part.len, .cols = w, .depth = s.words, .scale = gain, .a = self.said.ptr, .a_stride = s.words, .b = self.outOf(), .c = d.ptr, .c_stride = w }).run(self.isa, self.pool);
                    if (self.own_out != no) (M.Product{ .rows = s.words, .cols = w, .depth = part.len, .scale = gain, .a = self.said.ptr, .a_stride = s.words, .a_turned = true, .b = .of(self.some[0].ptr, w), .c = self.params[self.own_out].g.ptr, .c_stride = w }).run(self.isa, self.pool);
                }
                if (s.kind == .dspark) {
                    if (self.held.len != 0) {
                        const h = self.held[first..][0..part.len];
                        if (learn) @memcpy(h, taken[0..part.len]) else @memcpy(taken[0..part.len], h);
                    }
                    const m = self.some_prior[0];
                    const d_m = self.some_prior[1][0 .. part.len * s.rank];
                    @memset(d_m, 0);
                    if (learn) self.throughBack(part.len, m, self.after, self.said, d_m);
                    for (part, 0..) |a, i| {
                        const x = self.sureness(i);
                        // Whether it is taken, as a chance: log(1 + e^x) - x t.
                        total += sure_part * a.weight * (@max(x, 0) + @log(1 + @exp(-@abs(x))) - x * taken[i]);
                        if (!learn) continue;
                        const pull = sure_part * a.weight * (1 / (1 + @exp(-x)) - taken[i]);
                        const by = &self.params[self.sure];
                        M.add(by.g[0..w], self.some[0][i * w ..][0..w], pull);
                        M.add(by.g[w..], m[i * s.rank ..][0..s.rank], pull);
                        self.params[self.sure_bias].g[0] += pull;
                        M.add(d[i * w ..][0..w], by.w[0..w], pull);
                        M.add(d_m[i * s.rank ..][0..s.rank], by.w[w..], pull);
                        addUp(self.params[self.prior].g[a.prior * s.rank ..][0..s.rank], d_m[i * s.rank ..][0..s.rank]);
                    }
                }
                if (learn) for (part, 0..) |a, i| addUp(self.d_normed[a.row * w ..][0..w], d[i * w ..][0..w]);
            }
            return total;
        }

        /// Which rows are asked, at most `most` in a round or in all; `key`
        /// chooses when there are more. Returns how many, their weights
        /// brought to one in all.
        fn choose(self: *Self, text: *const Text, most: usize, key: u64) []Ask {
            const s = &self.shape;
            const n = text.tokens.len;
            var count: usize = 0;
            var sum: f64 = 0;
            if (s.kind == .dspark) {
                var able: usize = 0;
                for (text.counts[1..]) |c| able += @intFromBool(c);
                const blocks: usize = @min(most / s.block, (self.most_rows / s.block));
                var used: usize = 0;
                for (1..n - 1) |a| {
                    if (used == blocks) break;
                    if (!text.counts[a] or random.unit(key, a) * @as(f64, @floatFromInt(able)) >= 1.2 * @as(f64, @floatFromInt(blocks))) continue;
                    self.anchors[used] = @intCast(a);
                    for (0..s.block) |k| {
                        if (a + k + 1 >= n or !text.counts[a + k]) break;
                        const weight = @exp(-@as(f64, @floatFromInt(k)) / block_decay);
                        self.asks[count] = .{ .row = @intCast(used * s.block + k), .place = @intCast(a + k), .prior = text.tokens[a + k], .word = text.tokens[a + k + 1], .weight = @floatCast(weight) };
                        sum += weight;
                        count += 1;
                    }
                    used += 1;
                }
                self.blocks_now = used;
            } else {
                var weight: f64 = 1;
                for (0..@min(self.rounds, n - 1)) |r| {
                    var able: usize = 0;
                    for (r + 1..n) |p| able += @intFromBool(text.counts[p]);
                    var used: usize = 0;
                    for (r + 1..n) |p| {
                        if (used == most) break;
                        const row = r * (n - 1) + p - r - 1;
                        if (!text.counts[p] or random.unit(key, row) * @as(f64, @floatFromInt(able)) >= 1.2 * @as(f64, @floatFromInt(most))) continue;
                        self.asks[count] = .{ .row = @intCast(row), .place = @intCast(p), .weight = @floatCast(weight) };
                        sum += weight;
                        count += 1;
                        used += 1;
                    }
                    weight *= round_decay;
                }
            }
            const out = self.asks[0..count];
            for (out) |*a| a.weight = @floatCast(a.weight / @max(sum, 1e-12));
            return out;
        }

        /// The mean loss of a text, whose gradients are added to `g` when it
        /// is to learn; null: nothing in it counts.
        pub fn lesson(self: *Self, text: *const Text, most: usize, key: u64, learn: bool) error{Stopped}!?f64 {
            if (text.tokens.len < 3) return null;
            const asked = self.choose(text, most, key);
            if (asked.len == 0) return null;
            if (self.shape.kind == .dspark) {
                try self.blocksUp(text, self.blocks_now);
                const loss = try self.judge(text, asked, self.blocks_now * self.shape.block, learn);
                if (learn) try self.blocksDown(text, self.blocks_now);
                return loss;
            }
            try self.roundsUp(text);
            const loss = try self.judge(text, asked, @min(self.rounds, text.tokens.len - 1) * (text.tokens.len - 1), learn);
            if (learn) try self.roundsDown(text);
            return loss;
        }

        /// The likeliest word of each row in `said`, and its share.
        const Best = struct {
            m: *Self,
            tokens: []u32,
            shares: ?[]f32 = null,
            pub fn run(j: *const Best, i: usize) void {
                const s = &j.m.shape;
                const x = j.m.said[i * s.words ..][0..s.words];
                var best: usize = 0;
                for (x, 0..) |v, at| if (v > x[best]) {
                    best = at;
                };
                j.tokens[i] = if (j.m.ids.len > 0) j.m.ids[best] else @intCast(best);
                const out = j.shares orelse return;
                const top = x[best];
                var sum: f64 = 0;
                for (x) |v| if (v > top - 14) {
                    sum += @exp(@as(f64, v - top));
                };
                out[i] = @floatCast(1 / sum);
            }
        };
        /// For measuring: whether the guess k words ahead (from 0), made when
        /// the word at `t` was the last known, is `says[t + k]`, what the large
        /// model says there. As long as the guesses before it were right, it
        /// has seen what it would see. `right` has `ahead` places for each word
        /// of the text; places that do not count stay false.
        pub fn guessesOf(self: *Self, text: *const Text, says: []const i32, ahead: usize, right: []bool) error{Stopped}!void {
            const s = &self.shape;
            const n = text.tokens.len;
            @memset(right[0 .. n * ahead], false);
            if (n < 3) return;
            if (s.kind != .dspark) {
                try self.roundsUp(text);
                var count: usize = 0;
                for (0..@min(self.rounds, ahead)) |r| for (r + 1..n) |p| {
                    if (says[p] < 0) continue;
                    self.asks[count] = .{ .row = @intCast(r * (n - 1) + p - r - 1), .place = @intCast(p), .word = @intCast((p - r) * ahead + r) };
                    count += 1;
                };
                return self.compare(self.asks[0..count], says, right);
            }
            var at: usize = 1;
            const most = self.most_rows / s.block;
            while (at < n) {
                var count: usize = 0;
                var used: usize = 0;
                while (at < n and used < most) : (at += 1) {
                    if (says[at] < 0) continue;
                    self.anchors[used] = @intCast(at);
                    for (0..@min(ahead, s.block)) |k| {
                        if (at + k >= n or says[at + k] < 0) break;
                        self.asks[count] = .{ .row = @intCast(used * s.block + k), .place = @intCast(at + k), .prior = text.tokens[at + k], .word = @intCast(at * ahead + k) };
                        count += 1;
                    }
                    used += 1;
                }
                if (used == 0) break;
                try self.blocksUp(text, used);
                try self.compare(self.asks[0..count], says, right);
            }
        }
        fn compare(self: *Self, asked: []const Ask, says: []const i32, right: []bool) error{Stopped}!void {
            var first: usize = 0;
            while (first < asked.len) : (first += some_rows) {
                try self.check();
                const part = asked[first..@min(asked.len, first + some_rows)];
                self.say(part);
                var best: [some_rows]u32 = undefined;
                self.pool.each(part.len, &Best{ .m = self, .tokens = &best });
                for (part, best[0..part.len]) |a, b| right[a.word] = says[a.place] == @as(i64, b);
            }
        }

        // ── Beside an answer ────────────────────────────────────────────────

        /// What the head remembers of one conversation.
        pub const Slot = struct {
            keys: [most_layers]Keys = @splat(.{}),
            places: usize = 0,
            /// So many places of the conversation were read.
            known: usize = 0,
            /// The place of the first of them in the conversation: older ones
            /// may be forgotten.
            first: usize = 0,
            /// What the next round begins with; valid behind `read`.
            fed: []F = &.{},

            /// Forgets the older half when there is no room for `n` more and a
            /// few guesses.
            pub fn makeRoom(o: *Slot, s: *const Shape, n: usize) void {
                if (o.known + n + most_ahead + 2 <= o.places) return;
                const few = s.groups * s.head;
                const drop: usize = @min(o.known, @max(o.places / 2, o.known + n + most_ahead + 2 - o.places));
                for (o.keys[0..s.layers]) |*k| for ([_][]F{ k.k, k.v }) |x| std.mem.copyForwards(F, x[0 .. (o.known - drop) * few], x[drop * few .. o.known * few]);
                o.known -= drop;
                o.first += drop;
            }

            pub fn bytes(s: *const Shape, places: usize) usize {
                return (2 * s.layers * places * s.groups * s.head + s.width) * @sizeOf(F);
            }
            /// `room` has `bytes` for so many places; a few of them are for
            /// the guesses.
            pub fn over(s: *const Shape, places: usize, room: []F) Slot {
                const size = places * s.groups * s.head;
                var o: Slot = .{ .places = places, .fed = room[2 * s.layers * size ..][0..s.width] };
                for (0..s.layers) |i| o.keys[i] = .{ .k = room[2 * i * size ..][0..size], .v = room[(2 * i + 1) * size ..][0..size] };
                return o;
            }
        };
        /// The next places of the conversation: what the large model made of
        /// them, and the word behind each. The same places may be given again
        /// after `slot.known` was set back.
        pub fn read(self: *Self, slot: *Slot, taps: []const F, next: []const u32) void {
            const s = &self.shape;
            const w = s.width;
            const wide = if (s.kind == .mtp) w else s.taps * w;
            var done: usize = 0;
            while (done < next.len) {
                const n: usize = @min(next.len - done, self.most_rows);
                const at = slot.known;
                std.debug.assert(at + n <= slot.places);
                for (self.spots[at..][0..n], slot.first + at..) |*x, i| x.* = @intCast(i);
                if (s.kind == .dspark) {
                    self.contextUp(taps[done * wide ..], n);
                    for (0..s.layers) |i| self.keysFrom(&self.layers[i], &self.work[i], slot.keys[i], self.context, at, n);
                } else {
                    for (0..n) |i| {
                        self.wordInto(next[done + i], i);
                        self.views[i] = .{ .end = @intCast(at + i + 1) };
                    }
                    self.enter(0, n, taps[done * wide ..], true);
                    self.layerUp(0, 0, n, slot.keys[0], at);
                    self.normRows(n, w, self.work[0].made, w, self.last, self.normed, w);
                    @memcpy(slot.fed, self.fedOn()[(n - 1) * w ..][0..w]);
                    if (n > 1) @memcpy(self.normed[0..w], self.normed[(n - 1) * w ..][0..w]);
                }
                slot.known += n;
                done += n;
            }
        }
        /// Guesses the words behind `token`, the last one, right after `read`.
        /// Stops before one whose share is below `least`. Returns how many.
        pub fn guess(self: *Self, slot: *Slot, token: u32, least: f32, out: []u32, shares: []f32) usize {
            const s = &self.shape;
            const w = s.width;
            const at = slot.known;
            if (at == 0 or at + out.len + 1 >= slot.places) return 0;
            if (s.kind == .dspark) {
                const b = s.block;
                for (0..b) |k| {
                    self.wordInto(if (k == 0) token else s.mask, k);
                    self.spots[at + k] = @intCast(slot.first + at + k);
                    self.views[k] = .{ .end = @intCast(at + b) };
                }
                for (0..s.layers) |i| {
                    const from = if (i == 0) self.embeds else self.work[i - 1].made;
                    if (from.ptr != self.work[i].x.ptr) @memcpy(self.work[i].x[0 .. b * w], from[0 .. b * w]);
                    self.layerUp(i, 0, b, slot.keys[i], at);
                }
                self.normRows(b, w, self.work[s.layers - 1].made, w, self.last, self.normed, w);
                // The scores of all come at once; what the word before adds,
                // one after the other.
                const n: usize = @min(b, out.len);
                var asked: [most_ahead]Ask = undefined;
                for (asked[0..n], 0..) |*a, k| a.* = .{ .row = @intCast(k), .place = 0 };
                self.sayPlain(asked[0..n]);
                for (0..n) |k| {
                    self.know(k, if (k == 0) token else out[k - 1]);
                    self.addPrior(k, 1);
                    (Best{ .m = self, .tokens = out }).run(k);
                    shares[k] = @floatCast(1 / (1 + @exp(-self.sureness(k))));
                    if (shares[k] < least) return k;
                }
                return n;
            }
            for (0..out.len) |k| {
                self.say(&.{.{ .row = 0, .place = 0 }});
                (Best{ .m = self, .tokens = out[k..], .shares = shares[k..] }).run(0);
                if (shares[k] < least) return k;
                if (k + 1 == out.len) break;
                self.wordInto(out[k], 0);
                self.spots[at + k] = @intCast(slot.first + at + k);
                self.views[0] = .{ .end = @intCast(at + k + 1) };
                self.enter(0, 1, slot.fed, false);
                self.layerUp(0, 0, 1, slot.keys[0], at + k);
                self.normRows(1, w, self.work[0].made, w, self.last, self.normed, w);
                @memcpy(slot.fed, self.fedOn()[0..w]);
            }
            return out.len;
        }
    };
}

const Try = struct {
    memory: Memory = .{},
    pool: Pool = .{},
    head: Head(f64) = undefined,
    text: Head(f64).Text = undefined,
    tokens: [10]u32 = .{ 3, 1, 4, 1, 5, 9, 2, 6, 5, 3 },

    const vocab = 11;
    const ids = [_]u32{ 1, 2, 3, 5, 6, 9, 10 };
    fn noise(t: *Try, n: usize, key: u64, size: f64) ![]f64 {
        const out = try t.memory.take(f64, n);
        for (out, 0..) |*x, i| x.* = size * (2 * random.unit(key, i) - 1);
        return out;
    }
    fn begin(t: *Try, kind: Kind, qk_norm: bool, gated: bool) !void {
        try t.pool.start(3);
        const shape: Shape = .{
            .kind = kind,
            .width = 12,
            .layers = if (kind == .dspark) 2 else 1,
            .heads = 4,
            .groups = 2,
            .head = 6,
            .inner = 10,
            .eps = 1e-6,
            .qk_norm = qk_norm,
            .gated = gated,
            .taps = if (kind == .mtp) 1 else 3,
            .words = if (kind == .eagle3) ids.len else vocab,
            .vocab = vocab,
            .rank = if (kind == .dspark) 3 else 0,
            .block = 3,
            .mask = 7,
            .out_gain = 1.5,
        };
        const n = t.tokens.len;
        t.head = .{
            .shape = shape,
            .pool = &t.pool,
            .table = .of((try t.noise(vocab * 12, 1, 1)).ptr, 12),
            .big_out = .of((try t.noise(shape.words * 12, 2, 1)).ptr, 12),
            .ids = if (kind == .eagle3) &ids else &.{},
            // Only some of a head's pairs turn.
            .turns = &.{ 1, 0.1 },
        };
        try t.head.make(&t.memory, 5);
        for (t.head.params, 0..) |*p, i| {
            p.g = try t.memory.take(f64, p.w.len);
            for (p.w, 0..) |*x, j| x.* += 0.5 * (2 * random.unit(100 + i, j) - 1);
        }
        try t.head.prepare(&t.memory, 3 * n, 5 * n, 2 * n, 3, true);
        const counts = try t.memory.take(bool, n);
        for (counts, 0..) |*c, i| c.* = i > 1 and i + 1 < n;
        t.text = .{ .tokens = &t.tokens, .taps = try t.noise(n * shape.taps * 12, 3, 2), .last = try t.noise(n * 12, 4, 1), .counts = counts };
    }
    fn end(t: *Try) void {
        t.pool.stop();
        t.memory.close();
    }
};
test "heads that guess ahead: every gradient against small steps" {
    const S = struct {
        var held: [512]f64 = undefined;
        var t: Try = undefined;
    };
    const t = &S.t;
    for ([_]Kind{ .eagle3, .mtp, .dspark, .eagle3, .mtp }, 0..) |kind, which| {
        t.* = .{};
        try t.begin(kind, which > 0, kind == .mtp);
        defer t.end();
        const head = &t.head;
        for (head.params) |*p| @memset(p.g, 0);
        head.held = &S.held;
        const loss = (try head.lesson(&t.text, 100, 7, true)).?;
        try std.testing.expect(std.math.isFinite(loss) and loss > 0);
        const step = 1e-5;
        for (head.params) |*p| {
            var moved = false;
            for (0..@min(p.w.len, 12)) |i| {
                const at = i * (p.w.len / @min(p.w.len, 12));
                const was = p.w[at];
                p.w[at] = was + step;
                const up = (try head.lesson(&t.text, 100, 7, false)).?;
                p.w[at] = was - step;
                const down = (try head.lesson(&t.text, 100, 7, false)).?;
                p.w[at] = was;
                const want = (up - down) / (2 * step);
                moved = moved or want != 0;
                if (@abs(want - p.g[at]) > 1e-6 + 1e-5 * @abs(want)) {
                    std.debug.print("{t}: {s}[{d}]: {d} by steps, {d} by the way back\n", .{ kind, p.name, at, want, p.g[at] });
                    return error.WrongGradient;
                }
            }
            if (!moved) {
                std.debug.print("{t}: {s} moves nothing\n", .{ kind, p.name });
                return error.NothingMoves;
            }
        }
    }
}
test "heads that guess ahead: beside an answer as in a whole text" {
    const S = struct {
        var t: Try = undefined;
    };
    const t = &S.t;
    const H = Head(f64);
    for ([_]Kind{ .eagle3, .mtp, .dspark }) |kind| {
        t.* = .{};
        try t.begin(kind, true, kind == .mtp);
        defer t.end();
        const head = &t.head;
        const w = head.shape.width;
        const known = 5;
        var slot = H.Slot.over(&head.shape, 20, try t.memory.take(f64, H.Slot.bytes(&head.shape, 20) / @sizeOf(f64)));
        const line = head.shape.taps * w;
        // In two parts, with one place read twice.
        head.read(&slot, t.text.taps[0 .. 3 * line], t.tokens[1..4]);
        slot.known = 2;
        head.read(&slot, t.text.taps[2 * line .. known * line], t.tokens[3 .. known + 1]);
        try std.testing.expectEqual(known, slot.known);
        var out: [3]u32 = undefined;
        var shares: [3]f32 = undefined;
        try std.testing.expectEqual(3, head.guess(&slot, t.tokens[known], 0, &out, &shares));
        for (shares) |x| try std.testing.expect(x > 0 and x <= 1);
        // The text goes on as it was guessed: then every guess is right.
        @memcpy(t.tokens[known + 1 ..][0..3], &out);
        var says: [10]i32 = @splat(-1);
        for (out, known..) |x, i| says[i] = @intCast(x);
        var right: [30]bool = undefined;
        try head.guessesOf(&t.text, &says, 3, &right);
        for (0..3) |k| try std.testing.expect(right[known * 3 + k]);
        // Not from the start on, it stops before a guess that is not sure.
        try std.testing.expectEqual(0, head.guess(&slot, t.tokens[known], 1.1, &out, &shares));
    }
}
test "heads that guess ahead: they learn what a text says" {
    const S = struct {
        var t: Try = undefined;
    };
    const t = &S.t;
    for ([_]Kind{ .eagle3, .mtp, .dspark }) |kind| {
        t.* = .{};
        try t.begin(kind, true, false);
        defer t.end();
        const head = &t.head;
        const first = (try head.lesson(&t.text, 100, 7, false)).?;
        var last = first;
        for (0..60) |_| {
            for (head.params) |*p| @memset(p.g, 0);
            last = (try head.lesson(&t.text, 100, 7, true)).?;
            // Straight down, a short way.
            for (head.params) |*p| {
                const length = @sqrt(blk: {
                    var sum: f64 = 0;
                    for (p.g) |x| sum += x * x;
                    break :blk sum;
                });
                for (p.w, p.g) |*x, g| x.* -= 0.03 * g / @max(length, 1);
            }
        }
        try std.testing.expect(last < first);
    }
}
