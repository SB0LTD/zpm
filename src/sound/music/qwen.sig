//! The layer that all networks of the music model share, Qwen3's: RMS norm,
//! attention with 16 heads of queries and 8 of keys and values, whose queries
//! and keys are normed once more, RMS norm, a gated feed-forward part.
//! Three kinds of attention: a token sees all, the ones before it, or the
//! ones near it.
//!
//! After Qwen3 (Apache-2.0, modeling_qwen3.py in Hugging Face's
//! transformers) and, for the near ones, ACE-Step 1.5 (MIT License,
//! Copyright (c) 2026 ACEStep, modeling_acestep_v15_turbo.py).
//!
//! Rows lie [token][line][width]: lines are independent of each other.
const std = @import("std");
const gen = @import("image_gen");
const cards = @import("../cards.sig");
const network = @import("../network.sig");
const Sound = cards.Sound;
const nn = gen.nn;
const width = gen.device.width;
const Matrix = network.Matrix;
const Loader = network.Loader;
pub const Error = nn.Error;

pub const heads = 16;
pub const key_heads = 8;
pub const share = heads / key_heads;
pub const lanes = 128;
pub const line = heads * lanes;
pub const key_line = key_heads * lanes;
/// Queries, keys and values of a row, side by side.
const all_heads = line + 2 * key_line;
pub const epsilon = 1e-6;
const theta = 1e6;
/// Rows that go through a feed-forward part at once.
const forward_rows = 1024;
/// A near token lies at most so many places away.
pub const reach = 128;
const span = 2 * reach + 1;

/// Cosine and sine for places 0 to n: [place][lanes / 2][2].
pub fn turns(s: *const Sound, n: u64) Error!u64 {
    const to = try s.d.take(n * lanes / 2 * 8);
    const S = struct {
        var part: [256][lanes / 2][2]f32 = undefined;
    };
    var at: u64 = 0;
    while (at < n) : (at += S.part.len) {
        const some: usize = @intCast(@min(S.part.len, n - at));
        for (S.part[0..some], 0..) |*row, i| for (row, 0..) |*t, k| {
            const angle = @as(f64, @floatFromInt(at + i)) / std.math.pow(f64, theta, @as(f64, @floatFromInt(2 * k)) / lanes);
            t.* = .{ @floatCast(@cos(angle)), @floatCast(@sin(angle)) };
        };
        try s.d.put(to + at * @sizeOf(@TypeOf(S.part[0])), std.mem.sliceAsBytes(S.part[0..some]));
    }
    return to;
}

/// Keys and values of the tokens so far: [layer][line][head][room][lanes].
pub const Memory = struct {
    keys: u64,
    values: u64,
    room: u64,
    lines: u64,
    used: [2]u64 = .{ 0, 0 },

    pub fn bytes(d: *const gen.device.Device, layers: u64, lines: u64, room: u64) u64 {
        return 2 * layers * lines * key_line * room * width(d.operand);
    }
    pub fn take(s: *const Sound, layers: u64, lines: u64, room: u64) Error!Memory {
        const each = bytes(s.d, layers, lines, room) / 2;
        return .{ .keys = try s.d.take(each), .values = try s.d.take(each), .room = room, .lines = lines };
    }
    /// The longer line's places are read for the shorter one too, though not
    /// used: they must hold numbers.
    pub fn clear(m: *Memory, s: *const Sound, layers: u64) Error!void {
        const values = bytes(s.d, layers, m.lines, m.room) / 8;
        const most = 1 << 30;
        for ([_]u64{ m.keys, m.values }) |base| {
            var at: u64 = 0;
            while (at < values) : (at += most) try s.run(.clear, @min(most, values - at), .{ .p = .{ base + at * 4, 0, 0, 0, 0, 0 } });
        }
        m.used = .{ 0, 0 };
    }
    fn place(m: *const Memory, s: *const Sound, base: u64, layer: usize, which: usize) u64 {
        return base + (layer * m.lines + which) * key_line * m.room * width(s.d.operand);
    }
};

pub const Call = struct {
    tokens: u64,
    lines: u64 = 1,
    /// Of places 0 on; 0: places are not told apart.
    turns: u64 = 0,
    causal: bool = false,
    near: bool = false,
    /// The tokens are put behind the ones there. Either many tokens of one
    /// line into its empty memory, or (`step`) one token of each line.
    memory: ?*Memory = null,
    which: usize = 0,
    step: bool = false,
    layer: usize = 0,
};

/// Places a layer works in, taken once for all layers.
pub const Work = struct {
    /// Normed rows in the products' kind: what a part reads.
    h: u64,
    /// What a part gives, f32.
    y: u64,
    q: u64,
    k: u64,
    v: u64,
    rms: u64,
    mixed: u64,
    scores: u64,
    wide: u64,
    gated: u64,
    rows: u64,

    pub fn take(s: *const Sound, rows: u64, wide: u64, hidden: u64, near: bool, keys: u64) Error!Work {
        const d = s.d;
        const kind = width(d.operand);
        const inner: u64 = @min(rows, forward_rows);
        return .{
            .rows = rows,
            .h = try d.take(rows * wide * kind),
            .y = try d.take(rows * @max(all_heads, wide) * 4),
            .q = try d.take(rows * line * kind),
            .k = try d.take(rows * key_line * kind),
            .v = try d.take(rows * key_line * kind),
            .rms = try d.take(rows * heads * 4),
            .mixed = try d.take(rows * line * 4),
            .scores = try d.take(@max(1, if (near) rows * heads * span * 4 else rows * heads * keys * 4)),
            .wide = try d.take(inner * 2 * hidden * 4),
            .gated = try d.take(inner * hidden * kind),
        };
    }
    /// Bytes `take` and a call need on the card. `keys`: of a step.
    pub fn bytes(rows: u64, wide: u64, hidden: u64, near: bool, keys: u64, eight: bool) u64 {
        const inner: u64 = @min(rows, forward_rows);
        var n = rows * (wide * 2 + @max(all_heads, wide) * 4 + line * 6 + 2 * key_line * 2 + heads * 4 + 4);
        n += if (near) rows * heads * span * 4 else rows * heads * keys * 4;
        n += inner * hidden * 10;
        if (eight) n += 2 * hidden * wide * 2;
        return n + 16 * 256;
    }
};

pub const Attention = struct {
    qkv: Matrix,
    out: Matrix,
    q_norm: u64,
    k_norm: u64,

    pub fn load(l: *Loader, own: []const u8, comptime part: []const u8, wide: u64, eight: bool) Error!Attention {
        var name: gen.weights.Name = .{};
        return .{
            .q_norm = try l.vector(try name.of("{s}" ++ part ++ ".q_norm.weight", .{own}), &.{lanes}),
            .k_norm = try l.vector(try name.of("{s}" ++ part ++ ".k_norm.weight", .{own}), &.{lanes}),
            .qkv = try l.matrix(own, &.{ part ++ ".q_proj", part ++ ".k_proj", part ++ ".v_proj" }, &.{ line, key_line, key_line }, wide, eight),
            .out = try l.matrix(own, &.{part ++ ".o_proj"}, &.{wide}, line, eight),
        };
    }

    /// From w.h to w.y.
    pub fn run(a: *const Attention, s: *const Sound, w: *const Work, c: Call) Error!void {
        const d = s.d;
        const rows = c.tokens * c.lines;
        const kind = width(d.operand);
        std.debug.assert(rows <= w.rows);
        try a.qkv.apply(s, w.h, rows, w.y);
        if (c.step) {
            const m = c.memory.?;
            std.debug.assert(c.tokens == 1 and m.lines == c.lines);
            const keys = @max(m.used[0], if (c.lines == 2) m.used[1] else 0) + 1;
            for (0..@as(usize, @intCast(c.lines))) |i| {
                const y = w.y + i * all_heads * 4;
                const one: Call = .{ .tokens = 1, .turns = c.turns + m.used[i] * lanes / 2 * 8 };
                try sort(s, y, w.rms, one, a.q_norm, true, heads, 0, w.q + i * line * kind, 1, 0);
                try sort(s, y, w.rms, one, a.k_norm, true, key_heads, line, m.place(s, m.keys, c.layer, i), m.room, m.used[i]);
                try sort(s, y, w.rms, one, 0, false, key_heads, line + key_line, m.place(s, m.values, c.layer, i), m.room, m.used[i]);
            }
            const all: u32 = @intCast(heads * c.lines);
            const count: u32 = @intCast(keys);
            try s.run(.scores, all * keys, .{
                .p = .{ w.q, m.place(s, m.keys, c.layer, 0), w.scores, 0, 0, 0 },
                .n = .{ count, lanes, share, @intCast(m.room), nn.number(d.operand), if (c.lines == 2) @as(u32, heads) else 0, @intCast(m.used[0] + 1), @intCast(m.used[1] + 1), 0, 0 },
                .f = .{ 1 / @sqrt(@as(f32, lanes)), 0 },
            });
            try s.run(.shares, all, .{ .p = .{ w.scores, 0, 0, 0, 0, 0 }, .n = .{ count, 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
            try s.run(.mixed, all * lanes, .{ .p = .{ w.scores, m.place(s, m.values, c.layer, 0), w.mixed, 0, 0, 0 }, .n = .{ count, lanes, share, @intCast(m.room), nn.number(d.operand), 0, 0, 0, 0, 0 } });
        } else {
            try sort(s, w.y, w.rms, c, a.q_norm, true, heads, 0, w.q, c.tokens, 0);
            try sort(s, w.y, w.rms, c, a.k_norm, true, key_heads, line, w.k, c.tokens, 0);
            try sort(s, w.y, w.rms, c, 0, false, key_heads, line + key_line, w.v, c.tokens, 0);
            if (c.memory) |m| {
                std.debug.assert(c.lines == 1 and m.used[c.which] == 0 and c.tokens <= m.room);
                try sort(s, w.y, w.rms, c, a.k_norm, true, key_heads, line, m.place(s, m.keys, c.layer, c.which), m.room, 0);
                try sort(s, w.y, w.rms, c, 0, false, key_heads, line + key_line, m.place(s, m.values, c.layer, c.which), m.room, 0);
            }
            if (c.near and c.tokens > reach + 1) {
                std.debug.assert(c.lines == 1);
                const t: u32 = @intCast(c.tokens);
                try s.run(.near_scores, heads * c.tokens * span, .{ .p = .{ w.q, w.k, w.scores, 0, 0, 0 }, .n = .{ t, lanes, share, reach, nn.number(d.operand), 0, 0, 0, 0, 0 }, .f = .{ 1 / @sqrt(@as(f32, lanes)), 0 } });
                try s.run(.shares, heads * c.tokens, .{ .p = .{ w.scores, 0, 0, 0, 0, 0 }, .n = .{ span, 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
                try s.run(.near_mixed, c.tokens * line, .{ .p = .{ w.scores, w.v, w.mixed, 0, 0, 0 }, .n = .{ t, lanes, share, reach, nn.number(d.operand), heads, 0, 0, 0, 0 } });
            } else try (nn.Attention{ .q = w.q, .k = w.k, .v = w.v, .heads = heads * c.lines, .share = share, .lanes = lanes, .queries = c.tokens, .keys = c.tokens, .causal = c.causal }).run(d, w.mixed);
        }
        // (the queries are done with)
        try s.narrow(w.mixed, w.q, rows * line);
        try a.out.apply(s, w.q, rows, w.y);
    }
};

/// Heads out of rows of queries, keys and values: normed, turned, sorted.
fn sort(s: *const Sound, y: u64, rms: u64, c: Call, gain: u64, turned: bool, each: u64, first: u64, out: u64, room: u64, from: u64) Error!void {
    return sorted(s, y, all_heads, rms, c.tokens, c.lines, gain, if (turned) c.turns else 0, each, first, out, room, from);
}
pub fn sorted(s: *const Sound, y: u64, long: u64, rms: u64, tokens: u64, lines: u64, gain: u64, places: u64, each: u64, first: u64, out: u64, room: u64, from: u64) Error!void {
    const all = each * lines;
    if (gain != 0) try s.d.run(.row_rms, all * tokens, .{ .p = .{ y + first * 4, rms, 0, 0, 0, 0 }, .n = .{ lanes, @intCast(each), @intCast(long), 0, 0, 0, 0, 0, 0, 0 }, .f = .{ epsilon, 0 } });
    return s.run(.sorted, all * tokens * lanes, .{
        .p = .{ y, places, out, if (gain != 0) rms else 0, gain, 0 },
        .n = .{ lanes, @intCast(all), @intCast(first), @intCast(long), @intCast(tokens), nn.number(s.d.operand), @intCast(room), @intCast(from), @intCast(each), 0 },
    });
}

pub const Forward = struct {
    both: Matrix,
    down: Matrix,
    hidden: u64,

    pub fn load(l: *Loader, own: []const u8, wide: u64, hidden: u64, eight: bool) Error!Forward {
        return .{
            .both = try l.matrix(own, &.{ "mlp.gate_proj", "mlp.up_proj" }, &.{ hidden, hidden }, wide, eight),
            .down = try l.matrix(own, &.{"mlp.down_proj"}, &.{wide}, hidden, eight),
            .hidden = hidden,
        };
    }
    /// From w.h to w.y.
    pub fn run(f: *const Forward, s: *const Sound, w: *const Work, rows: u64) Error!void {
        const wide = f.both.inputs;
        var row: u64 = 0;
        while (row < rows) : (row += forward_rows) {
            const some = @min(forward_rows, rows - row);
            try f.both.apply(s, w.h + row * wide * width(s.d.operand), some, w.wide);
            try s.run(.gate, some * f.hidden, .{ .p = .{ w.wide, w.gated, 0, 0, 0, 0 }, .n = .{ @intCast(f.hidden), nn.number(s.d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
            try f.down.apply(s, w.gated, some, w.y + row * wide * 4);
        }
    }
};

pub const Stack = struct {
    layers: [28]Layer = undefined,
    n: usize = 0,
    width: u64 = 0,
    hidden: u64 = 0,
    norm: u64 = 0,
    eight: bool = false,

    const Layer = struct { first: u64, second: u64, attention: Attention, forward: Forward };

    /// Tensors "PREFIXlayers.N. ...", and "PREFIXnorm.weight".
    pub fn load(l: *Loader, prefix: []const u8, layers: usize, wide: u64, hidden: u64, eight: bool) Error!Stack {
        var x: Stack = .{ .n = layers, .width = wide, .hidden = hidden, .eight = eight };
        for (x.layers[0..layers], 0..) |*layer, i| {
            var buf: gen.weights.Name = .{};
            const own = try buf.of("{s}layers.{d}.", .{ prefix, i });
            var name: gen.weights.Name = .{};
            layer.* = .{
                .first = try l.vector(try name.of("{s}input_layernorm.weight", .{own}), &.{wide}),
                .second = try l.vector(try name.of("{s}post_attention_layernorm.weight", .{own}), &.{wide}),
                .attention = try .load(l, own, "self_attn", wide, eight),
                .forward = try .load(l, own, wide, hidden, eight),
            };
        }
        var name: gen.weights.Name = .{};
        x.norm = try l.vector(try name.of("{s}norm.weight", .{prefix}), &.{wide});
        return x;
    }

    pub const Way = struct {
        tokens: u64,
        lines: u64 = 1,
        turns: u64,
        causal: bool = false,
        /// Every second layer, from the first on, sees near tokens only.
        near: bool = false,
        memory: ?*Memory = null,
        which: usize = 0,
        step: bool = false,
    };
    /// x[token][line][width], f32, in place, before the last norm.
    pub fn run(self: *const Stack, s: *const Sound, x: u64, way: Way) Error!void {
        const d = s.d;
        const mark = d.used;
        defer d.used = mark;
        const rows = way.tokens * way.lines;
        const values = rows * self.width;
        if (way.memory) |m| for (m.used[0..@intCast(m.lines)], 0..) |used, i| if ((way.step or i == way.which) and used + way.tokens > m.room) return error.OutOfMemory;
        const near = way.near and way.tokens > reach + 1;
        const w: Work = try .take(s, rows, self.width, self.hidden, near, if (way.step) way.memory.?.room else 0);
        for (self.layers[0..self.n], 0..) |*layer, i| {
            try nn.normed(d, x, rows, self.width, epsilon, layer.first, 0, w.h);
            try layer.attention.run(s, &w, .{ .tokens = way.tokens, .lines = way.lines, .turns = way.turns, .causal = way.causal, .near = near and i % 2 == 0, .memory = way.memory, .which = way.which, .step = way.step, .layer = i });
            try s.add(x, w.y, values);
            try nn.normed(d, x, rows, self.width, epsilon, layer.second, 0, w.h);
            try layer.forward.run(s, &w, rows);
            try s.add(x, w.y, values);
            // Long rows take long enough to be asked in between.
            if (rows > 64) try d.breathe();
        }
        if (way.memory) |m| {
            if (way.step) {
                for (m.used[0..@intCast(m.lines)]) |*used| used.* += 1;
            } else m.used[way.which] += way.tokens;
        }
    }
    /// Rows through the last norm, in the products' kind.
    pub fn finish(self: *const Stack, s: *const Sound, x: u64, rows: u64, out: u64) Error!void {
        return nn.normed(s.d, x, rows, self.width, epsilon, self.norm, 0, out);
    }
    /// Memory `run` takes beside x, on the card.
    pub fn bytes(self: *const Stack, rows: u64, near: bool, keys: u64) u64 {
        return Work.bytes(rows, self.width, self.hidden, near and rows > reach + 1, keys, self.eight);
    }
};

test "music layers: a token that comes later sees what it would have seen" {
    // Two lines of unlike length, step by step, against each line in one go.
    const S = struct {
        var pool: @import("task_pool").Pool = .{};
        var memory: [96 << 20]u8 align(4096) = undefined;
        var a: [6 * wide]f32 = undefined;
        var b: [6 * wide]f32 = undefined;
        const wide = 64;
        fn vector(s: *const Sound, seed: u64, n: usize, by: f32, more: f32) !u64 {
            var some: [8192]f32 = undefined;
            const to = try s.d.take(n * 4);
            var at_: usize = 0;
            while (at_ < n) : (at_ += some.len) {
                const x = some[0..@min(some.len, n - at_)];
                gen.schedule.noise(seed +% at_, x);
                for (x) |*v| v.* = v.* * by + more;
                try s.send(to + at_ * 4, x);
            }
            return to;
        }
        fn matrix(s: *const Sound, seed: u64, outputs: u64, inputs: u64) !Matrix {
            const m: Matrix = .{ .outputs = outputs, .inputs = inputs, .line = inputs, .place = try s.d.take(outputs * inputs * 2) };
            const mark = s.d.used;
            defer s.d.used = mark;
            const from = try vector(s, seed, @intCast(outputs * inputs), 0.05, 0);
            try s.d.run(.convert, outputs * inputs, .{ .p = .{ from, m.place, 0, 0, 0, 0 }, .n = .{ nn.number(.f32), nn.number(.bf16), 0, 0, 0, 0, 0, 0, 0, 0 } });
            return m;
        }
    };
    const t = std.testing;
    var d: gen.device.Device = .onProcessor(&S.pool, &S.memory);
    var s: Sound = undefined;
    try s.open(&d);
    var stack: Stack = .{ .n = 2, .width = S.wide, .hidden = 96 };
    for (stack.layers[0..2], 1..) |*layer, i| layer.* = .{
        .first = try S.vector(&s, 10 * i, S.wide, 0.1, 1),
        .second = try S.vector(&s, 10 * i + 1, S.wide, 0.1, 1),
        .attention = .{
            .q_norm = try S.vector(&s, 10 * i + 2, lanes, 0.1, 1),
            .k_norm = try S.vector(&s, 10 * i + 3, lanes, 0.1, 1),
            .qkv = try S.matrix(&s, 10 * i + 4, all_heads, S.wide),
            .out = try S.matrix(&s, 10 * i + 5, S.wide, line),
        },
        .forward = .{ .both = try S.matrix(&s, 10 * i + 6, 192, S.wide), .down = try S.matrix(&s, 10 * i + 7, S.wide, 96), .hidden = 96 },
    };
    const places = try turns(&s, 8);
    // In one go: six tokens of the first line, three of the second.
    const lengths = [2]usize{ 6, 3 };
    var whole: [2]u64 = undefined;
    for (&whole, lengths, 0..) |*x, n, i| {
        x.* = try S.vector(&s, 90 + i, n * S.wide, 1, 0);
        try stack.run(&s, x.*, .{ .tokens = n, .turns = places, .causal = true });
    }
    var memory: Memory = try .take(&s, 2, 2, 8);
    try memory.clear(&s, 2);
    // All but the last token of each at once, then the last ones together.
    const last = try d.take(2 * S.wide * 4);
    for (lengths, 0..) |n, i| {
        const x = try S.vector(&s, 90 + i, n * S.wide, 1, 0);
        try s.copy(x + (n - 1) * S.wide * 4, last + i * S.wide * 4, S.wide);
        try stack.run(&s, x, .{ .tokens = n - 1, .turns = places, .causal = true, .memory = &memory, .which = i });
    }
    try stack.run(&s, last, .{ .tokens = 1, .lines = 2, .turns = places, .causal = true, .memory = &memory, .step = true });
    try t.expectEqual([2]u64{ 6, 3 }, memory.used);
    for (whole, lengths, 0..) |x, n, i| {
        try d.get(std.mem.sliceAsBytes(S.a[0..S.wide]), x + (n - 1) * S.wide * 4);
        try d.get(std.mem.sliceAsBytes(S.b[0..S.wide]), last + i * S.wide * 4);
        for (S.a[0..S.wide], S.b[0..S.wide]) |p, q| try t.expectApproxEqAbs(p, q, 2e-4);
    }
}

test "music layers: near tokens only" {
    const S = struct {
        var pool: @import("task_pool").Pool = .{};
        const n = 7;
        const near = 2;
        var q: [heads * n * lanes]f32 align(16) = undefined;
        var k: [key_heads * n * lanes]f32 align(16) = undefined;
        var v: [key_heads * n * lanes]f32 align(16) = undefined;
        var scores: [heads * n * (2 * near + 1)]f32 align(16) = undefined;
        var out: [n * line]f32 align(16) = undefined;
    };
    const list = @import("../kernels.sig").list;
    gen.schedule.noise(1, &S.q);
    gen.schedule.noise(2, &S.k);
    gen.schedule.noise(3, &S.v);
    const f = 0.1;
    const Args = cards.Args;
    const a: Args = .{ .p = .{ @intFromPtr(&S.q), @intFromPtr(&S.k), @intFromPtr(&S.scores), 0, 0, 0 }, .n = .{ S.n, lanes, share, S.near, 0, 0, 0, 0, 0, 0 }, .f = .{ f, 0 } };
    for (0..S.scores.len) |i| list.near_scores(@intCast(i), a);
    for (0..heads * S.n) |i| list.shares(@intCast(i), .{ .p = .{ @intFromPtr(&S.scores), 0, 0, 0, 0, 0 }, .n = .{ 2 * S.near + 1, 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
    for (0..S.out.len) |i| list.near_mixed(@intCast(i), .{ .p = .{ @intFromPtr(&S.scores), @intFromPtr(&S.v), @intFromPtr(&S.out), 0, 0, 0 }, .n = .{ S.n, lanes, share, S.near, 0, heads, 0, 0, 0, 0 } });
    for ([_][2]usize{ .{ 0, 0 }, .{ 5, 3 }, .{ 15, 6 } }) |x| {
        const head, const query = x;
        var sum: f64 = 0;
        var want: [lanes]f64 = @splat(0);
        for (0..S.n) |key| {
            if (@max(key, query) - @min(key, query) > S.near) continue;
            const own = (head / share * S.n + key) * lanes;
            var y: f64 = 0;
            for (S.q[(head * S.n + query) * lanes ..][0..lanes], S.k[own..][0..lanes]) |p, r| y += @as(f64, p) * r;
            const part = @exp(y * f);
            sum += part;
            for (&want, S.v[own..][0..lanes]) |*w, r| w.* += part * r;
        }
        for (want, S.out[query * line + head * lanes ..][0..lanes]) |w, got| try std.testing.expectApproxEqAbs(w / sum, got, 2e-4);
    }
}
