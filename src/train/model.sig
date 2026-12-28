//! A decoder of the Llama and Qwen shape and its backward pass, by hand:
//! word table, RMS norm, rotary attention with grouped heads (and the q and k
//! norms of Qwen3), SwiGLU, cross entropy over the words that count. For
//! Qwen3.5 also layers with a state (delta.sig), gated attention, places on
//! three axes, and pictures between the words (eyes.sig); layers whose second
//! half is made of experts (experts.sig); the factors of Granite; the norms
//! behind each half, the gate, the windows and the caps of Gemma. The
//! frozen weights stay as they are stored (16 bit, or packed and widened when
//! their turn comes); adapters and fully trained weights are 32 bit.
//!
//! Several rows run as one line of tokens: each is a segment that sees only
//! itself. There is no padding.
const std = @import("std");
const lineOf = @import("card_kernels.sig").lineOf;
const kernels = @import("tts_kokoro").kernels;
const Pool = @import("task_pool").Pool;
const quantize = @import("model_export").quantize;
const practise_ = @import("practise.sig");
const matrix = @import("matrix.sig");
const random = @import("random.sig");
const luck = @import("card_kernels.sig").luck;
const delta = @import("delta.sig");
const Eyes = @import("eyes.sig").Eyes;
const experts = @import("experts.sig");
const Memory = @import("memory.sig").Memory;

/// Those from `in_proj_qkv` on are only in the layers with a state, which lack
/// the first four. A matrix that a layer lacks has no rows.
pub const Module = enum(u8) {
    q_proj,
    k_proj,
    v_proj,
    o_proj,
    gate_proj,
    up_proj,
    down_proj,
    in_proj_qkv,
    in_proj_z,
    in_proj_a,
    in_proj_b,
    out_proj,

    /// Itself and those that other programs join it with (export_job.sig,
    /// `Wholes`).
    pub fn together(m: Module) []const Module {
        return switch (m) {
            .q_proj, .k_proj, .v_proj => &.{ .q_proj, .k_proj, .v_proj },
            .gate_proj, .up_proj => &.{ .gate_proj, .up_proj },
            .o_proj => &.{.o_proj},
            .down_proj => &.{.down_proj},
            .in_proj_qkv => &.{.in_proj_qkv},
            .in_proj_z => &.{.in_proj_z},
            .in_proj_a => &.{.in_proj_a},
            .in_proj_b => &.{.in_proj_b},
            .out_proj => &.{.out_proj},
        };
    }
};
pub const module_count = std.enums.values(Module).len;

pub const Shape = struct {
    vocab: usize,
    width: usize,
    layers: usize,
    heads: usize,
    groups: usize,
    /// Of one head.
    head: usize,
    inner: usize,
    eps: f64,
    qk_norm: bool = false,
    /// The table of words is also the last layer.
    tied: bool = false,
    /// Some layers have a state in the place of attention.
    delta: delta.Shape = .{},
    /// Behind the query of a head comes a gate for what it saw.
    gated: bool = false,
    /// The second half of every layer is made of so many experts, of whom
    /// `used` answer each token; `inner` is then that of one expert.
    experts: usize = 0,
    used: usize = 0,
    /// What gates the inner numbers.
    bend: matrix.Bend = .silu,
    /// The table's rows, what each half of a layer adds, and the scores of
    /// the words are multiplied with these.
    word_gain: f64 = 1,
    half_gain: f64 = 1,
    score_gain: f64 = 1,
    /// What the scores of attention are multiplied with; 0: one over the root
    /// of a head.
    look_gain: f64 = 0,
    /// Scores of attention and of words stay within these; 0: no bounds.
    look_cap: f64 = 0,
    score_cap: f64 = 0,
    /// How many tokens a layer that is `near` sees, itself among them.
    window: usize = 0,

    pub fn looks(s: *const Shape) f64 {
        return if (s.look_gain != 0) s.look_gain else 1 / @sqrt(@as(f64, @floatFromInt(s.head)));
    }
    /// What a head's q_proj gives.
    pub fn query(s: *const Shape) usize {
        return if (s.gated) 2 * s.head else s.head;
    }
    /// Rows and columns of a matrix, no rows when such a layer lacks it.
    pub fn sizeOf(s: *const Shape, module: Module, state: bool) [2]usize {
        const e = &s.delta;
        const attention: [2]usize = switch (module) {
            .q_proj => .{ s.heads * s.query(), s.width },
            .k_proj, .v_proj => .{ s.groups * s.head, s.width },
            .o_proj => .{ s.width, s.heads * s.head },
            .gate_proj, .up_proj => return if (s.experts > 0) .{ 0, 0 } else .{ s.inner, s.width },
            .down_proj => return if (s.experts > 0) .{ 0, 0 } else .{ s.width, s.inner },
            .in_proj_qkv => return if (state) .{ e.mixed(), s.width } else .{ 0, 0 },
            .in_proj_z => return if (state) .{ e.out(), s.width } else .{ 0, 0 },
            .in_proj_a, .in_proj_b => return if (state) .{ e.values, s.width } else .{ 0, 0 },
            .out_proj => return if (state) .{ s.width, e.out() } else .{ 0, 0 },
        };
        return if (state) .{ 0, 0 } else attention;
    }
};
pub const Segment = struct { start: u32, end: u32 };
pub const no_param = std.math.maxInt(u32);
/// `ram`: also the inputs of the layers wait in RAM, for the card.
pub const Recompute = enum { off, on, ram };

/// Which adapter a pass goes through: the one that learns, none, or it as it
/// was in the beginning.
pub const With = enum { own, none, start };

/// Something that learns.
pub fn Param(comptime F: type) type {
    return struct {
        name: []const u8 = "",
        rows: usize = 0,
        cols: usize = 0,
        w: []F = &.{},
        g: []F = &.{},
        /// What it was in the beginning, when that is still asked for.
        start: []F = &.{},
        decay: bool = true,
        /// Which learning rate it follows.
        group: enum { usual, second_factor, table } = .usual,
        /// A row for each word.
        words: bool = false,
        /// The rows are those of so many matrices, one behind the other: the
        /// file has a third size in front.
        stack: usize = 0,
        /// The file has these numbers less one.
        less: bool = false,

        /// A matrix between layers, which Muon may turn.
        pub fn inner(p: *const @This()) bool {
            return !p.words and p.stack == 0 and p.rows > 1 and p.cols > 1;
        }
    };
}

pub fn Weight(comptime F: type) type {
    return union(enum) {
        plain: matrix.Rows(F),
        /// Rows of a packed type, one after the other.
        packed_rows: struct { type: quantize.Type, bytes: []const u8 },
        param: u32,
    };
}
pub fn Linear(comptime F: type) type {
    return struct {
        out: usize = 0,
        in: usize = 0,
        weight: Weight(F) = .{ .plain = .{ .ptr = undefined, .stride = 0 } },
        /// What a packed weight is made from, as long as it has no bytes.
        source: ?matrix.Rows(F) = null,
        bias: []const F = &.{},
        bias_param: u32 = no_param,
        /// Adapter: a is rank x in, b is out x rank.
        a: u32 = no_param,
        b: u32 = no_param,
        /// DoRA: the length of each row of weight and adapter together.
        length: u32 = no_param,
        /// How long they are without it; counts as fixed on the way back.
        now: []F = &.{},
        now_start: []F = &.{},
        /// What the adapter began with when that was not nothing.
        start: ?*const matrix.Low(F) = null,
        /// Its first row in the parameters of the weight, of `b` and of
        /// `length`, for a file that keeps several matrices as one.
        first: usize = 0,
        /// The matrix whose dropout it shares, because they share `a`.
        like: ?Module = null,
        /// Of an expert, whose adapter has a rank of its own.
        expert: bool = false,
        /// Is never rounded: the router of experts.
        exact: bool = false,
    };
}
pub fn Norm(comptime F: type) type {
    return struct {
        gain: []const F = &.{},
        param: u32 = no_param,

        pub fn there(n: *const @This()) bool {
            return n.gain.len > 0 or n.param != no_param;
        }
    };
}
pub fn Layer(comptime F: type) type {
    return struct {
        linear: [module_count]Linear(F) = @splat(.{}),
        first: Norm(F) = .{},
        second: Norm(F) = .{},
        q: Norm(F) = .{},
        k: Norm(F) = .{},
        /// Then it has a state and no attention.
        still: ?delta.Still(F) = null,
        router: Linear(F) = .{},
        experts: []experts.Expert(F) = &.{},
        /// Behind what the first and the second half made.
        after: [2]Norm(F) = @splat(.{}),
        /// Sees only `Shape.window` tokens, and turns by `Model.near_turns`.
        near: bool = false,

        pub const All = struct {
            layer: *Layer(F),
            at: usize = 0,
            pub fn next(a: *All) ?*Linear(F) {
                const i = a.at;
                const l = a.layer;
                a.at += 1;
                if (i < module_count) return &l.linear[i];
                if (l.experts.len == 0) return null;
                if (i == module_count) return &l.router;
                const k = i - module_count - 1;
                return if (k / 3 < l.experts.len) &l.experts[k / 3].linear[k % 3] else null;
            }
        };
        /// Every matrix: the modules, then the router and the experts.
        pub fn all(l: *Layer(F)) All {
            return .{ .layer = l };
        }
    };
}
/// A picture in a line: from the token `at` on, its patches stand in fours
/// where words would be.
pub const Picture = struct {
    at: u32,
    /// In patches, both even.
    high: u32,
    wide: u32,
    /// Red, green and blue of each dot, row after row.
    dots: []const u8,
    /// What frozen eyes made of it before.
    vectors: []const f32 = &.{},

    pub fn tokens(p: *const Picture) usize {
        return p.high * p.wide / 4;
    }
};

/// One line of tokens and what is to be learned from it.
pub const Line = struct {
    tokens: []const u32,
    segments: []const Segment,
    /// The word that should follow each token, or -1.
    targets: []const i32,
    /// The place of each token in time, down and across; without them they
    /// are counted from the start of the segment.
    axes: []const [3]u32 = &.{},
    pictures: []const Picture = &.{},
    /// In the place of words: `width` numbers for each token, whose own
    /// numbers then say nothing. For models that read more than one table,
    /// such as those that speak. The table does not learn from such a line.
    vectors: []const f32 = &.{},
    /// Not 0: so many short texts of one length lie side by side, first the
    /// first token of each, then the second of each. A token then sees all of
    /// its own text, those after it too. There is one segment, for them all.
    beside: usize = 0,
};
/// How answers are written: keys and values stay, so that a word costs one
/// token and not the whole text again.
pub const Recall = struct {
    /// Where each token of the line is remembered.
    places: []const u32,
    /// With these the tokens are new words, each of its own answer: it looks
    /// at two runs of places {first, count, first, count}, itself the last.
    runs: []const [4]u32 = &.{},

    /// How many tokens stand before a new word.
    pub fn before(r: *const Recall, token: usize) usize {
        return if (r.runs.len == 0) 0 else r.runs[token][1] + r.runs[token][3] - 1;
    }
};
/// Several adapters that learn at once on one base, each from its own tokens
/// of a line. Their parameters lie one set behind the other and are alike but
/// for the rank; the matrices name those of the first. Where the ranks of a
/// token stand, there is a place for those of all.
pub const Crew = struct {
    pub const One = struct {
        rank: usize,
        scale: f64,
        /// Its first place among the ranks of all.
        at: usize = 0,
    };
    ones: []const One,
    /// How many parameters each has.
    each: u32,
    /// Of the line that is learned now, from the first token on.
    shares: []const Share = &.{},
    /// By adapter: the loss of its share of the last line.
    losses: []f64,

    /// A share begins at a multiple of this. What the card adds up in blocks
    /// is then cut as in a line of its own, and rounded alike.
    pub const step = 64;

    /// Gives each adapter its places; how many there are in all.
    pub fn settle(ones: []One) usize {
        var n: usize = 0;
        for (ones) |*x| {
            x.at = n;
            n += lineOf(x.rank);
        }
        return n;
    }
    /// `losses`: of the words of the line that count, in order.
    pub fn count(c: *const Crew, line: *const Line, losses: anytype) void {
        var i: usize = 0;
        for (c.shares) |*s| {
            const own = &c.losses[s.who];
            own.* = 0;
            for (line.targets[s.start..s.end]) |t| if (t >= 0) {
                own.* += losses[i];
                i += 1;
            };
        }
    }
};
pub const Share = struct { start: u32, end: u32, who: u32 };
pub const Learn = struct {
    /// One over the words that count in the whole step.
    scale: f64,
    smoothing: f64 = 0,
    dropout: f64 = 0,
    /// Strength of the noise on words.
    noise: f64 = 0,
    /// Tells the random numbers of this line from all others.
    key: u64 = 0,
    /// Instead of `scale` and without `smoothing`: how much each word pulls,
    /// from all their losses.
    judge: ?Judge = null,
    /// So much of the loss is the distance (KL) from what another model says
    /// after the same words; the rest is the usual loss.
    follow: ?Follow = null,
};
/// `vectors`: what `Model.vectors` of the other one gave for the line. It has
/// the same last matrix.
pub const Follow = struct { share: f64, vectors: []const f32 };
/// Reads the vectors of a line, `width` numbers for each token with a target,
/// and gives the pulls on them. `n`: how many vectors there are.
pub fn Reader(comptime F: type) type {
    return struct { context: *anyopaque, vectors: []F, pulls: []F, weigh: *const fn (*anyopaque, n: usize) void };
}
/// What some layers were given, for a head that reads it: `out` has a row for
/// each token, one layer's numbers beside the other's. The number of layers
/// stands for what the last one made; `last` gets that behind its norm.
pub fn Taps(comptime F: type) type {
    return struct {
        from: []const u16 = &.{},
        out: []F = &.{},
        last: []F,
        /// For one layer's rows on their way from the card.
        room: []F = &.{},

        pub fn wants(t: *const @This(), layer: usize) bool {
            return std.mem.indexOfScalar(u16, t.from, @intCast(layer)) != null;
        }
        pub fn keep(t: *const @This(), layer: usize, x: []const F, width: usize) void {
            for (t.from, 0..) |f, k| if (f == layer) for (0..x.len / width) |i| {
                @memcpy(t.out[(i * t.from.len + k) * width ..][0..width], x[i * width ..][0..width]);
            };
        }
    };
}
/// `losses` and `pulls` have a place for each word that counts, in order.
pub const Judge = struct { context: *anyopaque, weigh: *const fn (*anyopaque, *const Line, losses: []const f64, pulls: []f64) void };

pub fn Model(comptime F: type) type {
    const M = matrix.Matrix(F);
    return struct {
        const Self = @This();
        pub const Error = error{ NotEnoughMemory, Stopped };

        shape: Shape,
        pool: *Pool,
        isa: kernels.Isa = .portable,
        table: Weight(F) = undefined,
        /// Not used when tied.
        out: Weight(F) = undefined,
        last: Norm(F) = .{},
        layers: []Layer(F) = &.{},
        /// Of a model that sees.
        eyes: ?*Eyes(F) = null,
        params: []Param(F) = &.{},
        /// Of an adapter: alpha over rank, or over its root.
        scale: F = 1,
        rank: usize = 0,
        /// The same of the adapters on experts.
        expert_scale: F = 1,
        expert_rank: usize = 0,
        with: With = .own,
        /// Then `rank` is that of all together. Only for plain LoRA, without
        /// dropout. Set before `prepare`.
        crew: ?*Crew = null,
        /// The matrices of the layers count as an export would round them,
        /// each with its adapter; what learns goes as if nothing were rounded
        /// (a straight-through gradient). Set before `prepare`.
        practise: ?practise_.Format = null,
        /// A pass without that rounding.
        plainly: bool = false,
        /// `Learn.follow` will be used. Set before `prepare`.
        follows: bool = false,
        /// Turns per position, one for each pair of a head.
        turns: []const f64 = &.{},
        /// Those of the layers that are `near`, when they are others.
        near_turns: []const f64 = &.{},
        /// What the turned numbers are multiplied with as well.
        turn_gain: f64 = 1,
        /// Asked between layers; true ends the pass with error.Stopped.
        stop: ?struct { context: *anyopaque, ask: *const fn (*anyopaque) bool } = null,

        most: usize = 0,
        recompute: Recompute = .on,
        /// Input of every layer, and the last output.
        between: [][]F = &.{},
        work: []Work = &.{},
        /// For all layers, and for those that are near.
        cos: [2][]F = @splat(&.{}),
        sin: [2][]F = @splat(&.{}),
        wide: []F = &.{},
        // For the way back.
        d_x: []F = &.{},
        d_y: []F = &.{},
        d_inner: [3][]F = @splat(&.{}),
        d_heads: [3][]F = @splat(&.{}),
        d_groups: [2][]F = @splat(&.{}),
        d_seen: []F = &.{},
        rank_room: []F = &.{},
        /// DoRA: what a layer gave, and the pull on it.
        sized: [2][]F = @splat(&.{}),
        /// The pull on what a half of a layer made, behind its norm and
        /// before it.
        d_half: [2][]F = @splat(&.{}),
        expert_room: experts.Room(F) = .{},
        dropped: []F = &.{},
        // Gated attention, and layers with a state.
        d_fused: []F = &.{},
        d_gates: []F = &.{},
        d_mixed: []F = &.{},
        d_summed: []F = &.{},
        d_core: []F = &.{},
        d_zed: []F = &.{},
        d_small: [2][]F = @splat(&.{}),
        d_own: []F = &.{},
        states: []F = &.{},
        // The words that count.
        logits: []F = &.{},
        /// What was kept within `score_cap`, before the chances.
        capped: []F = &.{},
        /// Of the model that is followed, and its vectors.
        asked: []F = &.{},
        asked_from: []F = &.{},
        logit_rows: usize = 0,
        picked: []F = &.{},
        d_picked: []F = &.{},
        picks: []u32 = &.{},
        /// First of the words whose logits are worked on now.
        pick_at: usize = 0,
        row_loss: []f64 = &.{},
        pulls: []f64 = &.{},
        // Remembered tokens: [layer][place][group][head].
        places: usize = 0,
        keys: []F = &.{},
        known: []F = &.{},
        recall: ?*const Recall = null,

        /// What a layer keeps for its way back.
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
            g: []F = &.{},
            u: []F = &.{},
            z: []F = &.{},
            /// Query and gate as q_proj gives them, the gates, and what was
            /// seen before them.
            fused: []F = &.{},
            gates: []F = &.{},
            core: []F = &.{},
            mixed: []F = &.{},
            summed: []F = &.{},
            zed: []F = &.{},
            small: [2][]F = @splat(&.{}),
            ranks: [module_count][]F = @splat(&.{}),
            /// What each half made, before the norm behind it.
            made: [2][]F = @splat(&.{}),
            experts: experts.Work(F) = .{},
        };

        /// Room for lines of up to `most` tokens. `learns` false: only losses.
        pub fn prepare(self: *Self, memory: *Memory, most: usize, recompute: Recompute, learns: bool, dropout: bool) Error!void {
            const s = &self.shape;
            const e = &s.delta;
            const seen = @max(s.heads * s.head, e.out());
            self.isa = kernels.Isa.detect();
            self.most = most;
            self.recompute = recompute;
            self.between = try memory.take([]F, s.layers + 1);
            for (self.between, 0..) |*b, i| b.* = if (learns or i < 2) try memory.take(F, most * s.width) else self.between[i % 2];
            self.work = try memory.take(Work, if (recompute != .off or !learns) 1 else s.layers);
            for (self.work) |*w| {
                w.* = .{
                    .h = try memory.take(F, most * s.width),
                    .q = try memory.take(F, most * s.heads * s.head),
                    .k = try memory.take(F, most * s.groups * s.head),
                    .v = try memory.take(F, most * s.groups * s.head),
                    .seen = try memory.take(F, most * seen),
                    .mid = try memory.take(F, most * s.width),
                    .h2 = try memory.take(F, most * s.width),
                };
                if (s.experts > 0) try experts.Experts(F).prepareWork(self, &w.experts, memory, most) else for ([_]*[]F{ &w.g, &w.u, &w.z }) |x| {
                    x.* = try memory.take(F, most * s.inner);
                }
                for (&w.made, 0..) |*x, half| if (self.layers.len > 0 and self.layers[0].after[half].there()) {
                    x.* = try memory.take(F, most * s.width);
                };
                if (s.qk_norm) {
                    w.q0 = try memory.take(F, most * s.heads * s.head);
                    w.k0 = try memory.take(F, most * s.groups * s.head);
                }
                if (s.gated) {
                    w.fused = try memory.take(F, most * s.heads * s.query());
                    w.gates = try memory.take(F, most * s.heads * s.head);
                }
                if (s.gated or e.keys > 0) w.core = try memory.take(F, most * seen);
                w.mixed = try memory.take(F, most * e.mixed());
                w.summed = try memory.take(F, most * e.mixed());
                w.zed = try memory.take(F, most * e.out());
                for (&w.small) |*x| x.* = try memory.take(F, most * e.values);
                for (&w.ranks, 0..) |*r, m| {
                    for (self.layers) |*l| if (l.linear[m].a != no_param) {
                        r.* = try memory.take(F, most * self.rank);
                        break;
                    };
                }
            }
            self.states = try memory.take(F, e.values * if (learns) delta.Rule(F).roomFor(e, most) else e.key * e.value);
            try self.turnTables(memory, most);
            if (s.experts > 0) try experts.Experts(F).prepareRoom(self, &self.expert_room, memory, most, learns);
            var widest: usize = 0;
            var longest: usize = 0;
            var sized: usize = 0;
            for (self.layers) |*l| {
                var all = l.all();
                while (all.next()) |x| {
                    if (x.length != no_param) sized = @max(sized, x.out);
                    if (x.weight == .packed_rows or (self.practise != null and !x.exact)) widest = @max(widest, x.in * x.out);
                    longest = @max(longest, x.in);
                }
            }
            // The most numbers that go through an adapter at once.
            longest *= most;
            sized *= most;
            var ranks = most;
            if (self.eyes) |x| {
                try x.prepare(self, memory, learns);
                longest = @max(longest, x.most * @max(x.shape.width, x.shape.inner));
                for (x.blocks) |*b| for (&b.linear) |*o| if (o.length != no_param) {
                    sized = @max(sized, x.most * o.out);
                };
                ranks = @max(ranks, x.most);
            }
            self.wide = try memory.take(F, widest);
            if (dropout) self.dropped = try memory.take(F, longest);
            self.logit_rows = @min(most, @max(16, (48 << 20) / (s.vocab * @sizeOf(F))));
            self.logits = try memory.take(F, self.logit_rows * s.vocab);
            if (s.score_cap > 0 and learns) self.capped = try memory.take(F, self.logits.len);
            if (self.follows) {
                self.asked = try memory.take(F, self.logit_rows * s.vocab);
                self.asked_from = try memory.take(F, self.logit_rows * s.width);
            }
            self.picked = try memory.take(F, most * s.width);
            self.picks = try memory.take(u32, most);
            self.row_loss = try memory.take(f64, most);
            if (!learns) return;
            self.pulls = try memory.take(f64, most);
            for (&self.sized) |*x| x.* = try memory.take(F, sized);
            self.d_x = try memory.take(F, most * s.width);
            self.d_y = try memory.take(F, most * s.width);
            if (s.experts == 0) for (&self.d_inner) |*d| {
                d.* = try memory.take(F, most * s.inner);
            };
            if (s.half_gain != 1 or (self.layers.len > 0 and self.layers[0].after[0].there())) for (&self.d_half) |*d| {
                d.* = try memory.take(F, most * s.width);
            };
            for (&self.d_heads) |*d| d.* = try memory.take(F, most * s.heads * s.head);
            for (&self.d_groups) |*d| d.* = try memory.take(F, most * s.groups * s.head);
            self.d_seen = try memory.take(F, most * seen);
            self.rank_room = try memory.take(F, ranks * @max(self.rank, self.expert_rank));
            if (s.gated) {
                self.d_fused = try memory.take(F, most * s.heads * s.query());
                self.d_gates = try memory.take(F, most * s.heads * s.head);
            }
            self.d_mixed = try memory.take(F, most * e.mixed());
            self.d_summed = try memory.take(F, most * e.mixed());
            self.d_core = try memory.take(F, most * e.out());
            self.d_zed = try memory.take(F, most * e.out());
            for (&self.d_small) |*x| x.* = try memory.take(F, most * e.values);
            self.d_own = try memory.take(F, most * e.values * 2 * e.key);
            self.d_picked = try memory.take(F, most * s.width);
        }

        /// Room for the eyes alone, with their gradients: the card does the
        /// rest.
        pub fn prepareEyes(self: *Self, memory: *Memory, learns: bool, dropout: bool) Error!void {
            const x = self.eyes orelse return;
            self.isa = kernels.Isa.detect();
            try x.prepare(self, memory, learns);
            if (!x.learns) return;
            var sized: usize = 0;
            for (x.blocks) |*b| for (&b.linear) |*o| {
                if (o.length != no_param) sized = @max(sized, x.most * o.out);
                for ([_]u32{ o.a, o.b, o.length }) |i| if (i != no_param) {
                    const p = &self.params[i];
                    if (p.g.len == 0) p.g = try memory.take(F, p.w.len);
                };
            };
            for (&self.sized) |*o| o.* = try memory.take(F, sized);
            if (dropout) self.dropped = try memory.take(F, x.most * @max(x.shape.width, x.shape.inner));
            self.rank_room = try memory.take(F, x.most * self.rank);
        }
        pub fn remember(self: *Self, memory: *Memory, places: usize) Error!void {
            const s = &self.shape;
            // A line that is written on gets longer than what is read at once.
            if (places * self.turns.len > self.cos[0].len) try self.turnTables(memory, places);
            self.places = places;
            self.keys = try memory.take(F, s.layers * places * s.groups * s.head);
            self.known = try memory.take(F, self.keys.len);
        }

        /// How far each pair of a head turns, for places below `n`.
        fn turnTables(self: *Self, memory: *Memory, n: usize) Error!void {
            const pairs = self.turns.len;
            for ([_][]const f64{ self.turns, self.near_turns }, &self.cos, &self.sin) |turns, *cos, *sin| {
                if (turns.len == 0) continue;
                cos.* = try memory.take(F, n * pairs);
                sin.* = try memory.take(F, n * pairs);
                for (0..n) |p| for (turns, 0..) |t, i| {
                    const angle = @as(f64, @floatFromInt(p)) * t;
                    cos.*[p * pairs + i] = @floatCast(@cos(angle) * self.turn_gain);
                    sin.*[p * pairs + i] = @floatCast(@sin(angle) * self.turn_gain);
                };
            }
        }

        // ── Shared parts ────────────────────────────────────────────────────

        /// `context.run(row)` for each of `n` rows, a few to a part.
        pub fn each(self: *Self, n: usize, context: anytype) void {
            const Context = @TypeOf(context);
            const By = struct {
                c: Context,
                n: usize,
                pub fn run(b: *const @This(), part: usize) void {
                    for (part * 8..@min(b.n, part * 8 + 8)) |i| b.c.run(i);
                }
            };
            const by = By{ .c = context, .n = n };
            self.pool.each((n + 7) / 8, &by);
        }
        pub fn product(self: *Self, p: M.Product) void {
            p.run(self.isa, self.pool);
        }
        fn values(self: *const Self, x: *const Norm(F)) []const F {
            return if (x.param == no_param) x.gain else self.params[x.param].w;
        }
        fn gradient(self: *Self, param: u32) ?[]F {
            return if (param == no_param) null else self.params[param].g;
        }
        /// The weight as rows; a packed one is widened first.
        fn rowsOf(self: *Self, x: *const Linear(F)) matrix.Rows(F) {
            const rows = x.out;
            const cols = x.in;
            switch (x.weight) {
                .plain => |r| return r,
                .param => |p| return .of(self.params[p].w[x.first * cols ..].ptr, cols),
                .packed_rows => |p| {
                    const By = struct {
                        type: quantize.Type,
                        bytes: []const u8,
                        to: []F,
                        cols: usize,
                        size: usize,
                        pub fn run(b: *const @This(), i: usize) void {
                            unpackRow(b.type, b.bytes[i * b.size ..][0..b.size], b.to[i * b.cols ..][0..b.cols]);
                        }
                    };
                    self.each(rows, &By{ .type = p.type, .bytes = p.bytes, .to = self.wide, .cols = cols, .size = p.bytes.len / rows });
                    return .of(self.wide.ptr, cols);
                },
            }
        }

        fn rounds(self: *const Self, at: *const Linear(F)) bool {
            return self.practise != null and !self.plainly and !at.exact;
        }
        pub fn rankOf(self: *const Self, at: *const Linear(F)) usize {
            return if (at.expert) self.expert_rank else self.rank;
        }
        pub fn scaleOf(self: *const Self, at: *const Linear(F)) F {
            return if (at.expert) self.expert_scale else self.scale;
        }
        const Take = struct {
            from: matrix.Rows(F),
            to: []F,
            cols: usize,
            pub fn run(t: *const Take, row: usize) void {
                var at: usize = 0;
                while (at < t.cols) : (at += 256) {
                    const to = t.to[row * t.cols + at ..][0..@min(256, t.cols - at)];
                    const got = t.from.part(row, at, to);
                    if (got.ptr != @as([*]align(1) const F, @ptrCast(to.ptr))) for (to, got) |*o, x| {
                        o.* = x;
                    };
                }
            }
        };
        const RoundRow = struct {
            how: @import("model_export").small_formats.Row,
            to: []F,
            cols: usize,
            pub fn run(r: *const RoundRow, row: usize) void {
                const to = r.to[row * r.cols ..][0..r.cols];
                // The gradient is then no number either, which stops the run.
                r.how.round(F, to) catch @memset(to, std.math.nan(F));
            }
        };
        const Round = struct {
            type: quantize.Type,
            to: []F,
            cols: usize,
            pub fn run(r: *const Round, row: usize) void {
                var at: usize = 0;
                while (at < r.cols) : (at += 256) {
                    const to = r.to[row * r.cols + at ..][0..@min(256, r.cols - at)];
                    var x: [256]f32 = undefined;
                    var room: [256 / 32 * 34]u8 = undefined;
                    for (x[0..to.len], to) |*o, v| o.* = @floatCast(v);
                    const bytes = room[0 .. to.len / 32 * r.type.blockBytes()];
                    // The gradient is then no number either, which stops the run.
                    quantize.encodeRow(r.type, x[0..to.len], bytes, null, null) catch {
                        @memset(to, std.math.nan(F));
                        continue;
                    };
                    unpackRow(r.type, bytes, to);
                }
            }
        };
        /// The matrix with its adapter, in `to`; without the lengths of DoRA.
        pub fn merged(self: *Self, at: *const Linear(F), to: []F) void {
            const from: matrix.Rows(F) = switch (at.weight) {
                .plain => |r| r,
                .param => |p| .of(self.params[p].w[at.first * at.in ..].ptr, at.in),
                .packed_rows => |p| blk: {
                    var rows = at.source orelse matrix.Rows(F){ .ptr = p.bytes.ptr, .stride = at.in, .kind = .boxed, .type = p.type };
                    // LoftQ's start only makes up for the rounding.
                    if (at.source != null and rows.more == null) rows.more = at.start;
                    break :blk rows;
                },
            };
            self.each(at.out, &Take{ .from = from, .to = to, .cols = at.in });
            if (at.a != no_param and self.with != .none) self.product(.{ .rows = at.out, .cols = at.in, .depth = self.rankOf(at), .scale = self.scaleOf(at), .a = self.used(at.b)[at.first * self.rankOf(at) ..].ptr, .a_stride = self.rankOf(at), .b = .of(self.used(at.a).ptr, at.in), .c = to.ptr, .c_stride = at.in });
        }
        /// The same, rounded.
        pub fn rounded(self: *Self, at: *const Linear(F)) matrix.Rows(F) {
            const format = self.practise.?;
            var whole: f32 = 0;
            if (format.needsWhole()) {
                // (a matrix of an expert: gate and up of one are read together)
                for (self.layers) |*l| for (l.experts) |*expert| for (&expert.linear, 0..) |*x, i| if (x == at) {
                    for (if (i == 2) expert.linear[2..3] else expert.linear[0..2]) |*other| {
                        self.merged(other, self.wide);
                        for (self.wide[0 .. other.out * other.in]) |v| whole = @max(whole, @as(f32, @floatCast(@abs(v))));
                    }
                };
                for (self.layers) |*l| for (&l.linear, 0..) |*x, i| if (x == at) {
                    // Those that programs read as one matrix share a scale.
                    for (@as(Module, @fromBackingInt(@intCast(i))).together()) |k| {
                        const other = &l.linear[@backingInt(k)];
                        if (other.out == 0) continue;
                        self.merged(other, self.wide);
                        for (self.wide[0 .. other.out * other.in]) |v| whole = @max(whole, @as(f32, @floatCast(@abs(v))));
                    }
                };
            }
            self.merged(at, self.wide);
            if (format.block()) |t|
                self.each(at.out, &Round{ .type = t, .to = self.wide, .cols = at.in })
            else
                self.each(at.out, &RoundRow{ .how = format.row(whole), .to = self.wide, .cols = at.in });
            return .of(self.wide.ptr, at.in);
        }
        fn matrixOf(self: *Self, at: *const Linear(F)) matrix.Rows(F) {
            return if (self.rounds(at)) self.rounded(at) else self.rowsOf(at);
        }

        pub fn dropKey(key: u64, layer: usize, module: Module) u64 {
            return keyAt(key, layer * 16 + @backingInt(module));
        }
        pub fn keyAt(key: u64, place: usize) u64 {
            return random.mix(key, place + 1);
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

        const Lengths = struct {
            m: *const Self,
            at: *const Linear(F),
            from: matrix.Rows(F),
            pub fn run(s: *const @This(), row: usize) void {
                const r = s.m.rankOf(s.at);
                const scale = s.m.scaleOf(s.at);
                const a = s.m.params[s.at.a].w;
                const b = s.m.params[s.at.b].w[(s.at.first + row) * r ..][0..r];
                var total: f64 = 0;
                var at: usize = 0;
                while (at < s.at.in) : (at += 256) {
                    var x: [256]F = undefined;
                    const n: usize = @min(256, s.at.in - at);
                    const got = s.from.part(row, at, x[0..n]);
                    for (x[0..n], got) |*o, v| o.* = v;
                    for (b, 0..) |v, k| M.add(x[0..n], a[k * s.at.in + at ..][0..n], v * scale);
                    total += M.sumProduct(x[0..n], x[0..n]);
                }
                s.at.now[row] = @floatCast(@max(@sqrt(total), 1e-12));
            }
        };
        /// After every change of the weights: DoRA's lengths.
        pub fn renew(self: *Self) void {
            for (self.layers) |*l| {
                var all = l.all();
                while (all.next()) |x| if (x.length != no_param) self.each(x.out, &Lengths{ .m = self, .at = x, .from = self.rowsOf(x) });
            }
            self.renewEyes();
        }
        pub fn renewEyes(self: *Self) void {
            if (self.eyes) |e| for (e.blocks) |*l| for (&l.linear) |*x| if (x.length != no_param) {
                self.each(x.out, &Lengths{ .m = self, .at = x, .from = self.rowsOf(x) });
            };
        }
        /// The adapter as it is now is the start.
        pub fn keepStart(self: *Self, memory: *Memory) Error!void {
            for (self.layers) |*l| {
                var all = l.all();
                while (all.next()) |x| {
                    for ([_]u32{ x.a, x.b, x.length }) |i| if (i != no_param) {
                        const p = &self.params[i];
                        // Matrices that were one share theirs.
                        if (p.start.len > 0) continue;
                        p.start = try memory.take(F, p.w.len);
                        @memcpy(p.start, p.w);
                    };
                    x.now_start = try memory.take(F, x.now.len);
                    @memcpy(x.now_start, x.now);
                }
            }
        }
        fn used(self: *const Self, param: u32) []F {
            const p = &self.params[param];
            return if (self.with == .start) p.start else p.w;
        }
        const Sized = struct {
            m: *const Self,
            at: *const Linear(F),
            from: []const F,
            to: []F,
            pub fn run(s: *const Sized, row: usize) void {
                const n = s.at.out;
                for (s.to[row * n ..][0..n], s.from[row * n ..][0..n], s.m.used(s.at.length)[s.at.first..][0..n], if (s.m.with == .start) s.at.now_start else s.at.now) |*o, x, l, was| o.* = x * l / was;
            }
        };

        fn forwardLinear(self: *Self, l: usize, module: Module, x: []const F, y: []F, ranks: []F, n: usize, learn: ?*const Learn) void {
            const at = &self.layers[l].linear[@backingInt(module)];
            self.passLinear(at, l * 16 + @backingInt(at.like orelse module), x, y, ranks, n, learn);
        }
        /// An adapter and the tokens it is for.
        const Own = struct {
            start: usize,
            n: usize,
            rank: usize,
            scale: F,
            a: u32,
            b: u32,
        };
        /// The adapter number `i` of a pass over `n` tokens; null: no more.
        fn owner(self: *const Self, at: *const Linear(F), i: usize, n: usize) ?Own {
            const c = self.crew orelse return if (i > 0) null else .{ .start = 0, .n = n, .rank = self.rankOf(at), .scale = self.scaleOf(at), .a = at.a, .b = at.b };
            if (i == c.shares.len) return null;
            const s = &c.shares[i];
            const x = &c.ones[s.who];
            return .{ .start = s.start, .n = s.end - s.start, .rank = x.rank, .scale = @floatCast(x.scale), .a = at.a + s.who * c.each, .b = at.b + s.who * c.each };
        }
        /// `place` tells the matrix from all others, for the dropout.
        pub fn passLinear(self: *Self, at: *const Linear(F), place: usize, x: []const F, y: []F, ranks: []F, n: usize, learn: ?*const Learn) void {
            const r = self.rankOf(at);
            const adapter = at.a != no_param and self.with != .none;
            if (adapter) {
                const from = self.droppedOf(place, at.in, x, n, learn);
                @memset(ranks[0 .. n * r], 0);
                var i: usize = 0;
                while (self.owner(at, i, n)) |o| : (i += 1) self.product(.{ .rows = o.n, .cols = o.rank, .depth = at.in, .a = from[o.start * at.in ..].ptr, .a_stride = at.in, .b = .of(self.used(o.a).ptr, at.in), .b_turned = true, .c = ranks[o.start * r ..].ptr, .c_stride = o.rank });
            }
            self.bare(at, x, y, ranks, n);
            if (at.length != no_param and adapter) self.each(n, &Sized{ .m = self, .at = at, .from = y, .to = y });
            if (at.bias.len > 0 or at.bias_param != no_param) {
                const bias = if (at.bias_param == no_param) at.bias else self.params[at.bias_param].w;
                for (0..n) |t| M.add(y[t * at.out ..][0..at.out], bias, 1);
            }
        }
        /// y = x through weight and adapter.
        fn bare(self: *Self, at: *const Linear(F), x: []const F, y: []F, ranks: []const F, n: usize) void {
            @memset(y[0 .. n * at.out], 0);
            self.product(.{ .rows = n, .cols = at.out, .depth = at.in, .a = x.ptr, .a_stride = at.in, .b = self.matrixOf(at), .b_turned = true, .c = y.ptr, .c_stride = at.out });
            if (at.a == no_param or self.with == .none or self.rounds(at)) return;
            var i: usize = 0;
            while (self.owner(at, i, n)) |o| : (i += 1) self.product(.{ .rows = o.n, .cols = at.out, .depth = o.rank, .scale = o.scale, .a = ranks[o.start * self.rankOf(at) ..].ptr, .a_stride = o.rank, .b = .of(self.used(o.b)[at.first * o.rank ..].ptr, o.rank), .b_turned = true, .c = y[o.start * at.out ..].ptr, .c_stride = at.out });
        }
        fn droppedOf(self: *Self, place: usize, in: usize, x: []const F, n: usize, learn: ?*const Learn) []const F {
            const p = if (learn) |k| k.dropout else 0;
            if (p == 0) return x;
            self.each(n, &Drop{ .from = x.ptr, .to = self.dropped.ptr, .cols = in, .share = p, .key = keyAt(learn.?.key, place) });
            return self.dropped;
        }
        /// dx += the pull through the layer; its own gradients as well.
        fn backLinear(self: *Self, l: usize, module: Module, x: []const F, pull: []const F, dx: []F, ranks: []const F, n: usize, learn: *const Learn) void {
            const at = &self.layers[l].linear[@backingInt(module)];
            self.pullLinear(at, l * 16 + @backingInt(at.like orelse module), x, pull, dx, ranks, n, learn);
        }
        pub fn pullLinear(self: *Self, at: *const Linear(F), place: usize, x: []const F, pull: []const F, dx: []F, ranks: []const F, n: usize, learn: *const Learn) void {
            var dy = pull;
            if (at.length != no_param) {
                self.bare(at, x, self.sized[0], ranks, n);
                const g = self.params[at.length].g[at.first..][0..at.out];
                for (0..n) |t| for (g, self.sized[0][t * at.out ..][0..at.out], pull[t * at.out ..][0..at.out], at.now) |*o, y, d, was| {
                    o.* += y * d / was;
                };
                self.each(n, &Sized{ .m = self, .at = at, .from = pull, .to = self.sized[1] });
                dy = self.sized[1];
            }
            self.product(.{ .rows = n, .cols = at.in, .depth = at.out, .a = dy.ptr, .a_stride = at.out, .b = self.matrixOf(at), .c = dx.ptr, .c_stride = at.in });
            if (at.weight == .param) self.product(.{ .rows = at.out, .cols = at.in, .depth = n, .a = dy.ptr, .a_stride = at.out, .a_turned = true, .b = .of(x.ptr, at.in), .c = self.params[at.weight.param].g[at.first * at.in ..].ptr, .c_stride = at.in });
            if (self.gradient(at.bias_param)) |g| for (0..n) |t| M.add(g, pull[t * at.out ..][0..at.out], 1);
            if (at.a == no_param) return;
            const from = self.droppedOf(place, at.in, x, n, learn);
            var i: usize = 0;
            while (self.owner(at, i, n)) |o| : (i += 1) {
                const r = o.rank;
                const a = &self.params[o.a];
                const b = &self.params[o.b];
                const back = self.rank_room[0 .. o.n * r];
                const pulls_on = dy[o.start * at.out ..].ptr;
                @memset(back, 0);
                self.product(.{ .rows = o.n, .cols = r, .depth = at.out, .scale = o.scale, .a = pulls_on, .a_stride = at.out, .b = .of(b.w[at.first * r ..].ptr, r), .c = back.ptr, .c_stride = r });
                self.product(.{ .rows = at.out, .cols = r, .depth = o.n, .scale = o.scale, .a = pulls_on, .a_stride = at.out, .a_turned = true, .b = .of(ranks[o.start * self.rankOf(at) ..].ptr, r), .c = b.g[at.first * r ..].ptr, .c_stride = r });
                self.product(.{ .rows = r, .cols = at.in, .depth = o.n, .a = back.ptr, .a_stride = r, .a_turned = true, .b = .of(from[o.start * at.in ..].ptr, at.in), .c = a.g.ptr, .c_stride = at.in });
                // Then the matrix had the adapter in it.
                if (self.rounds(at)) continue;
                // (with dropout there is one adapter, and `from` is done with)
                if (learn.dropout > 0) @memset(self.dropped[0 .. n * at.in], 0);
                self.product(.{ .rows = o.n, .cols = at.in, .depth = r, .a = back.ptr, .a_stride = r, .b = .of(a.w.ptr, at.in), .c = if (learn.dropout == 0) dx[o.start * at.in ..].ptr else self.dropped.ptr, .c_stride = at.in });
            }
            if (learn.dropout == 0) return;
            std.debug.assert(!self.rounds(at));
            self.each(n, &Drop{ .from = self.dropped.ptr, .to = dx.ptr, .cols = at.in, .share = learn.dropout, .key = keyAt(learn.key, place), .add = true });
        }

        const NormRows = struct {
            x: []const F,
            gain: []const F,
            eps: F,
            y: []F,
            pub fn run(s: *const NormRows, i: usize) void {
                const w = s.gain.len;
                M.norm(s.x[i * w ..][0..w], s.gain, s.eps, s.y[i * w ..][0..w]);
            }
        };
        const NormBackRows = struct {
            x: []const F,
            gain: []const F,
            eps: F,
            dy: []const F,
            dx: []F,
            pub fn run(s: *const NormBackRows, i: usize) void {
                const w = s.gain.len;
                M.normBack(s.x[i * w ..][0..w], s.gain, s.eps, s.dy[i * w ..][0..w], s.dx[i * w ..][0..w], null);
            }
        };
        fn forwardNorm(self: *Self, at: *const Norm(F), x: []const F, y: []F, rows: usize) void {
            self.each(rows, &NormRows{ .x = x, .gain = self.values(at), .eps = @floatCast(self.shape.eps), .y = y });
        }
        fn backNorm(self: *Self, at: *const Norm(F), x: []const F, dy: []const F, dx: []F, rows: usize) void {
            const gain = self.values(at);
            const w = gain.len;
            const eps: F = @floatCast(self.shape.eps);
            // The gain's own gradient is one sum over all rows.
            if (self.gradient(at.param)) |g| {
                for (0..rows) |i| M.normBack(x[i * w ..][0..w], gain, eps, dy[i * w ..][0..w], dx[i * w ..][0..w], g);
            } else self.each(rows, &NormBackRows{ .x = x, .gain = gain, .eps = eps, .dy = dy, .dx = dx });
        }

        /// Turns each head's pairs by its place; back with `way` -1.
        const Turn = struct {
            m: *const Self,
            line: *const Line,
            x: []F,
            heads: usize,
            way: F,
            /// 1: the turns of the near layers.
            which: usize,
            pub fn run(s: *const Turn, part: usize) void {
                const h = s.m.shape.head;
                const half = s.m.turns.len;
                const seg = s.line.segments[part];
                if (s.line.axes.len > 0) return s.byAxes(seg);
                const first = if (s.m.recall) |r| r.before(part) else 0;
                for (seg.start..seg.end) |t| {
                    const at = (first + (t - seg.start) / @max(1, s.line.beside)) * half;
                    const c = s.m.cos[s.which][at..][0..half];
                    const n = s.m.sin[s.which][at..][0..half];
                    for (0..s.heads) |k| {
                        const x = s.x[(t * s.heads + k) * h ..][0..h];
                        for (x[0..half], x[half..][0..half], c, n) |*a, *b, cv, sv| {
                            const u = a.* * cv - b.* * sv * s.way;
                            b.* = b.* * cv + a.* * sv * s.way;
                            a.* = u;
                        }
                    }
                }
            }
            /// The pairs take the axes in turn.
            fn byAxes(s: *const Turn, seg: Segment) void {
                const h = s.m.shape.head;
                const half = s.m.turns.len;
                for (seg.start..seg.end) |t| for (0..s.heads) |k| {
                    const x = s.x[(t * s.heads + k) * h ..][0..h];
                    for (0..half) |i| {
                        const at = s.line.axes[t][i % 3] * half + i;
                        const cv = s.m.cos[s.which][at];
                        const sv = s.m.sin[s.which][at] * s.way;
                        const a = x[i];
                        const b = x[half + i];
                        x[i] = a * cv - b * sv;
                        x[half + i] = b * cv + a * sv;
                    }
                };
            }
        };
        fn turn(self: *Self, line: *const Line, x: []F, heads: usize, way: F, near: bool) void {
            self.pool.each(line.segments.len, &Turn{ .m = self, .line = line, .x = x, .heads = heads, .way = way, .which = @intFromBool(near and self.near_turns.len > 0) });
        }
        /// Query and gate of each head, apart or together again.
        const Fuse = struct {
            fused: []F,
            q: []F,
            gates: []F,
            head: usize,
            back: bool = false,
            pub fn run(s: *const Fuse, i: usize) void {
                const h = s.head;
                const both = s.fused[i * 2 * h ..][0 .. 2 * h];
                const q = s.q[i * h ..][0..h];
                const g = s.gates[i * h ..][0..h];
                if (s.back) {
                    @memcpy(both[0..h], q);
                    @memcpy(both[h..], g);
                } else {
                    @memcpy(q, both[0..h]);
                    @memcpy(g, both[h..]);
                }
            }
        };
        /// What was seen goes through its gates; back with the pull on `seen`.
        const Shut = struct {
            gates: []const F,
            core: []F,
            seen: []F,
            wide: usize,
            back: ?[]F = null,
            pub fn run(s: *const Shut, i: usize) void {
                const w = s.wide;
                const core = s.core[i * w ..][0..w];
                const seen = s.seen[i * w ..][0..w];
                if (s.back) |to| {
                    for (to[i * w ..][0..w], core, seen, s.gates[i * w ..][0..w]) |*o, c, *d, g| {
                        const open = delta.sigmoid(g);
                        o.* = d.* * c * open * (1 - open);
                        d.* *= open;
                    }
                    return;
                }
                for (core, seen, s.gates[i * w ..][0..w]) |*c, *y, g| {
                    c.* = y.*;
                    y.* *= delta.sigmoid(g);
                }
            }
        };

        // ── Attention ───────────────────────────────────────────────────────

        const block = 64;
        const Look = struct {
            m: *Self,
            w: *const Work,
            segments: []const Segment,
            /// As `Line.beside`.
            beside: usize = 0,
            /// The pull on `seen`: then this is the way back.
            dy: ?[]const F,
            /// How many tokens it sees at most; 0: all.
            window: usize,

            /// The first token that the one at `row` of a segment sees.
            fn first(s: *const Look, row: usize) usize {
                return if (s.window == 0 or row < s.window) 0 else row + 1 - s.window;
            }
            /// From which token to before which the one at `row` sees.
            fn span(s: *const Look, row: usize, all: usize) [2]usize {
                return if (s.beside == 0) .{ s.first(row), row + 1 } else .{ 0, all };
            }
            fn parts(s: *const Look) usize {
                return @max(s.segments.len, s.beside) * s.m.shape.heads;
            }
            pub fn run(s: *const Look, part: usize) void {
                const m = s.m;
                const which = part / m.shape.heads;
                // (texts side by side begin one token apart)
                const seg: Segment = if (s.beside == 0) s.segments[which] else .{ .start = @intCast(which), .end = @intCast(which + s.segments[0].end / s.beside) };
                const head = part % m.shape.heads;
                const n = seg.end - seg.start;
                // Long lines are cut so that a block's scores fit the stack.
                var scores: [(256 << 10) / @sizeOf(F) * 4]F align(64) = undefined;
                const high: usize = @max(1, @min(block, scores.len / n));
                var row: usize = 0;
                while (row < n) : (row += high) s.rows(seg.start, head, row, @min(n, row + high), n, &scores);
            }
            /// `n`: tokens of the text. A row sees those up to `end`.
            fn rows(s: *const Look, start: usize, head: usize, top: usize, last: usize, n: usize, scores: []F) void {
                const end = if (s.beside == 0) last else n;
                const m = s.m;
                const h = m.shape.head;
                const heads = m.shape.heads;
                const size = heads * h;
                const group = head * m.shape.groups / heads;
                const thin = m.shape.groups * h;
                // From one token of the text to its next.
                const wide = size * @max(1, s.beside);
                const narrow = thin * @max(1, s.beside);
                const count = last - top;
                const root: F = @floatCast(m.shape.looks());
                const cap: F = @floatCast(m.shape.look_cap);
                const q = s.w.q[start * size + top * wide + head * h ..].ptr;
                const k = s.w.k[start * thin + group * h ..].ptr;
                const v = s.w.v[start * thin + group * h ..].ptr;
                @memset(scores[0 .. count * end], 0);
                (M.Product{ .rows = count, .cols = end, .depth = h, .scale = root, .a = q, .a_stride = wide, .b = .of(k, narrow), .b_turned = true, .c = scores.ptr, .c_stride = end }).range(m.isa, 0, count, 0, end);
                for (0..count) |i| {
                    const line = scores[i * end ..][0..end];
                    const from_here, const to_here = s.span(top + i, end);
                    const seen = line[from_here..to_here];
                    if (cap > 0) for (seen) |*x| {
                        x.* = cap * std.math.tanh(x.* / cap);
                    };
                    _ = M.softmax(seen);
                    @memset(line[0..from_here], 0);
                    @memset(line[to_here..], 0);
                }
                const at = start * size + top * wide + head * h;
                const dy = s.dy orelse {
                    const y = s.w.seen[at..].ptr;
                    for (0..count) |i| @memset((y + i * wide)[0..h], 0);
                    return (M.Product{ .rows = count, .cols = h, .depth = end, .a = scores.ptr, .a_stride = end, .b = .of(v, narrow), .c = y, .c_stride = wide }).range(m.isa, 0, count, 0, h);
                };
                const d = dy[at..].ptr;
                const from = start * size + head * h;
                (M.Product{ .rows = end, .cols = h, .depth = count, .a = scores.ptr, .a_stride = end, .a_turned = true, .b = .of(d, wide), .c = m.d_heads[2][from..].ptr, .c_stride = wide }).range(m.isa, 0, end, 0, h);
                var pull: [(256 << 10) / @sizeOf(F) * 4]F align(64) = undefined;
                @memset(pull[0 .. count * end], 0);
                (M.Product{ .rows = count, .cols = end, .depth = h, .a = d, .a_stride = wide, .b = .of(v, narrow), .b_turned = true, .c = &pull, .c_stride = end }).range(m.isa, 0, count, 0, end);
                for (0..count) |i| {
                    const from_here, const to_here = s.span(top + i, end);
                    const p = scores[i * end ..][from_here..to_here];
                    const g = pull[i * end ..][from_here..end];
                    const mean: F = @floatCast(M.sumProduct(p, g[0..p.len]));
                    for (g[0..p.len], p) |*o, x| o.* = (o.* - mean) * x;
                    @memset(g[p.len..], 0);
                    @memset(pull[i * end ..][0..from_here], 0);
                }
                if (cap > 0) {
                    // The scores once more, as they were before the bounds.
                    @memset(scores[0 .. count * end], 0);
                    (M.Product{ .rows = count, .cols = end, .depth = h, .scale = root, .a = q, .a_stride = wide, .b = .of(k, narrow), .b_turned = true, .c = scores.ptr, .c_stride = end }).range(m.isa, 0, count, 0, end);
                    for (pull[0 .. count * end], scores[0 .. count * end]) |*o, x| {
                        const bent = std.math.tanh(x / cap);
                        o.* *= 1 - bent * bent;
                    }
                }
                (M.Product{ .rows = count, .cols = h, .depth = end, .scale = root, .a = &pull, .a_stride = end, .b = .of(k, narrow), .c = m.d_heads[0][at..].ptr, .c_stride = wide }).range(m.isa, 0, count, 0, h);
                (M.Product{ .rows = end, .cols = h, .depth = count, .scale = root, .a = &pull, .a_stride = end, .a_turned = true, .b = .of(q, wide), .c = m.d_heads[1][from..].ptr, .c_stride = wide }).range(m.isa, 0, end, 0, h);
            }
        };
        /// A new word and head looks at what is remembered.
        const LookBack = struct {
            m: *Self,
            w: *const Work,
            r: *const Recall,
            keys: []const F,
            values: []const F,
            window: usize,
            pub fn run(s: *const LookBack, part: usize) void {
                const shape = &s.m.shape;
                const h = shape.head;
                const head = part % shape.heads;
                const token = part / shape.heads;
                const group = head * shape.groups / shape.heads;
                const q = s.w.q[part * h ..][0..h];
                const y = s.w.seen[part * h ..][0..h];
                const runs = s.r.runs[token];
                var room: [longest_segment]F = undefined;
                const scores = room[0 .. runs[1] + runs[3]];
                const root: F = @floatCast(shape.looks());
                const far = if (s.window == 0 or scores.len <= s.window) 0 else scores.len - s.window;
                for (scores[far..], far..) |*x, i| {
                    const score = M.sumProduct(q, s.keys[at(shape, runs, i, group)..][0..h]) * root;
                    x.* = @floatCast(if (shape.look_cap > 0) shape.look_cap * std.math.tanh(score / shape.look_cap) else score);
                }
                _ = M.softmax(scores[far..]);
                @memset(y, 0);
                for (scores[far..], far..) |x, i| M.add(y, s.values[at(shape, runs, i, group)..][0..h], x);
            }
            fn at(shape: *const Shape, runs: [4]u32, i: usize, group: usize) usize {
                const place = if (i < runs[1]) runs[0] + i else runs[2] + i - runs[1];
                return (place * shape.groups + group) * shape.head;
            }
        };
        pub const longest_segment = (256 << 10) / @sizeOf(F) * 4;

        // ── A layer ─────────────────────────────────────────────────────────

        const AddRows = struct {
            to: []F,
            a: []const F,
            b: []const F,
            pub fn run(s: *const AddRows, i: usize) void {
                const w = 1024;
                const from = i * w;
                const end: usize = @min(s.to.len, from + w);
                for (s.to[from..end], s.a[from..end], s.b[from..end]) |*o, x, y| o.* = x + y;
            }
        };
        fn sum(self: *Self, to: []F, a: []const F, b: []const F) void {
            self.pool.each((to.len + 1023) / 1024, &AddRows{ .to = to, .a = a, .b = b });
        }
        const GateRows = struct {
            w: *const Work,
            inner: usize,
            bend: matrix.Bend,
            back: ?*const [3][]F = null,
            pub fn run(s: *const GateRows, i: usize) void {
                const at = i * s.inner;
                const n = s.inner;
                if (s.back) |d| return M.gateBackBy(s.bend, s.w.g[at..][0..n], s.w.u[at..][0..n], d[2][at..][0..n], d[0][at..][0..n], d[1][at..][0..n]);
                M.gateBy(s.bend, s.w.g[at..][0..n], s.w.u[at..][0..n], s.w.z[at..][0..n]);
            }
        };

        /// to = x + what a half of the layer made of it, which stands in y.
        fn join(self: *Self, half: usize, at: *const Layer(F), w: *Work, to: []F, x: []const F, y: []F, n: usize) void {
            const size = n * self.shape.width;
            if (at.after[half].there()) {
                @memcpy(w.made[half][0..size], y[0..size]);
                self.forwardNorm(&at.after[half], w.made[half], y, n);
            }
            if (self.shape.half_gain != 1) {
                const gain: F = @floatCast(self.shape.half_gain);
                for (y[0..size]) |*v| v.* *= gain;
            }
            self.sum(to[0..size], x[0..size], y[0..size]);
        }
        /// The pull on what a half made, from that on the sum, in d_x.
        fn apart(self: *Self, half: usize, at: *const Layer(F), w: *const Work, n: usize) []const F {
            const size = n * self.shape.width;
            const gain: F = @floatCast(self.shape.half_gain);
            const after = at.after[half].there();
            if (gain == 1 and !after) return self.d_x;
            const pull = self.d_half[0];
            for (pull[0..size], self.d_x[0..size]) |*o, v| o.* = v * gain;
            if (!after) return pull;
            @memset(self.d_half[1][0..size], 0);
            self.backNorm(&at.after[half], w.made[half], pull, self.d_half[1], n);
            return self.d_half[1];
        }

        fn forwardLayer(self: *Self, l: usize, w: *Work, line: *const Line, x: []const F, y: []F, learn: ?*const Learn) void {
            const s = &self.shape;
            const at = &self.layers[l];
            const n = line.tokens.len;
            self.forwardNorm(&at.first, x, w.h, n);
            if (at.still) |*still| {
                self.forwardDelta(l, w, still, line, learn);
                self.forwardLinear(l, .out_proj, w.seen, y, w.ranks[@backingInt(Module.out_proj)], n, learn);
            } else self.attend(l, w, line, y, learn);
            self.join(0, at, w, w.mid, x, y, n);
            self.forwardNorm(&at.second, w.mid, w.h2, n);
            if (s.experts > 0) experts.Experts(F).forward(self, l, &w.experts, w.h2, y, n, learn) else {
                self.forwardLinear(l, .gate_proj, w.h2, w.g, w.ranks[4], n, learn);
                self.forwardLinear(l, .up_proj, w.h2, w.u, w.ranks[5], n, learn);
                self.each(n, &GateRows{ .w = w, .inner = s.inner, .bend = s.bend });
                self.forwardLinear(l, .down_proj, w.z, y, w.ranks[6], n, learn);
            }
            self.join(1, at, w, y, w.mid, y, n);
        }
        /// y = what the heads see in w.h.
        fn attend(self: *Self, l: usize, w: *Work, line: *const Line, y: []F, learn: ?*const Learn) void {
            const s = &self.shape;
            const at = &self.layers[l];
            const n = line.tokens.len;
            const q = if (s.qk_norm) w.q0 else w.q;
            const k = if (s.qk_norm) w.k0 else w.k;
            self.forwardLinear(l, .q_proj, w.h, if (s.gated) w.fused else q, w.ranks[0], n, learn);
            if (s.gated) self.each(n * s.heads, &Fuse{ .fused = w.fused, .q = q, .gates = w.gates, .head = s.head });
            self.forwardLinear(l, .k_proj, w.h, k, w.ranks[1], n, learn);
            self.forwardLinear(l, .v_proj, w.h, w.v, w.ranks[2], n, learn);
            if (s.qk_norm) {
                self.forwardNorm(&at.q, q, w.q, n * s.heads);
                self.forwardNorm(&at.k, k, w.k, n * s.groups);
            }
            self.turn(line, w.q, s.heads, 1, at.near);
            self.turn(line, w.k, s.groups, 1, at.near);
            const looks = Look{ .m = self, .w = w, .segments = line.segments, .beside = line.beside, .dy = null, .window = if (at.near) s.window else 0 };
            if (self.recall) |r| {
                const narrow = s.groups * s.head;
                const size = self.places * narrow;
                const keys = self.keys[l * size ..][0..size];
                const known = self.known[l * size ..][0..size];
                for (r.places, 0..) |p, t| {
                    @memcpy(keys[p * narrow ..][0..narrow], w.k[t * narrow ..][0..narrow]);
                    @memcpy(known[p * narrow ..][0..narrow], w.v[t * narrow ..][0..narrow]);
                }
                if (r.runs.len > 0) self.pool.each(n * s.heads, &LookBack{ .m = self, .w = w, .r = r, .keys = keys, .values = known, .window = looks.window }) else self.pool.each(looks.parts(), &looks);
            } else self.pool.each(looks.parts(), &looks);
            if (s.gated) self.each(n, &Shut{ .gates = w.gates, .core = w.core, .seen = w.seen, .wide = s.heads * s.head });
            self.forwardLinear(l, .o_proj, w.seen, y, w.ranks[3], n, learn);
        }

        // ── Layers with a state ─────────────────────────────────────────────

        const Rule = delta.Rule(F);
        const state_modules = [_]Module{ .in_proj_qkv, .in_proj_z, .in_proj_a, .in_proj_b };
        /// The rule for one segment.
        fn ruleOf(self: *Self, w: *const Work, still: *const delta.Still(F), seg: Segment) Rule {
            const e = &self.shape.delta;
            return .{
                .s = e,
                .still = still,
                .n = seg.end - seg.start,
                .mixed = w.summed[seg.start * e.mixed() ..],
                .a = w.small[0][seg.start * e.values ..],
                .b = w.small[1][seg.start * e.values ..],
                .y = w.core[seg.start * e.out() ..],
                .room = self.states,
            };
        }
        /// w.seen = what the state gives for w.h.
        fn forwardDelta(self: *Self, l: usize, w: *Work, still: *const delta.Still(F), line: *const Line, learn: ?*const Learn) void {
            const e = &self.shape.delta;
            const n = line.tokens.len;
            for (state_modules, [_][]F{ w.mixed, w.zed, w.small[0], w.small[1] }) |module, to| self.forwardLinear(l, module, w.h, to, w.ranks[@backingInt(module)], n, learn);
            self.pool.each(delta.Sums(F).parts(e.mixed()), &delta.Sums(F){ .sums = still.sums, .kernel = e.kernel, .channels = e.mixed(), .segments = line.segments, .x = w.mixed, .out = w.summed });
            for (line.segments) |seg| {
                const rule = self.ruleOf(w, still, seg);
                self.pool.each(e.values, &rule);
            }
            self.each(n, &delta.Gated(F){ .s = e, .gain = still.gain, .eps = @floatCast(self.shape.eps), .y = w.core, .z = w.zed, .out = w.seen });
        }
        const Folding = struct {
            rule: *const Rule,
            pub fn run(s: *const Folding, t: usize) void {
                s.rule.fold(t);
            }
        };
        /// From the pull on w.seen, in `dseen`, to that on w.h, added to dh.
        fn backDelta(self: *Self, l: usize, w: *Work, still: *const delta.Still(F), line: *const Line, dseen: []F, dh: []F, learn: *const Learn) void {
            const e = &self.shape.delta;
            const n = line.tokens.len;
            self.each(n, &delta.Gated(F){ .s = e, .gain = still.gain, .eps = @floatCast(self.shape.eps), .y = w.core, .z = w.zed, .out = dseen, .back = .{ .dy = self.d_core, .dz = self.d_zed } });
            for ([_][]F{ self.d_mixed, self.d_summed }) |d| @memset(d[0 .. n * e.mixed()], 0);
            for (self.d_small) |d| @memset(d[0 .. n * e.values], 0);
            for (line.segments) |seg| {
                var rule = self.ruleOf(w, still, seg);
                rule.back = .{
                    .dy = self.d_core[seg.start * e.out() ..],
                    .mixed = self.d_summed[seg.start * e.mixed() ..],
                    .a = self.d_small[0][seg.start * e.values ..],
                    .b = self.d_small[1][seg.start * e.values ..],
                    .own = self.d_own,
                };
                self.pool.each(e.values, &rule);
                self.each(rule.n, &Folding{ .rule = &rule });
            }
            self.pool.each(delta.Sums(F).parts(e.mixed()), &delta.Sums(F){ .sums = still.sums, .kernel = e.kernel, .channels = e.mixed(), .segments = line.segments, .x = w.mixed, .out = self.d_summed, .back = self.d_mixed });
            for (state_modules, [_][]F{ self.d_mixed, self.d_zed, self.d_small[0], self.d_small[1] }) |module, pull| self.backLinear(l, module, w.h, pull, dh, w.ranks[@backingInt(module)], n, learn);
        }

        /// d_x holds the pull on the output and then that on the input.
        fn backLayer(self: *Self, l: usize, w: *Work, line: *const Line, learn: *const Learn) void {
            const s = &self.shape;
            const at = &self.layers[l];
            const n = line.tokens.len;
            const wide = s.heads * s.head;
            const narrow = s.groups * s.head;
            const dh = self.d_y;
            const second = self.apart(1, at, w, n);
            if (s.experts > 0) {
                @memset(dh[0 .. n * s.width], 0);
                experts.Experts(F).back(self, l, &w.experts, w.h2, second, dh, n, learn);
            } else {
                const dz = self.d_inner[2];
                @memset(dz[0 .. n * s.inner], 0);
                self.backLinear(l, .down_proj, w.z, second, dz, w.ranks[6], n, learn);
                self.each(n, &GateRows{ .w = w, .inner = s.inner, .bend = s.bend, .back = &self.d_inner });
                @memset(dh[0 .. n * s.width], 0);
                self.backLinear(l, .gate_proj, w.h2, self.d_inner[0], dh, w.ranks[4], n, learn);
                self.backLinear(l, .up_proj, w.h2, self.d_inner[1], dh, w.ranks[5], n, learn);
            }
            self.backNorm(&at.second, w.mid, dh, self.d_x, n);
            const made = self.apart(0, at, w, n);
            // The other half.
            if (at.still) |*still| {
                const pull = self.d_seen[0 .. n * s.delta.out()];
                @memset(pull, 0);
                self.backLinear(l, .out_proj, w.seen, made, pull, w.ranks[@backingInt(Module.out_proj)], n, learn);
                @memset(dh[0 .. n * s.width], 0);
                self.backDelta(l, w, still, line, pull, dh, learn);
                return self.backNorm(&at.first, self.between[l], dh, self.d_x, n);
            }
            const dseen = self.d_seen[0 .. n * wide];
            @memset(dseen, 0);
            self.backLinear(l, .o_proj, w.seen, made, dseen, w.ranks[3], n, learn);
            if (s.gated) self.each(n, &Shut{ .gates = w.gates, .core = w.core, .seen = dseen, .wide = wide, .back = self.d_gates });
            for (&self.d_heads) |d| @memset(d[0 .. n * wide], 0);
            const looks = Look{ .m = self, .w = w, .segments = line.segments, .beside = line.beside, .dy = dseen, .window = if (at.near) s.window else 0 };
            self.pool.each(looks.parts(), &looks);
            const dk = self.fold(0, self.d_heads[1], n);
            const dv = self.fold(1, self.d_heads[2], n);
            var dq = self.d_heads[0];
            self.turn(line, dq, s.heads, -1, at.near);
            self.turn(line, dk, s.groups, -1, at.near);
            var dk0 = dk;
            if (s.qk_norm) {
                // d_heads 1 and 2 are free again.
                const q0 = self.d_heads[1];
                const k0 = self.d_heads[2];
                @memset(q0[0 .. n * wide], 0);
                @memset(k0[0 .. n * narrow], 0);
                self.backNorm(&at.q, w.q0, dq, q0, n * s.heads);
                self.backNorm(&at.k, w.k0, dk, k0, n * s.groups);
                dq = q0;
                dk0 = k0;
            }
            if (s.gated) {
                self.each(n * s.heads, &Fuse{ .fused = self.d_fused, .q = dq, .gates = self.d_gates, .head = s.head, .back = true });
                dq = self.d_fused;
            }
            @memset(dh[0 .. n * s.width], 0);
            self.backLinear(l, .q_proj, w.h, dq, dh, w.ranks[0], n, learn);
            self.backLinear(l, .k_proj, w.h, dk0, dh, w.ranks[1], n, learn);
            self.backLinear(l, .v_proj, w.h, dv, dh, w.ranks[2], n, learn);
            self.backNorm(&at.first, self.between[l], dh, self.d_x, n);
        }
        /// Heads that share a key add up their pulls.
        const Fold = struct {
            from: []const F,
            to: []F,
            heads: usize,
            groups: usize,
            head: usize,
            pub fn run(s: *const Fold, t: usize) void {
                const to = s.to[t * s.groups * s.head ..][0 .. s.groups * s.head];
                @memset(to, 0);
                for (0..s.heads) |h| {
                    const g = h * s.groups / s.heads;
                    M.add(to[g * s.head ..][0..s.head], s.from[(t * s.heads + h) * s.head ..][0..s.head], 1);
                }
            }
        };
        fn fold(self: *Self, which: usize, from: []const F, n: usize) []F {
            const s = &self.shape;
            self.each(n, &Fold{ .from = from, .to = self.d_groups[which], .heads = s.heads, .groups = s.groups, .head = s.head });
            return self.d_groups[which];
        }

        // ── The whole ───────────────────────────────────────────────────────

        fn check(self: *Self) error{Stopped}!void {
            if (self.stop) |s| if (s.ask(s.context)) return error.Stopped;
        }
        /// The words of a line as vectors, and what the eyes see at the
        /// places of its pictures.
        pub fn lookUp(self: *Self, line: *const Line, x: []F, learn: ?*const Learn) void {
            self.lookUpWords(line, x, learn);
            if (line.pictures.len > 0) self.eyes.?.see(self, line, x, learn);
        }
        pub fn lookUpWords(self: *Self, line: *const Line, x: []F, learn: ?*const Learn) void {
            const w = self.shape.width;
            if (line.vectors.len > 0) {
                std.debug.assert(line.vectors.len == line.tokens.len * w and self.table != .param);
                for (x[0..line.vectors.len], line.vectors) |*to, v| to.* = v;
            } else {
                const rows: matrix.Rows(F) = switch (self.table) {
                    .plain => |r| r,
                    .param => |p| .of(self.params[p].w.ptr, w),
                    .packed_rows => unreachable,
                };
                for (line.tokens, 0..) |token, t| {
                    const to = x[t * w ..][0..w];
                    const from = rows.part(token, 0, to);
                    if (from.ptr != to.ptr) @memcpy(to, from);
                    if (self.shape.word_gain != 1) for (to) |*v| {
                        v.* *= @floatCast(self.shape.word_gain);
                    };
                }
            }
            const k = learn orelse return;
            if (k.noise == 0) return;
            const key = random.mix(k.key, 0);
            for (line.segments) |seg| {
                const size = k.noise / @sqrt(@as(f64, @floatFromInt((seg.end - seg.start) * w)));
                for (x[seg.start * w .. seg.end * w], seg.start * w..) |*v, i| v.* += @floatCast((random.unit(key, i) * 2 - 1) * size);
            }
        }

        const WordRows = struct {
            m: *Self,
            targets: []const i32,
            /// Null: only the losses.
            learn: ?*const Learn,
            pub fn run(s: *const WordRows, i: usize) void {
                const v = s.m.shape.vocab;
                const row = s.m.logits[i * v ..][0..v];
                const cap: F = @floatCast(s.m.shape.score_cap);
                if (cap > 0) s.m.within(row);
                const kept: []F = if (cap > 0 and s.learn != null) s.m.capped[i * v ..][0..v] else &.{};
                if (kept.len > 0) @memcpy(kept, row);
                const word = s.m.pick_at + i;
                const smoothing = if (s.learn) |k| k.smoothing else 0;
                const target: usize = @intCast(s.targets[s.m.picks[word]]);
                const right = row[target];
                var total: f64 = 0;
                if (smoothing > 0) for (row) |x| {
                    total += x;
                };
                const follow = if (s.learn) |k| k.follow else null;
                const part: f64 = if (follow) |o| o.share else 0;
                const other: []F = if (follow != null) s.m.asked[i * v ..][0..v] else &.{};
                // The sum of the other's chances times the log of its and of
                // our own chances.
                var theirs: f64 = 0;
                var ours: f64 = 0;
                if (follow != null) {
                    if (cap > 0) s.m.within(other);
                    _ = M.softmax(other);
                    for (other, row) |p, x| if (p > 0) {
                        theirs += p * @log(@as(f64, p));
                        ours += @as(f64, p) * x;
                    };
                }
                const top: f64 = M.softmax(row);
                const even = 1 / @as(f64, @floatFromInt(v));
                const usual = (1 - smoothing) * (top - right) + if (smoothing > 0) smoothing * (top - total * even) else 0;
                s.m.row_loss[word] = (1 - part) * usual + part * (theirs - ours + top);
                const k = s.learn orelse return;
                const by = if (k.judge == null) k.scale else s.m.pulls[word];
                const scale: F = @floatCast(by);
                const share: F = @floatCast((1 - part) * smoothing * even);
                for (row) |*x| x.* = (x.* - share) * scale;
                if (follow != null) M.add(row, other, @floatCast(-part * by));
                row[target] -= @floatCast((1 - part) * (1 - smoothing) * by);
                if (kept.len > 0) for (row, kept) |*x, y| {
                    x.* *= 1 - (y / cap) * (y / cap);
                };
            }
        };
        /// Keeps the scores of words within the shape's bounds.
        fn within(self: *const Self, row: []F) void {
            const cap: F = @floatCast(self.shape.score_cap);
            for (row) |*x| x.* = cap * std.math.tanh(x.* / cap);
        }
        /// Fills `picks`; the number of words that count.
        fn pick(self: *Self, line: *const Line) usize {
            var n: usize = 0;
            for (line.targets, 0..) |t, i| if (t >= 0) {
                self.picks[n] = @intCast(i);
                n += 1;
            };
            return n;
        }
        /// The last matrix: a row for each word.
        pub fn lastMatrix(self: *Self) matrix.Rows(F) {
            return self.outWeight();
        }
        fn outWeight(self: *Self) matrix.Rows(F) {
            const w = if (self.shape.tied) &self.table else &self.out;
            return switch (w.*) {
                .plain => |r| r,
                .param => |p| .of(self.params[p].w.ptr, self.shape.width),
                .packed_rows => unreachable,
            };
        }
        /// Sum of the losses of the words that count. With `learn`, d_x gets
        /// the pull on the last layer's output.
        fn words(self: *Self, line: *const Line, x: []const F, learn: ?*const Learn) f64 {
            const s = &self.shape;
            const w = s.width;
            const n = self.pickNormed(line, x);
            if (learn != null) @memset(self.d_picked[0 .. n * w], 0);
            if (learn) |k| if (k.judge) |j| {
                self.wordScores(line, n, null);
                j.weigh(j.context, line, self.row_loss[0..n], self.pulls[0..n]);
            };
            self.wordScores(line, n, learn);
            var total: f64 = 0;
            for (self.row_loss[0..n]) |v| total += v;
            if (self.crew) |c| c.count(line, self.row_loss[0..n]);
            if (learn != null) self.giveBack(line, x, n);
            return total;
        }
        /// Fills `picks`, and `picked` with the last layer's output there,
        /// normed.
        fn pickNormed(self: *Self, line: *const Line, x: []const F) usize {
            const w = self.shape.width;
            const n = self.pick(line);
            for (self.picks[0..n], 0..) |t, i| M.norm(x[t * w ..][0..w], self.values(&self.last), @floatCast(self.shape.eps), self.picked[i * w ..][0..w]);
            return n;
        }
        /// d_x gets the pull on the last layer's output, from that on `picked`.
        fn giveBack(self: *Self, line: *const Line, x: []const F, n: usize) void {
            const w = self.shape.width;
            @memset(self.d_x[0 .. line.tokens.len * w], 0);
            const g = self.gradient(self.last.param);
            for (self.picks[0..n], 0..) |t, i| M.normBack(x[t * w ..][0..w], self.values(&self.last), @floatCast(self.shape.eps), self.d_picked[i * w ..][0..w], self.d_x[t * w ..][0..w], g);
        }
        /// What the model makes of the texts of a line up to each token that
        /// has a target: `width` numbers for each. `learn`: with the dropout
        /// and the noise of that pass.
        pub fn vectors(self: *Self, line: *const Line, learn: ?*const Learn, out: []F) error{Stopped}!void {
            std.debug.assert(line.tokens.len <= self.most);
            self.lookUp(line, self.between[0], learn);
            for (0..self.shape.layers) |l| {
                try self.check();
                self.forwardLayer(l, &self.work[0], line, self.between[l], self.between[l + 1], learn);
            }
            const n = self.pickNormed(line, self.between[self.shape.layers]);
            @memcpy(out[0 .. n * self.shape.width], self.picked[0 .. n * self.shape.width]);
        }
        /// Adds the gradients that come of these pulls on the vectors.
        pub fn trainVectors(self: *Self, line: *const Line, how: *const Learn, pulls_on: []const F) error{Stopped}!void {
            try self.goUp(line, how);
            const x = self.between[self.shape.layers];
            const n = self.pickNormed(line, x);
            @memcpy(self.d_picked[0 .. n * self.shape.width], pulls_on[0 .. n * self.shape.width]);
            self.giveBack(line, x, n);
            try self.goDown(line, how);
        }

        /// Vectors and pulls in one pass: `by` stands behind the last layer.
        pub fn trainRead(self: *Self, line: *const Line, how: *const Learn, by: *const Reader(F)) error{Stopped}!void {
            try self.goUp(line, how);
            const x = self.between[self.shape.layers];
            const n = self.pickNormed(line, x);
            const size = n * self.shape.width;
            @memcpy(by.vectors[0..size], self.picked[0..size]);
            by.weigh(by.context, n);
            @memcpy(self.d_picked[0..size], by.pulls[0..size]);
            self.giveBack(line, x, n);
            try self.goDown(line, how);
        }
        /// After a pass that learned from a line of vectors: the pull on them,
        /// for what made them.
        pub fn pullIn(self: *Self, line: *const Line, out: []F) Error!void {
            @memcpy(out[0..line.vectors.len], self.d_x[0..line.vectors.len]);
        }
        /// After `read`: the normed vectors of these tokens of the line.
        pub fn heard(self: *Self, tokens: []const u32, out: []F) Error!void {
            const w = self.shape.width;
            const x = self.between[self.shape.layers];
            for (tokens, 0..) |t, i| M.norm(x[t * w ..][0..w], self.values(&self.last), @floatCast(self.shape.eps), out[i * w ..][0..w]);
        }
        /// After `read`: what each word gets for the token `t`.
        pub fn wordsAt(self: *Self, t: u32, out: []F) Error!void {
            const s = &self.shape;
            const h = self.picked[0..s.width];
            try self.heard(&.{t}, h);
            @memset(out[0..s.vocab], 0);
            self.product(.{ .rows = 1, .cols = s.vocab, .depth = s.width, .a = h.ptr, .a_stride = s.width, .b = self.outWeight(), .b_turned = true, .c = out.ptr, .c_stride = s.vocab });
        }
        /// The row of the last matrix that belongs to a word.
        pub fn lastRow(self: *Self, word: u32, out: []F) void {
            const from = self.outWeight().part(word, 0, out);
            if (from.ptr != out.ptr) @memcpy(out, from);
        }

        /// The losses of the picked words; with `learn` also the pulls on them.
        fn wordScores(self: *Self, line: *const Line, n: usize, learn: ?*const Learn) void {
            const s = &self.shape;
            const w = s.width;
            const weight = self.outWeight();
            self.pick_at = 0;
            while (self.pick_at < n) : (self.pick_at += self.logit_rows) {
                const count: usize = @min(self.logit_rows, n - self.pick_at);
                const from = self.picked[self.pick_at * w ..].ptr;
                @memset(self.logits[0 .. count * s.vocab], 0);
                self.product(.{ .rows = count, .cols = s.vocab, .depth = w, .scale = @floatCast(s.score_gain), .a = from, .a_stride = w, .b = weight, .b_turned = true, .c = self.logits.ptr, .c_stride = s.vocab });
                if (learn) |k| if (k.follow) |o| {
                    for (self.asked_from[0 .. count * w], o.vectors[self.pick_at * w ..][0 .. count * w]) |*to, x| to.* = x;
                    @memset(self.asked[0 .. count * s.vocab], 0);
                    self.product(.{ .rows = count, .cols = s.vocab, .depth = w, .scale = @floatCast(s.score_gain), .a = self.asked_from.ptr, .a_stride = w, .b = weight, .b_turned = true, .c = self.asked.ptr, .c_stride = s.vocab });
                };
                self.pool.each(count, &WordRows{ .m = self, .targets = line.targets, .learn = learn });
                if (learn == null) continue;
                self.product(.{ .rows = count, .cols = w, .depth = s.vocab, .scale = @floatCast(s.score_gain), .a = self.logits.ptr, .a_stride = s.vocab, .b = weight, .c = self.d_picked[self.pick_at * w ..].ptr, .c_stride = w });
                const own = if (s.tied) self.table else self.out;
                if (own == .param) self.product(.{ .rows = s.vocab, .cols = w, .depth = count, .scale = @floatCast(s.score_gain), .a = self.logits.ptr, .a_stride = s.vocab, .a_turned = true, .b = .of(from, w), .c = self.params[own.param].g.ptr, .c_stride = w });
            }
        }

        /// The loss of a line, summed over its words that count; nothing is
        /// learned.
        pub fn loss(self: *Self, line: *const Line) error{Stopped}!f64 {
            std.debug.assert(line.tokens.len <= self.most);
            self.lookUp(line, self.between[0], null);
            for (0..self.shape.layers) |l| {
                try self.check();
                self.forwardLayer(l, &self.work[0], line, self.between[l], self.between[l + 1], null);
            }
            return self.words(line, self.between[self.shape.layers], null);
        }
        /// Only up to the last layer; `draw` comes after it.
        pub fn pass(self: *Self, line: *const Line) error{Stopped}!void {
            self.lookUp(line, self.between[0], null);
            for (0..self.shape.layers) |l| {
                try self.check();
                self.forwardLayer(l, &self.work[0], line, self.between[l], self.between[l + 1], null);
            }
        }
        /// As `pass`, and keeps what `taps` asks for.
        pub fn passTaps(self: *Self, line: *const Line, taps: *const Taps(F)) error{Stopped}!void {
            const n = line.tokens.len * self.shape.width;
            self.lookUp(line, self.between[0], null);
            for (0..self.shape.layers) |l| {
                try self.check();
                if (taps.wants(l)) taps.keep(l, self.between[l][0..n], self.shape.width);
                self.forwardLayer(l, &self.work[0], line, self.between[l], self.between[l + 1], null);
            }
            const x = self.between[self.shape.layers][0..n];
            taps.keep(self.shape.layers, x, self.shape.width);
            @memcpy(taps.last[0..n], x);
            self.normLast(taps.last[0..n]);
        }
        /// Rows of what the last layer made, through the last norm.
        pub fn normLast(self: *const Self, x: []F) void {
            const w = self.shape.width;
            for (0..x.len / w) |i| M.norm(x[i * w ..][0..w], self.values(&self.last), @floatCast(self.shape.eps), x[i * w ..][0..w]);
        }
        /// Reads a line and remembers it. `draw` comes after it.
        pub fn read(self: *Self, line: *const Line, r: *const Recall) error{Stopped}!void {
            self.recall = r;
            defer self.recall = null;
            try self.pass(line);
        }
        /// A word after each of these tokens of the line that was read, by its
        /// chance: `sharp` is one over the temperature, `key` tells one draw
        /// from another. Only the first `count` words of the table are used.
        pub fn draw(self: *Self, tokens: []const u32, keys: []const u64, sharp: f64, count: usize, out: []u32) error{Stopped}!void {
            const s = &self.shape;
            const w = s.width;
            const x = self.between[s.layers];
            var first: usize = 0;
            while (first < tokens.len) : (first += self.logit_rows) {
                const n: usize = @min(self.logit_rows, tokens.len - first);
                for (tokens[first..][0..n], 0..) |t, i| M.norm(x[t * w ..][0..w], self.values(&self.last), @floatCast(s.eps), self.picked[i * w ..][0..w]);
                @memset(self.logits[0 .. n * s.vocab], 0);
                self.product(.{ .rows = n, .cols = s.vocab, .depth = w, .scale = @floatCast(s.score_gain), .a = self.picked.ptr, .a_stride = w, .b = self.outWeight(), .b_turned = true, .c = self.logits.ptr, .c_stride = s.vocab });
                self.pool.each(n, &Draw{ .logits = self.logits, .line = s.vocab, .count = count, .keys = keys[first..], .sharp = @floatCast(sharp), .cap = @floatCast(s.score_cap), .out = out[first..] });
            }
        }
        const Draw = struct {
            logits: []const F,
            line: usize,
            count: usize,
            keys: []const u64,
            sharp: f32,
            cap: f32,
            out: []u32,
            pub fn run(d: *const Draw, row: usize) void {
                var best: f32 = -std.math.inf(f32);
                const cap = d.cap;
                d.out[row] = 0;
                for (d.logits[row * d.line ..][0..d.count], 0..) |x, i| {
                    const score: f32 = @floatCast(x);
                    const y = (if (cap > 0) cap * std.math.tanh(score / cap) else score) * d.sharp + luck(d.keys[row], @intCast(i));
                    if (y > best) {
                        best = y;
                        d.out[row] = @intCast(i);
                    }
                }
            }
        };

        /// As `loss`, and adds the gradients of `scale` times it to `g` of
        /// every parameter. After error.Stopped the gradients are of no use.
        pub fn train(self: *Self, line: *const Line, how: *const Learn) error{Stopped}!f64 {
            try self.goUp(line, how);
            const total = self.words(line, self.between[self.shape.layers], how);
            try self.goDown(line, how);
            return total;
        }
        fn goUp(self: *Self, line: *const Line, how: *const Learn) error{Stopped}!void {
            std.debug.assert(line.tokens.len <= self.most);
            self.lookUp(line, self.between[0], how);
            for (0..self.shape.layers) |l| {
                try self.check();
                self.forwardLayer(l, self.workOf(l), line, self.between[l], self.between[l + 1], how);
            }
        }
        /// From the pull on the last output, in d_x, to all gradients.
        fn goDown(self: *Self, line: *const Line, how: *const Learn) error{Stopped}!void {
            const s = &self.shape;
            const w = s.width;
            var l = s.layers;
            while (l > 0) {
                l -= 1;
                try self.check();
                // The last layer's work is still there.
                if (self.recompute != .off and l + 1 < s.layers) self.forwardLayer(l, self.workOf(l), line, self.between[l], self.d_y, how);
                self.backLayer(l, self.workOf(l), line, how);
            }
            if (line.pictures.len > 0) self.eyes.?.back(self, line, self.d_x, how);
            if (self.table == .param) {
                const g = self.params[self.table.param].g;
                for (line.tokens, 0..) |token, t| M.add(g[token * w ..][0..w], self.d_x[t * w ..][0..w], @floatCast(s.word_gain));
            }
        }
        fn workOf(self: *Self, l: usize) *Work {
            return &self.work[if (self.work.len == 1) 0 else l];
        }
    };
}

/// A packed row to numbers. The common 4-bit kind has a fast way.
pub fn unpackRow(kind: quantize.Type, bytes: []const u8, out: anytype) void {
    const F = @typeInfo(@TypeOf(out)).pointer.child;
    if (kind == .q4_0) {
        var i: usize = 0;
        while (i * 32 < out.len) : (i += 1) {
            const b = bytes[i * 18 ..][0..18];
            const scale: f32 = @as(f16, @bitCast(std.mem.readInt(u16, b[0..2], .little)));
            const both: @Vector(16, u8) = b[2..18].*;
            const low: @Vector(16, i8) = @bitCast(both & @as(@Vector(16, u8), @splat(15)));
            const high: @Vector(16, i8) = @bitCast(both >> @splat(4));
            const eight: @Vector(16, i8) = @splat(8);
            const s: @Vector(16, F) = @splat(scale);
            out[i * 32 ..][0..16].* = @as(@Vector(16, F), @floatFromInt(low - eight)) * s;
            out[i * 32 + 16 ..][0..16].* = @as(@Vector(16, F), @floatFromInt(high - eight)) * s;
        }
        return;
    }
    if (F == f32) return quantize.decodeRow(kind, bytes, out) catch @memset(out, 0);
    var part: [256]f32 = undefined;
    const size: usize = @intCast(kind.rowBytes(256) catch unreachable);
    var i: usize = 0;
    while (i < out.len) : (i += 256) {
        const n: usize = @min(256, out.len - i);
        quantize.decodeRow(kind, bytes[i / 256 * size ..][0..@intCast(kind.rowBytes(n) catch unreachable)], part[0..n]) catch @memset(&part, 0);
        for (out[i..][0..n], part[0..n]) |*o, x| o.* = x;
    }
}
