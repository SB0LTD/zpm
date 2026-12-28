//! Wan's transformer (2.2 TI2V 5B) and its way back, by hand: a noisy clip, a
//! time and the numbers of a caption to the direction from the noise to the
//! clip, and from a pull on that direction to the gradients of adapters. All
//! stored weights stay as they are.
//!
//! The way there is that of `src/video_gen/transformer.sig`. A block has three
//! parts: the clip looks at itself, it looks at the caption, and each token is
//! worked on alone. The time makes six rows of a block: a shift, a scale and a
//! gate for the first part and for the last. The way back needs to know
//! nothing else of it.
//!
//! As picture_flow.sig wants it, the direction leads to the clip, and the time
//! is 0 for noise and 1 for the clip; Wan itself counts the other way round.
const std = @import("std");
const kernels = @import("tts_kokoro").kernels;
const Pool = @import("task_pool").Pool;
const matrix = @import("matrix.sig");
const model = @import("model.sig");
const picture_model = @import("picture_model.sig");
const random = @import("random.sig");
const Memory = @import("memory.sig").Memory;
const no_param = model.no_param;

pub const How = picture_model.How;

/// Queries, keys, values and what attention gives, for the clip's look at
/// itself and then for that at the caption; the two halves of the last part.
/// In the order of `src/video_gen/lora.sig`.
pub const Module = enum(u8) { q, k, v, out, cross_q, cross_k, cross_v, cross_out, up, down };
pub const module_count = std.enums.values(Module).len;

pub const Shape = struct {
    width: usize = 3072,
    heads: usize = 24,
    inner: usize = 14336,
    layers: usize = 30,
    /// Numbers of a head that tell an axis' place: time, row, column.
    axes: [3]usize = .{ 44, 42, 42 },
    /// Channels of the latents. A token is 2 by 2 places.
    deep: usize = 48,
    /// Tokens that every caption is filled up to.
    words: usize = 512,
    word_width: usize = 4096,
    time_width: usize = 256,
    theta: f64 = 10000,
    eps: f64 = 1e-6,

    pub fn head(s: *const Shape) usize {
        return s.width / s.heads;
    }
    /// Numbers of a token.
    pub fn patch(s: *const Shape) usize {
        return 4 * s.deep;
    }
    pub fn size(s: *const Shape, module: Module) struct { out: usize, in: usize } {
        return switch (module) {
            .up => .{ .out = s.inner, .in = s.width },
            .down => .{ .out = s.width, .in = s.inner },
            else => .{ .out = s.width, .in = s.width },
        };
    }
};

pub fn dropKey(key: u64, l: usize, module: Module) u64 {
    return random.mix(key, l * 16 + @backingInt(module) + 1);
}

/// 2 sqrt(2 / pi), and the share of the cube: GELU by tanh is x sigmoid(steep
/// (x + cube x^3)).
pub const steep = 1.5957691216057308;
pub const cube = 0.044715;

pub fn Model(comptime F: type) type {
    const M = matrix.Matrix(F);
    return struct {
        const Self = @This();
        pub const Error = error{ NotEnoughMemory, Stopped };
        pub const Linear = picture_model.Model(F).Linear;
        pub const Plain = picture_model.Model(F).Plain;
        pub const Block = struct {
            linear: [module_count]Linear = @splat(.{}),
            bias: [module_count][]const F = @splat(&.{}),
            /// For the clip's queries and keys, then for those of the look at
            /// the caption.
            gains: [4][]const F = @splat(&.{}),
            /// What the norm before the look at the caption is multiplied by,
            /// and what is added to it.
            scale: []const F = &.{},
            shift: []const F = &.{},
            /// Six rows; the time adds its own.
            table: []const F = &.{},
        };
        /// One clip with its caption.
        pub const Item = struct {
            /// In tokens; a frame of the latents is up to four pictures.
            frames: usize = 1,
            high: usize,
            wide: usize,
            /// [frame][row][column][2][2][channel]
            x: []const F,
            /// [any][word_width]
            words: []const F,
            /// 0 for noise, 1 for the finished clip.
            time: f64,
        };

        shape: Shape,
        pool: *Pool,
        isa: kernels.Isa = .portable,
        blocks: []Block = &.{},
        /// Takes a token as [channel][2][2].
        clip_in: Plain = undefined,
        text_in: [2]Plain = undefined,
        time_in: [2]Plain = undefined,
        time_six: Plain = undefined,
        /// Two rows: shift and scale before the last matrix.
        last_table: []const F = &.{},
        last: Plain = undefined,

        params: []model.Param(F) = &.{},
        /// Of an adapter: alpha over rank.
        scale: F = 1,
        rank: usize = 0,
        /// False: as if there was no adapter.
        adapted: bool = true,
        /// Asked between blocks; true ends the pass with error.Stopped.
        stop: ?struct { context: *anyopaque, ask: *const fn (*anyopaque) bool } = null,

        /// Of the last way there.
        tokens: usize = 0,
        most: usize = 0,
        /// Input of every block, and the last output.
        inputs: [][]F = &.{},
        end: []F = &.{},
        out: []F = &.{},
        /// Of every block its six rows with what the time adds; 1 is in the scales.
        six: [][]F = &.{},
        last_shift: []F = &.{},
        last_scale: []F = &.{},
        /// The caption as the blocks see it: [words][width].
        said: []F = &.{},
        between: []F = &.{},
        arranged: []F = &.{},
        cos: []F = &.{},
        sin: []F = &.{},
        w: Work = .{},
        d_x: []F = &.{},
        d_y: []F = &.{},
        d_o: []F = &.{},
        d_seen: []F = &.{},
        /// Pulls on queries, keys and values.
        d_heads: [3][]F = @splat(&.{}),
        d_inner: []F = &.{},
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
            mid: []F = &.{},
            h2: []F = &.{},
            ask0: []F = &.{},
            ask: []F = &.{},
            heard: []F = &.{},
            mid2: []F = &.{},
            h3: []F = &.{},
            o: []F = &.{},
            // Of the caption: [words][width].
            key0: []F = &.{},
            key: []F = &.{},
            value: []F = &.{},
            g: []F = &.{},
            z: []F = &.{},
            ranks: [module_count][]F = @splat(&.{}),
        };

        /// Room for `begin` alone, for clips of so many tokens: the blocks
        /// then run elsewhere.
        pub fn prepareStart(m: *Self, memory: *Memory, tokens: usize) Error!void {
            const s = &m.shape;
            m.isa = .detect();
            m.most = tokens;
            m.inputs = try memory.take([]F, s.layers);
            m.inputs[0] = try memory.take(F, tokens * s.width);
            m.six = try memory.take([]F, s.layers);
            for (m.six) |*x| x.* = try memory.take(F, 6 * s.width);
            m.last_shift = try memory.take(F, s.width);
            m.last_scale = try memory.take(F, s.width);
            m.said = try memory.take(F, s.words * s.width);
            m.between = try memory.take(F, @max(s.words, 8) * s.width);
            m.arranged = try memory.take(F, tokens * s.patch());
            m.out = try memory.take(F, tokens * s.patch());
            m.cos = try memory.take(F, tokens * s.head() / 2);
            m.sin = try memory.take(F, tokens * s.head() / 2);
        }
        /// The same for the whole way. `learns` false: only the way there.
        pub fn prepare(m: *Self, memory: *Memory, tokens: usize, learns: bool, dropout: bool) Error!void {
            const s = &m.shape;
            try m.prepareStart(memory, tokens);
            const all = tokens * s.width;
            for (m.inputs[1..]) |*x| x.* = try memory.take(F, all);
            m.end = try memory.take(F, all);
            inline for (.{ "h", "q0", "k0", "q", "k", "v", "seen", "mid", "h2", "ask0", "ask", "heard", "mid2", "h3", "o" }) |name| @field(m.w, name) = try memory.take(F, all);
            inline for (.{ "key0", "key", "value" }) |name| @field(m.w, name) = try memory.take(F, s.words * s.width);
            inline for (.{ "g", "z" }) |name| @field(m.w, name) = try memory.take(F, tokens * s.inner);
            const rows = @max(tokens, s.words);
            for (&m.w.ranks) |*r| r.* = try memory.take(F, rows * m.rank);
            if (dropout) m.dropped = try memory.take(F, rows * @max(s.width, s.inner));
            m.d_y = try memory.take(F, all);
            if (!learns) return;
            m.d_x = try memory.take(F, all);
            m.d_seen = try memory.take(F, all);
            m.d_o = try memory.take(F, rows * s.width);
            for (&m.d_heads) |*d| d.* = try memory.take(F, rows * s.width);
            m.d_inner = try memory.take(F, tokens * s.inner);
            m.rank_room = try memory.take(F, rows * m.rank);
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
            pub fn run(d: *const Drop, line: usize) void {
                const keep: F = @floatCast(1 / (1 - d.share));
                const limit: u64 = @intFromFloat(d.share * 0x1p64);
                const from = d.from[line * d.cols ..][0..d.cols];
                for (d.to[line * d.cols ..][0..d.cols], from, line * d.cols..) |*o, x, at| {
                    const v = if (random.mix(d.key, at) < limit) 0 else x * keep;
                    o.* = if (d.add) o.* + v else v;
                }
            }
        };
        fn droppedOf(m: *Self, l: usize, module: Module, x: []const F, in: usize, n: usize, how: *const How) []const F {
            if (how.dropout == 0) return x;
            m.each(n, &Drop{ .from = x.ptr, .to = m.dropped.ptr, .cols = in, .share = how.dropout, .key = dropKey(how.key, l, module) });
            return m.dropped;
        }
        fn there(m: *Self, l: usize, module: Module, x: []const F, y: []F, n: usize, how: *const How) void {
            const at = &m.blocks[l].linear[@backingInt(module)];
            m.plain(&.{ .weight = at.weight, .bias = m.blocks[l].bias[@backingInt(module)] }, x, y, at.in, at.out, n);
            if (at.a == no_param or !m.adapted) return;
            const r = m.rank;
            const ranks = m.w.ranks[@backingInt(module)];
            const from = m.droppedOf(l, module, x, at.in, n, how);
            @memset(ranks[0 .. n * r], 0);
            m.product(.{ .rows = n, .cols = r, .depth = at.in, .a = from.ptr, .a_stride = at.in, .b = .of(m.params[at.a].w.ptr, at.in), .b_turned = true, .c = ranks.ptr, .c_stride = r });
            m.product(.{ .rows = n, .cols = at.out, .depth = r, .scale = m.scale, .a = ranks.ptr, .a_stride = r, .b = .of(m.params[at.b].w.ptr, r), .b_turned = true, .c = y.ptr, .c_stride = at.out });
        }
        /// dx += the pull through the matrix, unless nobody asks for it; the
        /// adapter's gradients as well.
        fn back(m: *Self, l: usize, module: Module, x: []const F, dy: []const F, dx: ?[]F, n: usize, how: *const How) void {
            const at = &m.blocks[l].linear[@backingInt(module)];
            if (dx) |to| m.product(.{ .rows = n, .cols = at.in, .depth = at.out, .a = dy.ptr, .a_stride = at.out, .b = at.weight, .c = to.ptr, .c_stride = at.in });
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
            const to = dx orelse return;
            const drops = how.dropout != 0;
            if (drops) @memset(m.dropped[0 .. n * at.in], 0);
            m.product(.{ .rows = n, .cols = at.in, .depth = r, .a = d.ptr, .a_stride = r, .b = .of(a.w.ptr, at.in), .c = if (drops) m.dropped.ptr else to.ptr, .c_stride = at.in });
            if (drops) m.each(n, &Drop{ .from = m.dropped.ptr, .to = to.ptr, .cols = at.in, .share = how.dropout, .key = dropKey(how.key, l, module), .add = true });
        }

        /// y = x normed; or dx = the pull through that.
        const NormRows = struct {
            x: []const F,
            gain: []const F,
            eps: F,
            y: []F = &.{},
            pull: []const F = &.{},
            pub fn run(s: *const NormRows, i: usize) void {
                const n = s.gain.len;
                const x = s.x[i * n ..][0..n];
                if (s.pull.len == 0) return M.norm(x, s.gain, s.eps, s.y[i * n ..][0..n]);
                @memset(s.y[i * n ..][0..n], 0);
                M.normBack(x, s.gain, s.eps, s.pull[i * n ..][0..n], s.y[i * n ..][0..n], null);
            }
        };
        fn norm(m: *Self, x: []const F, gain: []const F, y: []F, n: usize) void {
            m.each(n, &NormRows{ .x = x, .gain = gain, .eps = @floatCast(m.shape.eps), .y = y });
        }
        fn normBack(m: *Self, x: []const F, gain: []const F, dy: []const F, dx: []F, n: usize) void {
            m.each(n, &NormRows{ .x = x, .gain = gain, .eps = @floatCast(m.shape.eps), .y = dx, .pull = dy });
        }
        /// Around the mean, times a scale and plus a shift; or, with a pull,
        /// what comes back of it is added to `y`.
        const Centre = struct {
            x: []const F,
            gain: []const F,
            shift: []const F = &.{},
            eps: f64,
            y: []F,
            pull: []const F = &.{},
            pub fn run(c: *const Centre, t: usize) void {
                const n = c.gain.len;
                const x = c.x[t * n ..][0..n];
                const y = c.y[t * n ..][0..n];
                const count: f64 = @floatFromInt(n);
                var sum: f64 = 0;
                for (x) |v| sum += v;
                const mean = sum / count;
                var squares: f64 = 0;
                for (x) |v| squares += (v - mean) * (v - mean);
                const by = 1 / @sqrt(squares / count + c.eps);
                if (c.pull.len == 0) {
                    for (y, x, c.gain, c.shift) |*o, v, g, a| o.* = @floatCast((v - mean) * by * g + a);
                    return;
                }
                const pull = c.pull[t * n ..][0..n];
                var total: f64 = 0;
                var along: f64 = 0;
                for (pull, x, c.gain) |d, v, g| {
                    total += @as(f64, d) * g;
                    along += @as(f64, d) * g * (v - mean);
                }
                for (y, pull, x, c.gain) |*o, d, v, g| o.* += @floatCast(by * (@as(f64, d) * g - total / count - (v - mean) * by * by * along / count));
            }
        };
        fn centre(m: *Self, x: []const F, gain: []const F, shift: []const F, y: []F, n: usize) void {
            m.each(n, &Centre{ .x = x, .gain = gain, .shift = shift, .eps = m.shape.eps, .y = y });
        }
        fn centreBack(m: *Self, x: []const F, gain: []const F, dy: []const F, dx: []F, n: usize) void {
            m.each(n, &Centre{ .x = x, .gain = gain, .eps = m.shape.eps, .y = dx, .pull = dy });
        }
        /// out = x + y by gain; without an x only the product, without a gain
        /// only the sum.
        const Gated = struct {
            x: ?[]const F,
            y: []const F,
            gain: ?[]const F,
            width: usize,
            out: []F,
            pub fn run(g: *const Gated, t: usize) void {
                const from = t * g.width;
                for (g.out[from..][0..g.width], g.y[from..][0..g.width], 0..) |*o, v, i| {
                    const own = if (g.gain) |by| v * by[i] else v;
                    o.* = if (g.x) |x| x[from + i] + own else own;
                }
            }
        };
        fn gated(m: *Self, x: ?[]const F, y: []const F, gain: ?[]const F, out: []F, n: usize) void {
            m.each(n, &Gated{ .x = x, .y = y, .gain = gain, .width = m.shape.width, .out = out });
        }

        /// Turns the pairs of each head by the token's place; back with `way` -1.
        const Turn = struct {
            m: *const Self,
            x: []F,
            way: F,
            pub fn run(s: *const Turn, t: usize) void {
                const h = s.m.shape.head();
                const at = t * h / 2;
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
        fn bend(x: []F) void {
            for (x) |*v| v.* = v.* / (1 + @exp(-steep * (v.* + cube * v.* * v.* * v.*)));
        }
        /// z = GELU(g), or the pull on z to that on g in its place.
        const Bend = struct {
            m: *Self,
            comes_back: bool = false,
            pub fn run(b: *const Bend, t: usize) void {
                const n = b.m.shape.inner;
                const g = b.m.w.g[t * n ..][0..n];
                if (!b.comes_back) {
                    const z = b.m.w.z[t * n ..][0..n];
                    @memcpy(z, g);
                    return bend(z);
                }
                for (b.m.d_inner[t * n ..][0..n], g) |*d, x| {
                    const s = 1 / (1 + @exp(-steep * (x + cube * x * x * x)));
                    d.* *= s + x * s * (1 - s) * steep * (1 + 3 * cube * x * x);
                }
            }
        };

        /// A head of attention: `n` queries look at `keys` others. With a pull
        /// on what they saw, back to d_heads.
        const Look = struct {
            m: *Self,
            n: usize,
            keys: usize,
            q: []const F,
            k: []const F,
            v: []const F,
            seen: []F = &.{},
            pull: []const F = &.{},

            const room = (1 << 20) / @sizeOf(F);
            pub fn run(s: *const Look, head: usize) void {
                const m = s.m;
                const h = m.shape.head();
                const line = m.shape.width;
                const own = head * h;
                const root: F = @floatCast(1 / @sqrt(@as(f64, @floatFromInt(h))));
                const q = s.q[own..].ptr;
                const k = s.k[own..].ptr;
                const v = s.v[own..].ptr;
                const keys = s.keys;
                var scores: [room]F align(64) = undefined;
                const high = std.math.clamp(room / keys, 1, 64);
                var first: usize = 0;
                while (first < s.n) : (first += high) {
                    const count: usize = @min(high, s.n - first);
                    @memset(scores[0 .. count * keys], 0);
                    (M.Product{ .rows = count, .cols = keys, .depth = h, .scale = root, .a = q + first * line, .a_stride = line, .b = .of(k, line), .b_turned = true, .c = &scores, .c_stride = keys }).range(m.isa, 0, count, 0, keys);
                    for (0..count) |i| _ = M.softmax(scores[i * keys ..][0..keys]);
                    if (s.pull.len == 0) {
                        const y = s.seen[first * line + own ..].ptr;
                        for (0..count) |i| @memset((y + i * line)[0..h], 0);
                        (M.Product{ .rows = count, .cols = h, .depth = keys, .a = &scores, .a_stride = keys, .b = .of(v, line), .c = y, .c_stride = line }).range(m.isa, 0, count, 0, h);
                        continue;
                    }
                    const d = s.pull[first * line + own ..].ptr;
                    (M.Product{ .rows = keys, .cols = h, .depth = count, .a = &scores, .a_stride = keys, .a_turned = true, .b = .of(d, line), .c = m.d_heads[2][own..].ptr, .c_stride = line }).range(m.isa, 0, keys, 0, h);
                    var pulls: [room]F align(64) = undefined;
                    @memset(pulls[0 .. count * keys], 0);
                    (M.Product{ .rows = count, .cols = keys, .depth = h, .a = d, .a_stride = line, .b = .of(v, line), .b_turned = true, .c = &pulls, .c_stride = keys }).range(m.isa, 0, count, 0, keys);
                    for (0..count) |i| {
                        const p = scores[i * keys ..][0..keys];
                        const g = pulls[i * keys ..][0..keys];
                        const mean: F = @floatCast(M.sumProduct(p, g));
                        for (g, p) |*o, x| o.* = (o.* - mean) * x;
                    }
                    (M.Product{ .rows = count, .cols = h, .depth = keys, .scale = root, .a = &pulls, .a_stride = keys, .b = .of(k, line), .c = m.d_heads[0][first * line + own ..].ptr, .c_stride = line }).range(m.isa, 0, count, 0, h);
                    (M.Product{ .rows = keys, .cols = h, .depth = count, .scale = root, .a = &pulls, .a_stride = keys, .a_turned = true, .b = .of(q + first * line, line), .c = m.d_heads[1][own..].ptr, .c_stride = line }).range(m.isa, 0, keys, 0, h);
                }
            }
        };

        // ── A block ─────────────────────────────────────────────────────────

        /// One of the six rows: shift, scale, gate; shift, scale, gate.
        fn row(m: *const Self, l: usize, i: usize) []const F {
            return m.six[l][i * m.shape.width ..][0..m.shape.width];
        }
        pub fn blockThere(m: *Self, l: usize, y: []F, how: *const How) void {
            const s = &m.shape;
            const b = &m.blocks[l];
            const w = &m.w;
            const n = m.tokens;
            const x = m.inputs[l];
            m.centre(x, m.row(l, 1), m.row(l, 0), w.h, n);
            m.there(l, .q, w.h, w.q0, n, how);
            m.there(l, .k, w.h, w.k0, n, how);
            m.there(l, .v, w.h, w.v, n, how);
            m.norm(w.q0, b.gains[0], w.q, n);
            m.norm(w.k0, b.gains[1], w.k, n);
            for ([_][]F{ w.q, w.k }) |t| m.each(n, &Turn{ .m = m, .x = t, .way = 1 });
            m.pool.each(s.heads, &Look{ .m = m, .n = n, .keys = n, .q = w.q, .k = w.k, .v = w.v, .seen = w.seen });
            m.there(l, .out, w.seen, w.o, n, how);
            m.gated(x, w.o, m.row(l, 2), w.mid, n);
            m.centre(w.mid, b.scale, b.shift, w.h2, n);
            m.there(l, .cross_q, w.h2, w.ask0, n, how);
            m.there(l, .cross_k, m.said, w.key0, s.words, how);
            m.there(l, .cross_v, m.said, w.value, s.words, how);
            m.norm(w.ask0, b.gains[2], w.ask, n);
            m.norm(w.key0, b.gains[3], w.key, s.words);
            m.pool.each(s.heads, &Look{ .m = m, .n = n, .keys = s.words, .q = w.ask, .k = w.key, .v = w.value, .seen = w.heard });
            m.there(l, .cross_out, w.heard, w.o, n, how);
            m.gated(w.mid, w.o, null, w.mid2, n);
            m.centre(w.mid2, m.row(l, 4), m.row(l, 3), w.h3, n);
            m.there(l, .up, w.h3, w.g, n, how);
            m.each(n, &Bend{ .m = m });
            m.there(l, .down, w.z, w.o, n, how);
            m.gated(w.mid2, w.o, m.row(l, 5), y, n);
        }
        fn forgetHeads(m: *Self, n: usize, keys: usize) void {
            for (m.d_heads, [_]usize{ n, keys, keys }) |d, rows| @memset(d[0 .. rows * m.shape.width], 0);
        }
        /// d_x holds the pull on what the block gave, and then that on what it
        /// took. `w` is still that of this block.
        pub fn blockBack(m: *Self, l: usize, how: *const How) void {
            const s = &m.shape;
            const b = &m.blocks[l];
            const w = &m.w;
            const n = m.tokens;
            const all = n * s.width;
            const dh = m.d_y[0..all];
            // Each token alone.
            m.gated(null, m.d_x, m.row(l, 5), m.d_o, n);
            @memset(m.d_inner[0 .. n * s.inner], 0);
            m.back(l, .down, w.z, m.d_o, m.d_inner, n, how);
            m.each(n, &Bend{ .m = m, .comes_back = true });
            @memset(dh, 0);
            m.back(l, .up, w.h3, m.d_inner, dh, n, how);
            m.centreBack(w.mid2, m.row(l, 4), dh, m.d_x, n);
            // The look at the caption, whose own numbers nobody changes.
            @memset(m.d_seen[0..all], 0);
            m.back(l, .cross_out, w.heard, m.d_x, m.d_seen, n, how);
            m.forgetHeads(n, s.words);
            m.pool.each(s.heads, &Look{ .m = m, .n = n, .keys = s.words, .q = w.ask, .k = w.key, .v = w.value, .pull = m.d_seen[0..all] });
            m.back(l, .cross_v, m.said, m.d_heads[2], null, s.words, how);
            m.normBack(w.key0, b.gains[3], m.d_heads[1], m.d_o, s.words);
            m.back(l, .cross_k, m.said, m.d_o, null, s.words, how);
            m.normBack(w.ask0, b.gains[2], m.d_heads[0], m.d_o, n);
            @memset(dh, 0);
            m.back(l, .cross_q, w.h2, m.d_o, dh, n, how);
            m.centreBack(w.mid, b.scale, dh, m.d_x, n);
            // The clip's look at itself.
            m.gated(null, m.d_x, m.row(l, 2), m.d_o, n);
            @memset(m.d_seen[0..all], 0);
            m.back(l, .out, w.seen, m.d_o, m.d_seen, n, how);
            m.forgetHeads(n, n);
            m.pool.each(s.heads, &Look{ .m = m, .n = n, .keys = n, .q = w.q, .k = w.k, .v = w.v, .pull = m.d_seen[0..all] });
            @memset(dh, 0);
            m.back(l, .v, w.h, m.d_heads[2], dh, n, how);
            for ([_]Module{ .q, .k }, m.d_heads[0..2], [_][]const F{ w.q0, w.k0 }, b.gains[0..2]) |module, d, before, gain| {
                m.each(n, &Turn{ .m = m, .x = d, .way = -1 });
                m.normBack(before, gain, d, m.d_o, n);
                m.back(l, module, w.h, m.d_o, dh, n, how);
            }
            m.centreBack(m.inputs[l], m.row(l, 1), dh, m.d_x, n);
        }

        // ── The whole ───────────────────────────────────────────────────────

        fn check(m: *Self) error{Stopped}!void {
            if (m.stop) |s| if (s.ask(s.context)) return error.Stopped;
        }
        /// Where what block `l` gives is taken up.
        pub fn next(m: *Self, l: usize) []F {
            return if (l + 1 == m.blocks.len) m.end else m.inputs[l + 1];
        }
        fn silu(x: []F) void {
            for (x) |*v| v.* = v.* / (1 + @exp(-v.*));
        }
        fn setTime(m: *Self, time: f64) void {
            const s = &m.shape;
            const w = s.width;
            const waves = m.between[0..s.time_width];
            const one = m.between[@max(w, s.time_width)..][0..w];
            const embedded = m.last_shift;
            const half = s.time_width / 2;
            for (0..half) |i| {
                const power: F = -@as(F, @floatCast(@log(@as(f64, 10000)))) * @as(F, @floatFromInt(i)) / @as(F, @floatFromInt(half));
                const angle = @as(F, @floatCast((1 - time) * 1000)) * @exp(power);
                waves[i] = @cos(angle);
                waves[half + i] = @sin(angle);
            }
            m.plain(&m.time_in[0], waves, one, s.time_width, w, 1);
            silu(one);
            m.plain(&m.time_in[1], one, embedded, w, w, 1);
            @memcpy(one, embedded);
            silu(one);
            // Into the first block's rows, and from there to all.
            const all = m.six[0];
            m.plain(&m.time_six, one, all, w, 6 * w, 1);
            var l = m.blocks.len;
            while (l > 0) {
                l -= 1;
                for (m.six[l], all, m.blocks[l].table, 0..) |*o, a, b, i| o.* = a + b + @as(F, if ((i / w) % 3 == 1) 1 else 0);
            }
            for (m.last_shift, m.last_scale, m.last_table[0..w], m.last_table[w..][0..w]) |*a, *b, x, y| {
                b.* = a.* + y + 1;
                a.* += x;
            }
        }
        fn setPlaces(m: *Self, high: usize, wide: usize) void {
            const s = &m.shape;
            var at: usize = 0;
            for (0..m.tokens) |i| {
                for ([3]usize{ i / (high * wide), (i / wide) % high, i % wide }, s.axes) |place, axis| for (0..axis / 2) |k| {
                    const angle = @as(f64, @floatFromInt(place)) / std.math.pow(f64, s.theta, @as(f64, @floatFromInt(2 * k)) / @as(f64, @floatFromInt(axis)));
                    m.cos[at] = @floatCast(@cos(angle));
                    m.sin[at] = @floatCast(@sin(angle));
                    at += 1;
                };
            }
        }
        /// What stands before the first block: the rows, the turns, the
        /// caption and the first input.
        pub fn begin(m: *Self, item: *const Item) void {
            const s = &m.shape;
            const w = s.width;
            m.tokens = item.frames * item.high * item.wide;
            const count: usize = @min(item.words.len / s.word_width, s.words);
            std.debug.assert(m.tokens > 0 and m.tokens <= m.most and item.x.len == m.tokens * s.patch());
            m.setTime(item.time);
            m.setPlaces(item.high, item.wide);
            for (0..m.tokens) |t| for (0..4) |place| for (0..s.deep) |c| {
                m.arranged[t * s.patch() + c * 4 + place] = item.x[(t * 4 + place) * s.deep + c];
            };
            m.plain(&m.clip_in, m.arranged, m.inputs[0], s.patch(), w, m.tokens);
            // The places after the caption hold what becomes of nothing at all.
            m.plain(&m.text_in[0], item.words, m.between, s.word_width, w, count);
            const all = @min(count + 1, s.words);
            if (all > count) @memcpy(m.between[count * w ..][0..w], m.text_in[0].bias);
            bend(m.between[0 .. all * w]);
            m.plain(&m.text_in[1], m.between, m.said, w, w, all);
            for (all..s.words) |t| @memcpy(m.said[t * w ..][0..w], m.said[count * w ..][0..w]);
        }
        /// From the noise to the clip, in the order of `Item.x`; valid until
        /// the next call.
        pub fn see(m: *Self, item: *const Item, how: *const How) error{Stopped}![]const F {
            m.begin(item);
            for (0..m.blocks.len) |l| {
                try m.check();
                m.blockThere(l, m.next(l), how);
            }
            const s = &m.shape;
            const n = m.tokens;
            m.centre(m.end, m.last_scale, m.last_shift, m.d_y, n);
            m.plain(&m.last, m.d_y, m.out, s.width, s.patch(), n);
            const got = m.out[0 .. n * s.patch()];
            for (got) |*v| v.* = -v.*;
            return got;
        }
        /// Does block `l`, or one before it, hold an adapter?
        pub fn learnsAt(m: *const Self, l: usize) bool {
            for (m.blocks[0 .. l + 1]) |*b| for (&b.linear) |*x| if (x.a != no_param) return true;
            return false;
        }
        /// Adds the gradients that come of this pull on what `see` gave, with
        /// the same item and `how`. After error.Stopped they are of no use.
        pub fn learn(m: *Self, pull: []const F, how: *const How) error{Stopped}!void {
            const s = &m.shape;
            const w = s.width;
            const n = m.tokens;
            std.debug.assert(m.adapted and pull.len == n * s.patch());
            @memset(m.d_y[0 .. n * w], 0);
            m.product(.{ .rows = n, .cols = w, .depth = s.patch(), .scale = -1, .a = pull.ptr, .a_stride = s.patch(), .b = m.last.weight, .c = m.d_y.ptr, .c_stride = w });
            @memset(m.d_x[0 .. n * w], 0);
            m.centreBack(m.end, m.last_scale, m.d_y[0 .. n * w], m.d_x, n);
            var l = m.blocks.len;
            while (l > 0) {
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
