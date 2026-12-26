//! The forward pass of the family on the processor, and its memory of what
//! was read.
const std = @import("std");
const matrix = @import("train").matrix.Matrix(f32);
const exported = @import("model_export");
const Pool = @import("task_pool").Pool;
const rows = @import("rows.sig");
const model = @import("model.sig");
const Model = model.Model;
const Storage = exported.Storage;

/// Tokens read at once.
pub const batch = 128;

pub const Decoder = struct {
    m: *const Model,
    engine: rows.Engine,
    context: usize,
    /// Keys and values: layer, group, place, number.
    keys: []f16,
    values: []f16,

    x: []f32,
    normed: []f32,
    q: []f32,
    k: []f32,
    v: []f32,
    mixed: []f32,
    gate: []f32,
    up: []f32,
    /// Cosine and sine of each pair, for every place of the batch.
    turns: [][2]f32,
    scores: []f32,
    taken: std.atomic.Value(u32) = .init(0),
    logits: []f32,

    pub fn bytesFor(m: *const Model, context: usize, threads: usize) usize {
        const wide = m.heads * m.head;
        const narrow = m.groups * m.head;
        const numbers = batch * (3 * m.width + 2 * wide + 2 * narrow + 2 * m.inner + m.head) + threads * scoreRoom(context) + m.vocabulary;
        return context * m.placeBytes() + numbers * 4 + (1 + rows.Engine.roomFor(batch, @max(m.width, @max(wide, m.inner)))) * @sizeOf(rows.Engine.Room) + 4096;
    }
    fn scoreRoom(context: usize) usize {
        return std.mem.alignForward(usize, context, 8) + 16;
    }

    pub fn open(d: *Decoder, m: *const Model, pool: *Pool, context: usize, space: *Storage) error{WorkspaceFull}!void {
        const wide = m.heads * m.head;
        const narrow = m.groups * m.head;
        const room = rows.Engine.roomFor(batch, @max(m.width, @max(wide, m.inner)));
        d.* = .{
            .m = m,
            .engine = .{ .pool = pool, .room = try space.take(rows.Engine.Room, room) },
            .context = context,
            .keys = try space.take(f16, m.layers.len * narrow * context),
            .values = try space.take(f16, m.layers.len * narrow * context),
            .x = try space.take(f32, batch * m.width),
            .normed = try space.take(f32, batch * m.width),
            .q = try space.take(f32, batch * wide),
            .k = try space.take(f32, batch * narrow),
            .v = try space.take(f32, batch * narrow),
            .mixed = try space.take(f32, batch * @max(wide, m.width)),
            .gate = try space.take(f32, batch * m.inner),
            .up = try space.take(f32, batch * m.inner),
            .turns = try space.take([2]f32, batch * m.head / 2),
            .scores = try space.take(f32, (pool.helpers + 1) * scoreRoom(context)),
            .logits = try space.take(f32, m.vocabulary),
        };
    }

    /// Reads `tokens`, the first of them at place `at`. `all`, when given,
    /// takes the scores after every token; else `logits` has those after the
    /// last. `stop` is asked before each layer.
    pub fn read(d: *Decoder, tokens: []const u32, at: usize, stop: anytype, all: ?[]f32) error{Cancelled}!void {
        const m = d.m;
        const n = tokens.len;
        const width = m.width;
        std.debug.assert(n <= batch and at + n <= d.context);
        // The types were checked when the file was opened.
        for (tokens, 0..) |t, i| exported.quantize.decodeRow(m.words.type, m.words.row(t), d.x[i * width ..][0..width]) catch unreachable;
        for (0..n) |i| for (d.turns[i * m.head / 2 ..][0 .. m.head / 2], m.turns) |*to, speed| {
            const a = @as(f64, @floatFromInt(at + i)) * speed;
            to.* = .{ @floatCast(@cos(a)), @floatCast(@sin(a)) };
        };
        for (m.layers, 0..) |*l, index| {
            if (stop.now()) return error.Cancelled;
            d.normAll(n, l.attention_norm);
            const normed = d.normed[0 .. n * width];
            d.engine.product(&l.q, n, normed, l.q_bias, d.q);
            d.engine.product(&l.k, n, normed, l.k_bias, d.k);
            d.engine.product(&l.v, n, normed, l.v_bias, d.v);
            const keep: Keep = .{ .d = d, .l = l, .index = index, .at = at, .n = n };
            d.engine.pool.each(m.heads + m.groups, &keep);
            const attend: Attend = .{ .d = d, .index = index, .at = at, .n = n };
            d.engine.pool.each(m.heads * ((n + Attend.step - 1) / Attend.step), &attend);
            d.engine.product(&l.o, n, d.mixed, l.o_bias, d.normed);
            matrix.add(d.x[0 .. n * width], d.normed[0 .. n * width], 1);

            d.normAll(n, l.forward_norm);
            d.engine.product(&l.gate, n, normed, &.{}, d.gate);
            d.engine.product(&l.up, n, normed, &.{}, d.up);
            const bend: Bend = .{ .d = d };
            d.engine.pool.each(n, &bend);
            d.engine.product(&l.down, n, d.gate, &.{}, d.normed);
            matrix.add(d.x[0 .. n * width], d.normed[0 .. n * width], 1);
        }
        const from = if (all == null) n - 1 else 0;
        for (from..n) |i| matrix.norm(d.x[i * width ..][0..width], m.norm, m.eps, d.normed[i * width ..][0..width]);
        d.engine.product(&m.out, n - from, d.normed[from * width ..], &.{}, all orelse d.logits);
    }
    fn normAll(d: *Decoder, n: usize, gain: []const f32) void {
        const width = d.m.width;
        for (0..n) |i| matrix.norm(d.x[i * width ..][0..width], gain, d.m.eps, d.normed[i * width ..][0..width]);
    }

    fn turn(d: *const Decoder, i: usize, x: []f32) void {
        const half = d.m.head / 2;
        const t = d.turns[i * half ..][0..half];
        switch (d.m.family.turn) {
            .neighbours => for (t, 0..) |cs, p| {
                const a = x[2 * p];
                const b = x[2 * p + 1];
                x[2 * p] = a * cs[0] - b * cs[1];
                x[2 * p + 1] = a * cs[1] + b * cs[0];
            },
            .halves => for (t, x[0..half], x[half..]) |cs, *a, *b| {
                const old = a.*;
                a.* = old * cs[0] - b.* * cs[1];
                b.* = old * cs[1] + b.* * cs[0];
            },
        }
    }
    fn remembered(d: *const Decoder, of: []f16, layer: usize, group: usize) []f16 {
        const size = d.context * d.m.head;
        return of[(layer * d.m.groups + group) * size ..][0..size];
    }
    /// Turns the questions and keys, and puts keys and values into memory.
    const Keep = struct {
        d: *Decoder,
        l: *const model.Layer,
        index: usize,
        at: usize,
        n: usize,
        pub fn run(s: *const Keep, part: usize) void {
            const d = s.d;
            const m = d.m;
            const h = m.head;
            for (0..s.n) |i| {
                if (part < m.heads) {
                    const q = d.q[(i * m.heads + part) * h ..][0..h];
                    if (s.l.q_norm.len > 0) matrix.norm(q, s.l.q_norm, m.eps, q);
                    d.turn(i, q);
                    continue;
                }
                const g = part - m.heads;
                const k = d.k[(i * m.groups + g) * h ..][0..h];
                if (s.l.k_norm.len > 0) matrix.norm(k, s.l.k_norm, m.eps, k);
                d.turn(i, k);
                rows.toHalves(k, d.remembered(d.keys, s.index, g)[(s.at + i) * h ..].ptr);
                rows.toHalves(d.v[(i * m.groups + g) * h ..][0..h], d.remembered(d.values, s.index, g)[(s.at + i) * h ..].ptr);
            }
        }
    };
    const Attend = struct {
        /// Tokens of one part.
        const step = 8;
        d: *Decoder,
        index: usize,
        at: usize,
        n: usize,
        pub fn run(s: *const Attend, part: usize) void {
            const d = s.d;
            const m = d.m;
            const h = m.head;
            const head = part % m.heads;
            const first = part / m.heads * step;
            const g = head / (m.heads / m.groups);
            const keys = d.remembered(d.keys, s.index, g);
            const values = d.remembered(d.values, s.index, g);
            const scale = 1 / @sqrt(@as(f32, @floatFromInt(h)));
            // One of as many rooms as there are threads.
            var room: u5 = 0;
            while (d.taken.bitSet(room, .acquire) == 1) room = @intCast((@as(usize, room) + 1) % (d.engine.pool.helpers + 1));
            defer _ = d.taken.bitReset(room, .release);
            const scores = d.scores[room * scoreRoom(d.context) ..][0..scoreRoom(d.context)];
            for (first..@min(first + step, s.n)) |i| {
                const seen = s.at + i + 1;
                const q = d.q[(i * m.heads + head) * h ..].ptr;
                for (scores[0..seen], 0..) |*to, p| to.* = rows.dotHalf(keys[p * h ..][0..h], q) * scale;
                _ = matrix.softmax(scores[0..seen]);
                const out = d.mixed[(i * m.heads + head) * h ..][0..h];
                @memset(out, 0);
                for (scores[0..seen], 0..) |w, p| rows.addHalf(out, values[p * h ..].ptr, w);
            }
        }
    };
    const Bend = struct {
        d: *Decoder,
        pub fn run(s: *const Bend, i: usize) void {
            const n = s.d.m.inner;
            const g = s.d.gate[i * n ..][0..n];
            matrix.gate(g, s.d.up[i * n ..][0..n], g);
        }
    };
};
