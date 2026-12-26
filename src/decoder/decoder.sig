//! The forward pass of the family, and the processor's memory of what was
//! read. The first layers run on the processor and the rest, when there is a
//! card, on the card.
const std = @import("std");
const matrix = @import("train").matrix.Matrix(f32);
const exported = @import("model_export");
const Pool = @import("task_pool").Pool;
const rows = @import("rows.sig");
const model = @import("model.sig");
const card = @import("card.sig");
const kept = @import("kept.sig");
const adapter = @import("adapter.sig");
const Model = model.Model;
const Storage = exported.Storage;

/// Tokens the processor reads at once.
pub const batch = 128;

/// Where a token stands: in which conversation, and there.
pub const Row = extern struct { slot: u32, place: u32 };
/// How much of each adapter a conversation gets.
pub const Strengths = [adapter.most]f32;
pub const Plan = struct {
    /// Places of each conversation, and how many there may be at once.
    context: usize,
    slots: usize = 1,
    kind: kept.Kind = .f16,
    /// Tokens of a prompt read at once; cut to what there are kernels for.
    batch: usize = card.batch,
    /// Tokens of an answer that are guessed at once.
    ahead: usize = 0,
    /// The experts of this many of the first layers stay with the processor,
    /// also when the rest of the layer is on the card.
    experts_here: usize = 0,
};
/// Whether a layer that may be on the card has its experts here.
pub fn expertsHere(m: *const Model, plan: Plan, layer: usize) bool {
    return layer < plan.experts_here and m.layers[layer].router.out > 0;
}
pub const Ask = struct {
    tokens: []const u32,
    rows: []const Row,
    /// Tokens of a prompt: they follow each other in one conversation, and
    /// the card may round a little more. Others are each of any conversation,
    /// and what one gives does not depend on the rest.
    prompt: bool = false,
    scores: enum { none, last, each } = .each,
    /// Where they go, a line for each row, if not to `Decoder.logits`.
    to: ?[]f32 = null,
};

pub const Decoder = struct {
    m: *const Model,
    engine: rows.Engine,
    card: *card.Part,
    /// Tokens read at once, and layers on the processor.
    batch: usize,
    own: usize,
    plan: Plan,
    shape: kept.Shape,
    /// Keys and values: layer, slot, keys then values, group.
    memory: []align(2) u8,
    /// For each slot.
    strengths: []Strengths,
    /// What the first matrix of an adapter gives, and the second.
    small: []f32,
    large: []f32,

    /// A row of numbers for each token.
    x: []f32,
    normed: []f32,
    q: []f32,
    k: []f32,
    v: []f32,
    mixed: []f32,
    gate: []f32,
    up: []f32,
    /// Cosine and sine of each pair, for every place of the batch; then the
    /// same for layers that see a window.
    turns: [][2]f32,
    scores: []f32,
    /// For experts: what each token gives to each, the rows of one expert,
    /// and the sum of their answers.
    shares: []f32,
    gathered: []f32,
    summed: []f32,
    taken: std.atomic.Value(u32) = .init(0),
    /// A line for each row that was asked for.
    logits: []f32,

    /// `p`: open already.
    pub fn bytesFor(m: *const Model, p: *const card.Part, plan: Plan, threads: usize) usize {
        const wide = m.heads * m.head;
        const narrow = m.groups * m.head;
        const rank, const out = adapted(m);
        const numbers = batch * (2 * m.width + 2 * wide + 2 * narrow + m.inner + rank + out + @max(m.inner, m.experts) + if (m.experts > 0) 2 * m.width + m.experts else 0) + batchOf(p, plan) * (m.width + 2 * m.head) + threads * scoreRoom(plan.context) + linesOf(plan) * m.vocabulary + plan.slots * adapter.most;
        return ownOf(m, p) * plan.slots * shapeOf(m, plan).slotBytes() + numbers * 4 + (1 + rows.Engine.roomFor(batch, @max(m.width, @max(wide, m.inner)))) * @sizeOf(rows.Engine.Room) + 4096;
    }
    fn shapeOf(m: *const Model, plan: Plan) kept.Shape {
        return .of(plan.kind, m.head, m.groups, plan.context);
    }
    /// The largest rank and result among the adapters.
    fn adapted(m: *const Model) struct { usize, usize } {
        var rank: usize = 0;
        var out: usize = 0;
        for (m.layers) |*l| inline for (@typeInfo(model.Layer).@"struct".field_names) |name| {
            if (@FieldType(model.Layer, name) == model.Matrix) for (@field(l, name).added) |*a| {
                rank = @max(rank, a.down.out);
                out = @max(out, a.up.out);
            };
        };
        return .{ rank, out };
    }
    fn batchOf(p: *const card.Part, plan: Plan) usize {
        return @max(@min(plan.batch, if (p.m != null) @as(usize, card.batch) else batch), linesOf(plan));
    }
    /// How many tokens may be read other than as a prompt.
    pub fn linesOf(plan: Plan) usize {
        return @max(plan.slots * (1 + plan.ahead), 4);
    }
    fn ownOf(m: *const Model, p: *const card.Part) usize {
        return if (p.m != null) p.first else m.layers.len;
    }
    fn scoreRoom(context: usize) usize {
        return std.mem.alignForward(usize, context, 8) + 16;
    }

    pub fn open(d: *Decoder, m: *const Model, p: *card.Part, pool: *Pool, plan: Plan, space: *Storage) error{WorkspaceFull}!void {
        const wide = m.heads * m.head;
        const narrow = m.groups * m.head;
        const rank, const out = adapted(m);
        const shape = shapeOf(m, plan);
        const room = rows.Engine.roomFor(batch, @max(m.width, @max(wide, m.inner)));
        d.* = .{
            .m = m,
            .engine = .{ .pool = pool, .room = try space.take(rows.Engine.Room, room) },
            .card = p,
            .batch = @min(plan.batch, batchOf(p, plan)),
            .own = ownOf(m, p),
            .plan = plan,
            .shape = shape,
            .memory = @alignCast(std.mem.sliceAsBytes(try space.take(f16, ownOf(m, p) * plan.slots * shape.slotBytes() / 2))),
            .strengths = try space.take(Strengths, plan.slots),
            .small = try space.take(f32, batch * rank),
            .large = try space.take(f32, batch * out),
            .x = try space.take(f32, batchOf(p, plan) * m.width),
            .normed = try space.take(f32, batch * m.width),
            .q = try space.take(f32, batch * wide),
            .k = try space.take(f32, batch * narrow),
            .v = try space.take(f32, batch * narrow),
            .mixed = try space.take(f32, batch * @max(wide, m.width)),
            .gate = try space.take(f32, batch * m.inner),
            .up = try space.take(f32, batch * @max(m.inner, m.experts)),
            .turns = try space.take([2]f32, batchOf(p, plan) * m.head),
            .scores = try space.take(f32, (pool.helpers + 1) * scoreRoom(plan.context)),
            .shares = try space.take(f32, batch * m.experts),
            .gathered = try space.take(f32, if (m.experts > 0) batch * m.width else 0),
            .summed = try space.take(f32, if (m.experts > 0) batch * m.width else 0),
            .logits = try space.take(f32, linesOf(plan) * m.vocabulary),
        };
        @memset(d.strengths, @splat(0));
    }

    /// `stop` is asked before each layer.
    pub fn read(d: *Decoder, ask: Ask, stop: anytype) (error{Cancelled} || card.Error)!void {
        const m = d.m;
        const n = ask.tokens.len;
        const half = m.turns[0].len;
        const line = @max(d.batch, linesOf(d.plan));
        std.debug.assert(n > 0 and n == ask.rows.len and n <= if (ask.prompt) d.batch else linesOf(d.plan));
        // The types were checked when the file was opened.
        for (ask.tokens, 0..) |t, i| exported.quantize.decodeRow(m.words.type, m.words.row(t), d.x[i * m.width ..][0..m.width]) catch unreachable;
        if (m.word_gain != 1) for (d.x[0 .. n * m.width]) |*x| {
            x.* *= m.word_gain;
        };
        for (m.turns, 0..) |speeds, which| for (ask.rows, 0..) |row, i| for (d.turns[(which * line + i) * half ..][0..half], speeds) |*to, speed| {
            const a = @as(f64, @floatFromInt(row.place)) * speed;
            to.* = .{ @floatCast(@cos(a) * m.turn_gain), @floatCast(@sin(a) * m.turn_gain) };
        };
        const scored = ask.to orelse d.logits;
        var from: usize = 0;
        while (from < n) : (from += batch) {
            const some: Some = .{ .d = d, .rows = ask.rows[from..@min(n, from + batch)], .turns = d.turns[from * half ..], .line = line * half, .x = d.x[from * m.width ..] };
            for (m.layers[0..d.own], 0..) |*l, index| {
                if (stop.now()) return error.Cancelled;
                some.layer(l, index);
            }
            if (d.card.m != null or ask.scores == .none or ask.scores == .last and from + batch < n) continue;
            const first = if (ask.scores == .last) some.rows.len - 1 else 0;
            some.normAll(m.norm);
            d.engine.product(&m.out, some.rows.len - first, d.normed[first * m.width ..], &.{}, scored[if (ask.scores == .last) 0 else from * m.vocabulary..]);
        }
        if (d.card.m != null) try d.card.read(d.x[0 .. n * m.width], d.turns, line, ask, d.strengths, Host{ .d = d }, stop, scored);
        const lines: usize = switch (ask.scores) {
            .none => 0,
            .last => 1,
            .each => n,
        };
        if (m.out_gain != 1) for (scored[0 .. lines * m.vocabulary]) |*x| {
            x.* *= m.out_gain;
        };
    }
    /// Whether the processor multiplies with this matrix of a layer.
    pub fn needs(d: *const Decoder, layer: usize, comptime name: []const u8) bool {
        return layer < d.own or model.ofExperts(name) and expertsHere(d.m, d.plan, layer);
    }
    /// What the card asks for when it does not have a layer's experts.
    const Host = struct {
        d: *Decoder,
        /// `x`: rows after the norm, and then what the experts gave them.
        pub fn experts(h: Host, layer: usize, x: []f32) void {
            const width = h.d.m.width;
            var from: usize = 0;
            while (from < x.len) : (from += batch * width) {
                const some = x[from..@min(x.len, from + batch * width)];
                @memcpy(h.d.normed[0..some.len], some);
                h.d.toExperts(&h.d.m.layers[layer], some.len / width);
                @memcpy(some, h.d.normed[0..some.len]);
            }
        }
    };

    fn remembered(d: *const Decoder, layer: usize, slot: usize, group: usize) kept.Group {
        const size = d.shape.groupBytes();
        return .{ .shape = d.shape, .bytes = @alignCast(d.memory[((layer * d.plan.slots + slot) * 2 * d.m.groups + group) * size ..][0..size]) };
    }
    /// Bytes of a group's memory of any layer, keys counted before values.
    pub fn take(d: *Decoder, layer: usize, slot: usize, group: usize, at: usize, to: []u8) card.Error!void {
        if (layer >= d.own) return d.card.take(layer - d.own, slot, group, at, to);
        @memcpy(to, d.remembered(layer, slot, group).bytes[at..][0..to.len]);
    }
    pub fn put(d: *Decoder, layer: usize, slot: usize, group: usize, at: usize, from: []const u8) card.Error!void {
        if (layer >= d.own) return d.card.put(layer - d.own, slot, group, at, from);
        @memcpy(d.remembered(layer, slot, group).bytes[at..][0..from.len], from);
    }

    /// Each of the `count` rows in `normed` goes to the few experts its router
    /// likes most, and is replaced by their answers, by their shares. Rows of
    /// one expert go together.
    fn toExperts(d: *Decoder, l: *const model.Layer, count: usize) void {
        const m = d.m;
        const width = m.width;
        const inner = l.down.in;
        const scores = d.up[0 .. count * m.experts];
        d.engine.product(&l.router, count, d.normed[0 .. count * width], &.{}, scores);
        for (0..count) |i| {
            const row = scores[i * m.experts ..][0..m.experts];
            var chosen: [model.most_experts]f32 = @splat(0);
            var sum: f32 = 0;
            var most: f32 = 0;
            for (0..m.experts_used) |k| {
                const best = std.mem.findMax(f32, row);
                if (k == 0) most = row[best];
                chosen[best] = @exp(row[best] - most);
                sum += chosen[best];
                row[best] = -std.math.inf(f32);
            }
            for (row, chosen[0..m.experts]) |*to, x| to.* = x / sum;
        }
        const shares = d.shares[0 .. count * m.experts];
        @memcpy(shares, scores);
        const all = d.summed[0 .. count * width];
        @memset(all, 0);
        for (0..m.experts) |e| {
            var list: [batch]usize = undefined;
            var n: usize = 0;
            for (0..count) |i| if (shares[i * m.experts + e] > 0) {
                @memcpy(d.gathered[n * width ..][0..width], d.normed[i * width ..][0..width]);
                list[n] = i;
                n += 1;
            };
            if (n == 0) continue;
            const x = d.gathered[0 .. n * width];
            d.engine.product(&l.gate.some(e * inner, inner), n, x, &.{}, d.gate);
            d.engine.product(&l.up.some(e * inner, inner), n, x, &.{}, d.up);
            const bend: Bend = .{ .d = d, .inner = inner };
            for (0..n) |i| bend.run(i);
            d.engine.product(&l.down.some(e * width, width), n, d.gate, &.{}, d.gathered);
            for (list[0..n], 0..) |i, k| matrix.add(all[i * width ..][0..width], d.gathered[k * width ..][0..width], shares[i * m.experts + e]);
        }
        @memcpy(d.normed[0..all.len], all);
    }

    /// Tokens that the processor takes through its layers together.
    const Some = struct {
        d: *Decoder,
        rows: []const Row,
        /// Of the first of them; the second kind of layers has its own this
        /// much later.
        turns: [][2]f32,
        line: usize,
        x: []f32,

        fn layer(s: *const Some, l: *const model.Layer, index: usize) void {
            const d = s.d;
            const m = d.m;
            const n = s.rows.len;
            const normed = d.normed[0 .. n * m.width];
            s.normAll(l.attention_norm);
            s.product(&l.q, normed, l.q_bias, d.q);
            s.product(&l.k, normed, l.k_bias, d.k);
            s.product(&l.v, normed, l.v_bias, d.v);
            const keep: Keep = .{ .s = s, .l = l, .index = index };
            d.engine.pool.each(m.heads + m.groups, &keep);
            const attend: Attend = .{ .s = s, .index = index };
            d.engine.pool.each(m.heads * ((n + Attend.step - 1) / Attend.step), &attend);
            s.product(&l.o, d.mixed, l.o_bias, d.normed);
            s.addNormed(l.after_attention);

            s.normAll(l.forward_norm);
            if (l.router.out > 0) {
                d.toExperts(l, n);
            } else {
                s.product(&l.gate, normed, &.{}, d.gate);
                s.product(&l.up, normed, &.{}, d.up);
                const bend: Bend = .{ .d = d, .inner = m.inner };
                d.engine.pool.each(n, &bend);
                s.product(&l.down, d.gate, &.{}, d.normed);
            }
            s.addNormed(l.after_forward);
        }
        /// With what the adapters add for each row's conversation.
        fn product(s: *const Some, w: *const model.Matrix, x: []const f32, bias: []const f32, out: []f32) void {
            const d = s.d;
            const n = s.rows.len;
            d.engine.product(w, n, x, bias, out);
            for (w.added) |*a| {
                const rank = a.down.out;
                for (s.rows) |row| {
                    if (d.strengths[row.slot][a.adapter] != 0) break;
                } else continue;
                d.engine.product(&a.down, n, x, &.{}, d.small);
                for (s.rows, 0..) |row, i| for (d.small[i * rank ..][0..rank]) |*v| {
                    v.* *= a.scale * d.strengths[row.slot][a.adapter];
                };
                d.engine.product(&a.up, n, d.small, &.{}, d.large);
                for (s.rows, 0..) |row, i| if (d.strengths[row.slot][a.adapter] != 0) matrix.add(out[i * w.out ..][0..w.out], d.large[i * w.out ..][0..w.out], 1);
            }
        }
        /// What a part of the layer gave goes to what stood before.
        fn addNormed(s: *const Some, gain: []const f32) void {
            const m = s.d.m;
            for (0..s.rows.len) |i| {
                const row = s.d.normed[i * m.width ..][0..m.width];
                if (gain.len > 0) matrix.norm(row, gain, m.eps, row);
                matrix.add(s.x[i * m.width ..][0..m.width], row, m.part_gain);
            }
        }
        fn normAll(s: *const Some, gain: []const f32) void {
            const width = s.d.m.width;
            for (0..s.rows.len) |i| matrix.norm(s.x[i * width ..][0..width], gain, s.d.m.eps, s.d.normed[i * width ..][0..width]);
        }
        fn turn(s: *const Some, i: usize, near: bool, x: []f32) void {
            const half = s.d.m.turns[0].len;
            const t = s.turns[@intFromBool(near) * s.line + i * half ..][0..half];
            switch (s.d.m.family.turn) {
                .neighbours => for (t, 0..) |cs, p| {
                    const a = x[2 * p];
                    const b = x[2 * p + 1];
                    x[2 * p] = a * cs[0] - b * cs[1];
                    x[2 * p + 1] = a * cs[1] + b * cs[0];
                },
                .halves => for (t, x[0..half], x[half..][0..half]) |cs, *a, *b| {
                    const old = a.*;
                    a.* = old * cs[0] - b.* * cs[1];
                    b.* = old * cs[1] + b.* * cs[0];
                },
            }
        }
    };
    /// Turns the questions and keys, and puts keys and values into memory.
    const Keep = struct {
        s: *const Some,
        l: *const model.Layer,
        index: usize,
        pub fn run(keep: *const Keep, part: usize) void {
            const s = keep.s;
            const d = s.d;
            const m = d.m;
            const h = m.head;
            for (0..s.rows.len) |i| {
                if (part < m.heads) {
                    const q = d.q[(i * m.heads + part) * h ..][0..h];
                    if (keep.l.q_norm.len > 0) matrix.norm(q, keep.l.q_norm, m.eps, q);
                    s.turn(i, m.near(keep.index), q);
                    continue;
                }
                const g = part - m.heads;
                const k = d.k[(i * m.groups + g) * h ..][0..h];
                if (keep.l.k_norm.len > 0) matrix.norm(k, keep.l.k_norm, m.eps, k);
                s.turn(i, m.near(keep.index), k);
                const row = s.rows[i];
                d.remembered(keep.index, row.slot, g).put(row.place, k);
                d.remembered(keep.index, row.slot, m.groups + g).put(row.place, d.v[(i * m.groups + g) * h ..][0..h]);
            }
        }
    };
    const Attend = struct {
        /// Tokens of one part.
        const step = 8;
        s: *const Some,
        index: usize,
        pub fn run(a: *const Attend, part: usize) void {
            const s = a.s;
            const d = s.d;
            const m = d.m;
            const h = m.head;
            const head = part % m.heads;
            const first = part / m.heads * step;
            const g = head / (m.heads / m.groups);
            // One of as many rooms as there are threads.
            var room: u5 = 0;
            while (d.taken.bitSet(room, .acquire) == 1) room = @intCast((@as(usize, room) + 1) % (d.engine.pool.helpers + 1));
            defer _ = d.taken.bitReset(room, .release);
            const scores = d.scores[room * scoreRoom(d.plan.context) ..][0..scoreRoom(d.plan.context)];
            for (first..@min(first + step, s.rows.len)) |i| {
                // The places it sees: all before it, or a window of them.
                const seen = s.rows[i].place + 1;
                const keys = d.remembered(a.index, s.rows[i].slot, g);
                const values = d.remembered(a.index, s.rows[i].slot, m.groups + g);
                const lost = if (m.near(a.index)) seen -| m.window else 0;
                const q = d.q[(i * m.heads + head) * h ..][0..h];
                for (scores[lost..seen], lost..) |*to, p| to.* = keys.dot(p, q) * m.score_scale;
                _ = matrix.softmax(scores[lost..seen]);
                const out = d.mixed[(i * m.heads + head) * h ..][0..h];
                @memset(out, 0);
                for (scores[lost..seen], lost..) |w, p| values.add(p, out, w);
            }
        }
    };
    const Bend = struct {
        d: *Decoder,
        inner: usize,
        pub fn run(s: *const Bend, i: usize) void {
            const n = s.inner;
            const g = s.d.gate[i * n ..][0..n];
            const up = s.d.up[i * n ..][0..n];
            switch (s.d.m.family.bend) {
                .silu => matrix.gate(g, up, g),
                .gelu => for (g, up) |*x, u| {
                    x.* = rows.gelu(x.*) * u;
                },
            }
        }
    };
};
