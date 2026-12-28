//! Z-Image's transformer and its way back, by hand: a noisy picture, a time
//! and the numbers of a caption to the direction from the noise to the
//! picture, and from a pull on that direction to the gradients of adapters. All
//! stored weights stay as they are.
//!
//! The way there is that of `src/image_gen/transformer.sig`. A block is a
//! layer of a language model with four things more: every token sees all
//! others, places have three axes, what a half gives is normed before it is
//! added, and the time makes each norm's gain larger or smaller. All that the
//! time does to a block ends up in its four gains, so the way back needs to
//! know nothing of it.
const std = @import("std");
const kernels = @import("tts_kokoro").kernels;
const Pool = @import("task_pool").Pool;
const matrix = @import("matrix.sig");
const model = @import("model.sig");
const random = @import("random.sig");
const Memory = @import("memory.sig").Memory;
const no_param = model.no_param;

/// Queries, keys, values, what attention gives; then of the feed-forward half
/// the gate, the way down and the way up, as the files count them.
pub const Module = enum(u8) { q, k, v, out, w1, w2, w3 };
pub const module_count = std.enums.values(Module).len;

pub const Shape = struct {
    width: usize = 3840,
    heads: usize = 30,
    inner: usize = 10240,
    /// Numbers of a head that tell an axis' place: time, row, column.
    axes: [3]usize = .{ 32, 48, 48 },
    /// Blocks only for the picture, as many only for the caption, and those
    /// for both.
    refiners: usize = 2,
    main: usize = 30,
    /// Numbers of a token of the picture, and of a word.
    patch: usize = 64,
    word_width: usize = 2560,
    time_width: usize = 256,
    time_middle: usize = 1024,
    /// Tokens come in groups of this many.
    group: usize = 32,
    theta: f64 = 256,
    eps: f64 = 1e-5,

    pub fn head(s: *const Shape) usize {
        return s.width / s.heads;
    }
    pub fn blocks(s: *const Shape) usize {
        return 2 * s.refiners + s.main;
    }
    pub fn padded(s: *const Shape, n: usize) usize {
        return std.mem.alignForward(usize, n, s.group);
    }
};
pub const How = struct {
    dropout: f64 = 0,
    /// Tells the random numbers of this picture from all others.
    key: u64 = 0,
};

pub fn Model(comptime F: type) type {
    const M = matrix.Matrix(F);
    const Rows = matrix.Rows(F);
    return struct {
        const Self = @This();
        pub const Error = error{ NotEnoughMemory, Stopped };

        pub const Linear = struct {
            out: usize = 0,
            in: usize = 0,
            weight: Rows = undefined,
            /// Adapter: a is rank x in, b is out x rank.
            a: u32 = no_param,
            b: u32 = no_param,
        };
        pub const Block = struct {
            linear: [module_count]Linear = @splat(.{}),
            q: []const F = &.{},
            k: []const F = &.{},
            /// Before attention, after it, before the other half, after that.
            norms: [4][]const F = @splat(&.{}),
            /// From the time to scale, gate, scale, gate. The caption's own
            /// blocks have none.
            turn: ?Plain = null,
        };
        /// y = x through a matrix, and something added.
        pub const Plain = struct { weight: Rows, bias: []const F };
        /// One picture with its caption.
        pub const Item = struct {
            /// Only a model of clips has more; see film_model.sig.
            frames: usize = 1,
            /// In tokens.
            high: usize,
            wide: usize,
            /// [high * wide][patch]
            x: []const F,
            /// [any][word_width]
            words: []const F,
            /// 0 for noise, 1 for the finished picture.
            time: f64,
        };

        shape: Shape,
        pool: *Pool,
        isa: kernels.Isa = .portable,
        /// The picture's own, the caption's own, then those for both.
        blocks: []Block = &.{},
        picture_in: Plain = undefined,
        picture_pad: []const F = &.{},
        word_gain: []const F = &.{},
        words_in: Plain = undefined,
        word_pad: []const F = &.{},
        time_in: [2]Plain = undefined,
        last_turn: Plain = undefined,
        last: Plain = undefined,

        params: []model.Param(F) = &.{},
        /// Of an adapter: alpha over rank, or over its root.
        scale: F = 1,
        rank: usize = 0,
        /// False: as if there was no adapter.
        adapted: bool = true,
        /// Asked between blocks; true ends the pass with error.Stopped.
        stop: ?struct { context: *anyopaque, ask: *const fn (*anyopaque) bool } = null,
        /// Is shown every step within a block, to compare it.
        watch: ?struct { context: *anyopaque, see: *const fn (*anyopaque, []const u8, []const F) void } = null,

        // What the last way there was about: tokens of the picture, the same
        // in whole groups, and words in whole groups.
        tokens: usize = 0,
        picture: usize = 0,
        words: usize = 0,

        most_picture: usize = 0,
        most_words: usize = 0,
        /// Input of every block, and the last output.
        inputs: [][]F = &.{},
        end: []F = &.{},
        out: []F = &.{},
        /// Of every block: its norms' gains with what the time does to them.
        gains: [][4][]F = &.{},
        turned: []F = &.{},
        last_scale: []F = &.{},
        said: []F = &.{},
        cos: []F = &.{},
        sin: []F = &.{},
        w: Work = .{},
        d_x: []F = &.{},
        d_y: []F = &.{},
        d_o: []F = &.{},
        d_words: []F = &.{},
        d_seen: []F = &.{},
        d_heads: [3][]F = @splat(&.{}),
        d_inner: [3][]F = @splat(&.{}),
        rank_room: []F = &.{},
        dropped: []F = &.{},

        /// What a block keeps for its way back. There is one: on the way back
        /// each block but the last goes there once more.
        const Work = struct {
            h: []F = &.{},
            q0: []F = &.{},
            k0: []F = &.{},
            q: []F = &.{},
            k: []F = &.{},
            v: []F = &.{},
            seen: []F = &.{},
            o: []F = &.{},
            mid: []F = &.{},
            h2: []F = &.{},
            g: []F = &.{},
            u: []F = &.{},
            z: []F = &.{},
            o2: []F = &.{},
            ranks: [module_count][]F = @splat(&.{}),
        };

        /// Most tokens that block `l` sees.
        pub fn mostOf(m: *const Self, l: usize) usize {
            const r = m.shape.refiners;
            return if (l < r) m.most_picture else if (l < 2 * r) m.most_words else m.most_picture + m.most_words;
        }
        /// Room for `begin` alone, for pictures of so many tokens with so many
        /// words: the blocks then run elsewhere.
        pub fn prepareStart(m: *Self, memory: *Memory, tokens: usize, words: usize) Error!void {
            const s = &m.shape;
            m.isa = .detect();
            m.most_picture = s.padded(tokens);
            m.most_words = s.padded(words);
            const n = m.most_picture + m.most_words;
            m.inputs = try memory.take([]F, s.blocks());
            m.gains = try memory.take([4][]F, s.blocks());
            for (m.gains, m.blocks) |*gains, *b| for (gains, b.norms) |*g, own| {
                g.* = try memory.take(F, s.width);
                @memcpy(g.*, own);
            };
            for ([_]usize{ 0, s.refiners }) |l| m.inputs[l] = try memory.take(F, s.width * m.mostOf(l));
            m.out = try memory.take(F, m.most_picture * s.patch);
            m.turned = try memory.take(F, 4 * s.width);
            m.last_scale = try memory.take(F, s.width);
            m.said = try memory.take(F, m.most_words * s.word_width);
            m.cos = try memory.take(F, n * s.head() / 2);
            m.sin = try memory.take(F, n * s.head() / 2);
            m.d_y = try memory.take(F, 2 * s.time_width + s.time_middle);
        }
        /// The same for the whole way. `learns` false: only the way there.
        pub fn prepare(m: *Self, memory: *Memory, tokens: usize, words: usize, learns: bool, dropout: bool) Error!void {
            const s = &m.shape;
            try m.prepareStart(memory, tokens, words);
            const n = m.most_picture + m.most_words;
            for (m.inputs, 0..) |*x, l| if (x.len == 0) {
                x.* = try memory.take(F, s.width * m.mostOf(l));
            };
            m.end = try memory.take(F, n * s.width);
            inline for (.{ "h", "q0", "k0", "q", "k", "v", "seen", "o", "mid", "h2", "o2" }) |name| @field(m.w, name) = try memory.take(F, n * s.width);
            inline for (.{ "g", "u", "z" }) |name| @field(m.w, name) = try memory.take(F, n * s.inner);
            for (&m.w.ranks) |*r| r.* = try memory.take(F, n * m.rank);
            if (dropout) m.dropped = try memory.take(F, n * @max(s.width, s.inner));
            // The pull on what a block gives is also where a block that goes
            // there again puts it.
            m.d_y = try memory.take(F, @max(n * s.width, m.d_y.len));
            if (!learns) return;
            inline for (.{ "d_x", "d_o", "d_seen" }) |name| @field(m, name) = try memory.take(F, n * s.width);
            m.d_words = try memory.take(F, m.most_words * s.width);
            for (&m.d_heads) |*d| d.* = try memory.take(F, n * s.width);
            for (&m.d_inner) |*d| d.* = try memory.take(F, n * s.inner);
            m.rank_room = try memory.take(F, n * m.rank);
        }

        // ── Shared parts ────────────────────────────────────────────────────

        /// `context.run(row)` for each of `n` rows, a few to a part.
        fn each(m: *Self, n: usize, context: anytype) void {
            const Context = @TypeOf(context);
            const By = struct {
                c: Context,
                n: usize,
                pub fn run(b: *const @This(), part: usize) void {
                    for (part * 8..@min(b.n, part * 8 + 8)) |i| b.c.run(i);
                }
            };
            m.pool.each((n + 7) / 8, &By{ .c = context, .n = n });
        }
        fn product(m: *Self, p: M.Product) void {
            p.run(m.isa, m.pool);
        }
        fn plain(m: *Self, p: *const Plain, x: []const F, y: []F, in: usize, out: usize, n: usize) void {
            @memset(y[0 .. n * out], 0);
            m.product(.{ .rows = n, .cols = out, .depth = in, .a = x.ptr, .a_stride = in, .b = p.weight, .b_turned = true, .c = y.ptr, .c_stride = out });
            for (0..n) |t| M.add(y[t * out ..][0..out], p.bias, 1);
        }
        const Drop = struct {
            from: [*]const F,
            to: [*]F,
            cols: usize,
            share: f64,
            key: u64,
            add: bool = false,
            pub fn run(d: *const Drop, row: usize) void {
                const keep: F = @floatCast(1 / (1 - d.share));
                const limit: u64 = @intFromFloat(d.share * 0x1p64);
                const from = d.from[row * d.cols ..][0..d.cols];
                for (d.to[row * d.cols ..][0..d.cols], from, row * d.cols..) |*o, x, at| {
                    const v = if (random.mix(d.key, at) < limit) 0 else x * keep;
                    o.* = if (d.add) o.* + v else v;
                }
            }
        };
        pub fn dropKey(key: u64, l: usize, module: Module) u64 {
            return random.mix(key, l * 16 + @backingInt(module) + 1);
        }
        fn droppedOf(m: *Self, l: usize, module: Module, x: []const F, in: usize, n: usize, how: *const How) []const F {
            if (how.dropout == 0) return x;
            m.each(n, &Drop{ .from = x.ptr, .to = m.dropped.ptr, .cols = in, .share = how.dropout, .key = dropKey(how.key, l, module) });
            return m.dropped;
        }
        fn there(m: *Self, l: usize, module: Module, x: []const F, y: []F, n: usize, how: *const How) void {
            const at = &m.blocks[l].linear[@backingInt(module)];
            @memset(y[0 .. n * at.out], 0);
            m.product(.{ .rows = n, .cols = at.out, .depth = at.in, .a = x.ptr, .a_stride = at.in, .b = at.weight, .b_turned = true, .c = y.ptr, .c_stride = at.out });
            if (at.a == no_param or !m.adapted) return;
            const r = m.rank;
            const ranks = m.w.ranks[@backingInt(module)];
            const from = m.droppedOf(l, module, x, at.in, n, how);
            @memset(ranks[0 .. n * r], 0);
            m.product(.{ .rows = n, .cols = r, .depth = at.in, .a = from.ptr, .a_stride = at.in, .b = .of(m.params[at.a].w.ptr, at.in), .b_turned = true, .c = ranks.ptr, .c_stride = r });
            m.product(.{ .rows = n, .cols = at.out, .depth = r, .scale = m.scale, .a = ranks.ptr, .a_stride = r, .b = .of(m.params[at.b].w.ptr, r), .b_turned = true, .c = y.ptr, .c_stride = at.out });
        }
        /// dx += the pull through the matrix; the adapter's gradients as well.
        fn back(m: *Self, l: usize, module: Module, x: []const F, dy: []const F, dx: []F, n: usize, how: *const How) void {
            const at = &m.blocks[l].linear[@backingInt(module)];
            m.product(.{ .rows = n, .cols = at.in, .depth = at.out, .a = dy.ptr, .a_stride = at.out, .b = at.weight, .c = dx.ptr, .c_stride = at.in });
            if (at.a == no_param) return;
            const r = m.rank;
            const ranks = m.w.ranks[@backingInt(module)];
            const a = &m.params[at.a];
            const b = &m.params[at.b];
            const d = m.rank_room[0 .. n * r];
            @memset(d, 0);
            m.product(.{ .rows = n, .cols = r, .depth = at.out, .scale = m.scale, .a = dy.ptr, .a_stride = at.out, .b = .of(b.w.ptr, r), .c = d.ptr, .c_stride = r });
            m.product(.{ .rows = at.out, .cols = r, .depth = n, .scale = m.scale, .a = dy.ptr, .a_stride = at.out, .a_turned = true, .b = .of(ranks.ptr, r), .c = b.g.ptr, .c_stride = r });
            const from = m.droppedOf(l, module, x, at.in, n, how);
            m.product(.{ .rows = r, .cols = at.in, .depth = n, .a = d.ptr, .a_stride = r, .a_turned = true, .b = .of(from.ptr, at.in), .c = a.g.ptr, .c_stride = at.in });
            const drops = how.dropout != 0;
            if (drops) @memset(m.dropped[0 .. n * at.in], 0);
            m.product(.{ .rows = n, .cols = at.in, .depth = r, .a = d.ptr, .a_stride = r, .b = .of(a.w.ptr, at.in), .c = if (drops) m.dropped.ptr else dx.ptr, .c_stride = at.in });
            if (drops) m.each(n, &Drop{ .from = m.dropped.ptr, .to = dx.ptr, .cols = at.in, .share = how.dropout, .key = dropKey(how.key, l, module), .add = true });
        }

        /// y = plus + x normed.
        const NormRows = struct {
            x: []const F,
            gain: []const F,
            eps: F,
            y: []F,
            plus: ?[]const F = null,
            pub fn run(s: *const NormRows, i: usize) void {
                const n = s.gain.len;
                const y = s.y[i * n ..][0..n];
                M.norm(s.x[i * n ..][0..n], s.gain, s.eps, y);
                if (s.plus) |p| M.add(y, p[i * n ..][0..n], 1);
            }
        };
        /// dx += the pull through the norm.
        const NormBack = struct {
            x: []const F,
            gain: []const F,
            eps: F,
            dy: []const F,
            dx: []F,
            pub fn run(s: *const NormBack, i: usize) void {
                const n = s.gain.len;
                M.normBack(s.x[i * n ..][0..n], s.gain, s.eps, s.dy[i * n ..][0..n], s.dx[i * n ..][0..n], null);
            }
        };
        fn norm(m: *Self, x: []const F, gain: []const F, y: []F, plus: ?[]const F, rows: usize) void {
            m.each(rows, &NormRows{ .x = x, .gain = gain, .eps = @floatCast(m.shape.eps), .y = y, .plus = plus });
        }
        fn normBack(m: *Self, x: []const F, gain: []const F, dy: []const F, dx: []F, rows: usize) void {
            m.each(rows, &NormBack{ .x = x, .gain = gain, .eps = @floatCast(m.shape.eps), .dy = dy, .dx = dx });
        }

        /// Turns the pairs of each head by the token's place; back with `way` -1.
        const Turn = struct {
            m: *const Self,
            x: []F,
            /// The block's first token among all.
            first: usize,
            way: F,
            pub fn run(s: *const Turn, t: usize) void {
                const h = s.m.shape.head();
                const at = (s.first + t) * h / 2;
                for (0..s.m.shape.heads) |k| {
                    const x = s.x[(t * s.m.shape.heads + k) * h ..][0..h];
                    for (0..h / 2, s.m.cos[at..][0 .. h / 2], s.m.sin[at..][0 .. h / 2]) |i, c, n| {
                        const a = x[2 * i];
                        const b = x[2 * i + 1];
                        x[2 * i] = a * c - b * n * s.way;
                        x[2 * i + 1] = b * c + a * n * s.way;
                    }
                }
            }
        };
        const GateRows = struct {
            m: *Self,
            back: bool = false,
            pub fn run(s: *const GateRows, i: usize) void {
                const n = s.m.shape.inner;
                const at = i * n;
                const w = &s.m.w;
                const d = &s.m.d_inner;
                if (s.back) M.gateBack(w.g[at..][0..n], w.u[at..][0..n], d[2][at..][0..n], d[0][at..][0..n], d[1][at..][0..n]) else M.gate(w.g[at..][0..n], w.u[at..][0..n], w.z[at..][0..n]);
            }
        };

        /// A head of attention: every token looks at all. With `back` from
        /// d_seen to d_heads.
        const Look = struct {
            m: *Self,
            n: usize,
            back: bool = false,

            const room = (1 << 20) / @sizeOf(F);
            pub fn run(s: *const Look, head: usize) void {
                const m = s.m;
                const h = m.shape.head();
                const line = m.shape.width;
                const n = s.n;
                const own = head * h;
                const root: F = @floatCast(1 / @sqrt(@as(f64, @floatFromInt(h))));
                const q = m.w.q[own..].ptr;
                const k = m.w.k[own..].ptr;
                const v = m.w.v[own..].ptr;
                var scores: [room]F align(64) = undefined;
                const high = std.math.clamp(room / n, 1, 64);
                var first: usize = 0;
                while (first < n) : (first += high) {
                    const count: usize = @min(high, n - first);
                    @memset(scores[0 .. count * n], 0);
                    (M.Product{ .rows = count, .cols = n, .depth = h, .scale = root, .a = q + first * line, .a_stride = line, .b = .of(k, line), .b_turned = true, .c = &scores, .c_stride = n }).range(m.isa, 0, count, 0, n);
                    for (0..count) |i| _ = M.softmax(scores[i * n ..][0..n]);
                    if (!s.back) {
                        const y = m.w.seen[first * line + own ..].ptr;
                        for (0..count) |i| @memset((y + i * line)[0..h], 0);
                        (M.Product{ .rows = count, .cols = h, .depth = n, .a = &scores, .a_stride = n, .b = .of(v, line), .c = y, .c_stride = line }).range(m.isa, 0, count, 0, h);
                        continue;
                    }
                    const d = m.d_seen[first * line + own ..].ptr;
                    (M.Product{ .rows = n, .cols = h, .depth = count, .a = &scores, .a_stride = n, .a_turned = true, .b = .of(d, line), .c = m.d_heads[2][own..].ptr, .c_stride = line }).range(m.isa, 0, n, 0, h);
                    var pull: [room]F align(64) = undefined;
                    @memset(pull[0 .. count * n], 0);
                    (M.Product{ .rows = count, .cols = n, .depth = h, .a = d, .a_stride = line, .b = .of(v, line), .b_turned = true, .c = &pull, .c_stride = n }).range(m.isa, 0, count, 0, n);
                    for (0..count) |i| {
                        const p = scores[i * n ..][0..n];
                        const g = pull[i * n ..][0..n];
                        const mean: F = @floatCast(M.sumProduct(p, g));
                        for (g, p) |*o, x| o.* = (o.* - mean) * x;
                    }
                    (M.Product{ .rows = count, .cols = h, .depth = n, .scale = root, .a = &pull, .a_stride = n, .b = .of(k, line), .c = m.d_heads[0][first * line + own ..].ptr, .c_stride = line }).range(m.isa, 0, count, 0, h);
                    (M.Product{ .rows = n, .cols = h, .depth = count, .scale = root, .a = &pull, .a_stride = n, .a_turned = true, .b = .of(q + first * line, line), .c = m.d_heads[1][own..].ptr, .c_stride = line }).range(m.isa, 0, n, 0, h);
                }
            }
        };

        // ── A block ─────────────────────────────────────────────────────────

        /// How many tokens a block sees, and which is the first.
        pub fn span(m: *const Self, l: usize) struct { n: usize, first: usize } {
            const r = m.shape.refiners;
            if (l < r) return .{ .n = m.picture, .first = 0 };
            if (l < 2 * r) return .{ .n = m.words, .first = m.picture };
            return .{ .n = m.picture + m.words, .first = 0 };
        }
        fn show(m: *Self, name: []const u8, x: []const F) void {
            if (m.watch) |w| w.see(w.context, name, x);
        }
        pub fn blockThere(m: *Self, l: usize, y: []F, how: *const How) void {
            const s = &m.shape;
            const b = &m.blocks[l];
            const w = &m.w;
            const gains = &m.gains[l];
            const at = m.span(l);
            const n = at.n;
            const x = m.inputs[l];
            m.norm(x, gains[0], w.h, null, n);
            m.there(l, .q, w.h, w.q0, n, how);
            m.there(l, .k, w.h, w.k0, n, how);
            m.there(l, .v, w.h, w.v, n, how);
            m.norm(w.q0, b.q, w.q, null, n * s.heads);
            m.norm(w.k0, b.k, w.k, null, n * s.heads);
            for ([_][]F{ w.q, w.k }) |t| m.each(n, &Turn{ .m = m, .x = t, .first = at.first, .way = 1 });
            m.pool.each(s.heads, &Look{ .m = m, .n = n });
            m.there(l, .out, w.seen, w.o, n, how);
            m.norm(w.o, gains[1], w.mid, x, n);
            m.norm(w.mid, gains[2], w.h2, null, n);
            m.there(l, .w1, w.h2, w.g, n, how);
            m.there(l, .w3, w.h2, w.u, n, how);
            m.each(n, &GateRows{ .m = m });
            m.there(l, .w2, w.z, w.o2, n, how);
            m.norm(w.o2, gains[3], y, w.mid, n);
            if (m.watch == null) return;
            const all = n * s.width;
            inline for (.{ "h", "q0", "k0", "q", "k", "v", "seen", "o", "mid", "h2" }) |name| m.show(name, @field(w, name)[0..all]);
            inline for (.{ "g", "u", "z" }) |name| m.show(name, @field(w, name)[0 .. n * s.inner]);
            m.show("o2", w.o2[0..all]);
            m.show("gives", y[0..all]);
        }
        /// d_x holds the pull on what the block gave, and then that on what it
        /// took. `w` is still that of this block.
        pub fn blockBack(m: *Self, l: usize, how: *const How) void {
            const s = &m.shape;
            const b = &m.blocks[l];
            const w = &m.w;
            const gains = &m.gains[l];
            const at = m.span(l);
            const n = at.n;
            const all = n * s.width;
            // The feed-forward half.
            @memset(m.d_o[0..all], 0);
            m.normBack(w.o2, gains[3], m.d_x, m.d_o, n);
            m.show("pull on o2", m.d_o[0..all]);
            @memset(m.d_inner[2][0 .. n * s.inner], 0);
            m.back(l, .w2, w.z, m.d_o, m.d_inner[2], n, how);
            m.show("pull on z", m.d_inner[2][0 .. n * s.inner]);
            m.each(n, &GateRows{ .m = m, .back = true });
            m.show("pull on g", m.d_inner[0][0 .. n * s.inner]);
            m.show("pull on u", m.d_inner[1][0 .. n * s.inner]);
            const dh = m.d_y;
            @memset(dh[0..all], 0);
            m.back(l, .w1, w.h2, m.d_inner[0], dh, n, how);
            m.back(l, .w3, w.h2, m.d_inner[1], dh, n, how);
            m.show("pull on h2", dh[0..all]);
            m.normBack(w.mid, gains[2], dh, m.d_x, n);
            m.show("pull on mid", m.d_x[0..all]);
            // The attention half.
            @memset(m.d_o[0..all], 0);
            m.normBack(w.o, gains[1], m.d_x, m.d_o, n);
            m.show("pull on o", m.d_o[0..all]);
            @memset(m.d_seen[0..all], 0);
            m.back(l, .out, w.seen, m.d_o, m.d_seen, n, how);
            m.show("pull on seen", m.d_seen[0..all]);
            for (m.d_heads) |d| @memset(d[0..all], 0);
            m.pool.each(s.heads, &Look{ .m = m, .n = n, .back = true });
            for (m.d_heads, [_][]const u8{ "pull on q", "pull on k", "pull on v" }) |d, name| m.show(name, d[0..all]);
            @memset(dh[0..all], 0);
            m.back(l, .v, w.h, m.d_heads[2], dh, n, how);
            for ([_]Module{ .q, .k }, m.d_heads[0..2], [_][]const F{ w.q0, w.k0 }, [_][]const F{ b.q, b.k }) |module, d, before, gain| {
                m.each(n, &Turn{ .m = m, .x = d, .first = at.first, .way = -1 });
                // Before the norm: d_o is free again.
                @memset(m.d_o[0..all], 0);
                m.normBack(before, gain, d, m.d_o, n * s.heads);
                m.show(if (module == .q) "pull on q0" else "pull on k0", m.d_o[0..all]);
                m.back(l, module, w.h, m.d_o, dh, n, how);
            }
            m.show("pull on h", dh[0..all]);
            m.normBack(m.inputs[l], gains[0], dh, m.d_x, n);
            m.show("pull on its input", m.d_x[0..all]);
        }

        // ── The whole ───────────────────────────────────────────────────────

        fn check(m: *Self) error{Stopped}!void {
            if (m.stop) |s| if (s.ask(s.context)) return error.Stopped;
        }
        /// Where what block `l` gives is taken up.
        pub fn next(m: *Self, l: usize) []F {
            const r = m.shape.refiners;
            if (l + 1 == m.blocks.len) return m.end;
            if (l + 1 == r) return m.inputs[2 * r];
            if (l + 1 == 2 * r) return m.inputs[2 * r][m.picture * m.shape.width ..];
            return m.inputs[l + 1];
        }
        fn setTime(m: *Self, time: f64) void {
            const s = &m.shape;
            const w = s.time_width;
            // Free before the first block.
            const waves = m.d_y[0..w];
            const between = m.d_y[w..][0..s.time_middle];
            const embedded = m.d_y[w + s.time_middle ..][0..w];
            for (0..w / 2) |i| {
                const power: F = -@as(F, @floatCast(@log(@as(f64, 10000)))) * @as(F, @floatFromInt(i)) / @as(F, @floatFromInt(w / 2));
                const angle = @as(F, @floatCast(time * 1000)) * @exp(power);
                waves[i] = @cos(angle);
                waves[w / 2 + i] = @sin(angle);
            }
            m.plain(&m.time_in[0], waves, between, w, s.time_middle, 1);
            for (between) |*x| x.* = x.* / (1 + @exp(-x.*));
            m.plain(&m.time_in[1], between, embedded, s.time_middle, w, 1);
            for (m.blocks, m.gains) |*b, gains| {
                const turn = b.turn orelse continue;
                m.plain(&turn, embedded, m.turned, w, 4 * s.width, 1);
                for (gains, b.norms, 0..) |to, own, k| {
                    for (to, own, m.turned[k * s.width ..][0..s.width]) |*o, g, x| o.* = g * (if (k % 2 == 0) 1 + x else std.math.tanh(x));
                }
            }
            for (embedded) |*x| x.* = x.* / (1 + @exp(-x.*));
            m.plain(&m.last_turn, embedded, m.last_scale, w, s.width, 1);
            for (m.last_scale) |*x| x.* += 1;
        }
        /// The picture's tokens stand on a grid, behind the last word; words
        /// stand one after the other on the first axis.
        fn setPlaces(m: *Self, wide: usize) void {
            const s = &m.shape;
            var at: usize = 0;
            for (0..m.picture + m.words) |i| {
                const places: [3]usize = if (i < m.tokens) .{ m.words + 1, i / wide, i % wide } else if (i < m.picture) .{ 0, 0, 0 } else .{ i - m.picture + 1, 0, 0 };
                for (places, s.axes) |place, axis| for (0..axis / 2) |k| {
                    const angle = @as(f64, @floatFromInt(place)) / std.math.pow(f64, s.theta, @as(f64, @floatFromInt(2 * k)) / @as(f64, @floatFromInt(axis)));
                    m.cos[at] = @floatCast(@cos(angle));
                    m.sin[at] = @floatCast(@sin(angle));
                    at += 1;
                };
            }
        }

        /// What stands before the first block: `gains`, `last_scale`, the
        /// turns, and the inputs of the first blocks of picture and caption.
        pub fn begin(m: *Self, item: *const Item) void {
            const s = &m.shape;
            const w = s.width;
            const count = item.words.len / s.word_width;
            m.tokens = item.high * item.wide;
            m.picture = s.padded(m.tokens);
            m.words = s.padded(count);
            std.debug.assert(m.tokens > 0 and count > 0 and m.picture <= m.most_picture and m.words <= m.most_words);
            m.setTime(item.time);
            m.setPlaces(item.wide);
            const r = s.refiners;
            const start = m.inputs[0];
            m.plain(&m.picture_in, item.x, start, s.patch, w, m.tokens);
            for (m.tokens..m.picture) |t| @memcpy(start[t * w ..][0..w], m.picture_pad);
            const words = if (r == 0) start[m.picture * w ..] else m.inputs[r];
            m.norm(item.words, m.word_gain, m.said, null, count);
            m.plain(&m.words_in, m.said, words, s.word_width, w, count);
            for (count..m.words) |t| @memcpy(words[t * w ..][0..w], m.word_pad);
        }
        /// From the noise to the picture, [token][patch]; valid until the next
        /// call.
        pub fn see(m: *Self, item: *const Item, how: *const How) error{Stopped}![]const F {
            m.begin(item);
            for (0..m.blocks.len) |l| {
                try m.check();
                m.blockThere(l, m.next(l), how);
            }
            return m.finish();
        }
        /// What stands after the last block.
        pub fn finish(m: *Self) []const F {
            const s = &m.shape;
            const w = s.width;
            m.each(m.tokens, &Centre{ .m = m, .out = m.d_y });
            m.plain(&m.last, m.d_y, m.out, w, s.patch, m.tokens);
            return m.out[0 .. m.tokens * s.patch];
        }
        /// The last norm: around the mean, without a gain of its own.
        const Centre = struct {
            m: *Self,
            /// The way there writes here; the way back, with the pull on it in
            /// `pull`, into d_x.
            out: []F = &.{},
            pull: []const F = &.{},
            pub fn run(c: *const Centre, t: usize) void {
                const w = c.m.shape.width;
                const x = c.m.end[t * w ..][0..w];
                const n: f64 = @floatFromInt(w);
                var sum: f64 = 0;
                for (x) |v| sum += v;
                const mean = sum / n;
                var squares: f64 = 0;
                for (x) |v| squares += (v - mean) * (v - mean);
                const by = 1 / @sqrt(squares / n + 1e-6);
                if (c.pull.len == 0) {
                    for (c.out[t * w ..][0..w], x, c.m.last_scale) |*o, v, g| o.* = @floatCast((v - mean) * by * g);
                    return;
                }
                const pull = c.pull[t * w ..][0..w];
                var total: f64 = 0;
                var along: f64 = 0;
                for (pull, x, c.m.last_scale) |d, v, g| {
                    total += @as(f64, d) * g;
                    along += @as(f64, d) * g * (v - mean);
                }
                for (c.m.d_x[t * w ..][0..w], pull, x, c.m.last_scale) |*o, d, v, g| o.* = @floatCast(by * (@as(f64, d) * g - total / n - (v - mean) * by * by * along / n));
            }
        };

        /// Does block `l`, or one before it, hold an adapter?
        pub fn learnsAt(m: *const Self, l: usize) bool {
            const r = m.shape.refiners;
            const from = if (l >= r and l < 2 * r) r else 0;
            for (m.blocks[from .. l + 1]) |*b| for (&b.linear) |*x| if (x.a != no_param) return true;
            return false;
        }
        /// Adds the gradients that come of this pull on what `see` gave, with
        /// the same item and `how`. After error.Stopped they are of no use.
        pub fn learn(m: *Self, pull: []const F, how: *const How) error{Stopped}!void {
            const w = m.shape.width;
            const r = m.shape.refiners;
            m.beginBack(pull);
            try m.goDown(2 * r, m.blocks.len, how);
            if (r == 0) return;
            // Here the ways of picture and caption part.
            @memcpy(m.d_words[0 .. m.words * w], m.d_x[m.picture * w ..][0 .. m.words * w]);
            try m.goDown(0, r, how);
            @memcpy(m.d_x[0 .. m.words * w], m.d_words[0 .. m.words * w]);
            try m.goDown(r, 2 * r, how);
        }
        /// The pull on what the last block gave, in d_x.
        pub fn beginBack(m: *Self, pull: []const F) void {
            const s = &m.shape;
            const w = s.width;
            std.debug.assert(m.adapted and pull.len == m.tokens * s.patch);
            @memset(m.d_y[0 .. m.tokens * w], 0);
            m.product(.{ .rows = m.tokens, .cols = w, .depth = s.patch, .a = pull.ptr, .a_stride = s.patch, .b = m.last.weight, .c = m.d_y.ptr, .c_stride = w });
            @memset(m.d_x[0 .. (m.picture + m.words) * w], 0);
            m.each(m.tokens, &Centre{ .m = m, .pull = m.d_y });
        }
        fn goDown(m: *Self, from: usize, to: usize, how: *const How) error{Stopped}!void {
            var l = to;
            while (l > from) {
                l -= 1;
                if (!m.learnsAt(l)) return;
                try m.check();
                // The last block's work is still there.
                if (l + 1 < m.blocks.len) m.blockThere(l, m.d_y, how);
                m.blockBack(l, how);
            }
        }
    };
}
