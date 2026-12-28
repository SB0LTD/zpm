//! From noise to rows of loudness by pitch, in the voice of a recording and
//! with the words of a text: the network of F5-TTS (paper 2410.06885), a
//! "DiT" with 22 layers, as Habibi-TTS (paper 2601.13802) taught it Arabic.
//!
//! Layers, names and the way of the steps after its makers' dit.py,
//! modules.py and cfm.py (MIT License, Copyright (c) 2024 Yushen CHEN);
//! written anew here.
//!
//!   letters, a number for each of the first rows -> reader (4 blocks)
//!   noise, the recording's rows, what was read -> 22 layers -> the way to go
//!
//! With guidance each step is asked for a second time, without the
//! recording and without the letters.
const std = @import("std");
const gen = @import("image_gen");
const hand = @import("../voices/hand.sig");
const letters = @import("letters.sig");
const nn = gen.nn;
const Hand = hand.Hand;
const Filter = hand.Filter;
const Name = gen.weights.Name;
const bytesOf = hand.width;
pub const Error = hand.Error || error{
    /// Numbers grew beyond what 16 bits hold.
    NotSound,
};

pub const bands = @import("sounder.sig").bands;
/// Half a minute, the recording and the new sentence together.
pub const max_rows = 2816;
pub const max_steps = 64;
const wide = 1024;
const hidden = 2 * wide;
const heads = wide / hand.lanes;
const layers = 22;
const read_wide = 512;
const read_hidden = 1024;
const read_layers = 4;
/// Numbers for each row that go into the first matrix.
const line = 2 * bands + read_wide;
const waves = 256;
const near_places = 31;
const groups = 16;
const epsilon = 1e-6;
const top = "ema_model.transformer.";

const Read = struct {
    along: u64 = 0,
    along_bias: u64 = 0,
    norm: u64 = 0,
    up: Filter = .{},
    down: Filter = .{},
    /// By how much a channel that is louder than others grows, and a shift.
    gamma: [read_hidden]f32 = undefined,
    beta: [read_hidden]f32 = undefined,
};
const Block = struct { attention: hand.Attention, up: Filter, down: Filter, gains: Filter };

pub const Painter = struct {
    known: usize = 0,
    reads: [read_layers]Read = undefined,
    first: Filter = .{},
    /// Each of 16 parts of the channels on its own along time, twice.
    near: [2]Filter = undefined,
    time_in: Filter = .{},
    time_out: Filter = .{},
    blocks: [layers]Block = undefined,
    last_gains: Filter = .{},
    out: Filter = .{},
    turns: u64 = 0,

    // Of the work at hand, on the device as long as its mark holds.
    steps: usize = 0,
    /// [layer][step][6][wide], then [step][2][wide]
    gain: u64 = 0,

    const S = struct {
        var table: [letters.most_known * read_wide]f32 = undefined;
        var x: [max_rows * read_wide]f32 = undefined;
        var large: [max_rows * read_hidden]f32 = undefined;
        /// With and without the recording and the letters.
        var rows: [2][max_rows * line]f32 = undefined;
        var ways: [2][max_rows * bands]f32 = undefined;
        var gains: [max_steps * 6 * wide]f32 = undefined;
        var matrix: [wide * wide]f32 = undefined;
        var half: [wide * wide]f16 = undefined;
    };

    /// `known`: lines of the list of letters.
    pub fn load(self: *Painter, l: *hand.Loader, known: usize) Error!void {
        std.debug.assert(known <= letters.most_known - 1);
        self.known = known + 1;
        const reader = top ++ "text_embed.";
        const t = try l.file.tensor(reader ++ "text_embed.weight", &.{ self.known, read_wide });
        if (!l.count) t.read(0, S.table[0 .. self.known * read_wide]);
        for (&self.reads, 0..) |*b, i| {
            var name: Name = .{};
            const own = try name.of(reader ++ "text_blocks.{d}.", .{i});
            b.along = try l.vector(own, "dwconv.weight", &.{ read_wide, 1, 7 });
            b.along_bias = try l.vector(own, "dwconv.bias", &.{read_wide});
            b.norm = try l.affine(own, "norm", read_wide, 1);
            b.up = try l.matrix(own, "pwconv1", true, read_hidden, read_wide);
            b.down = try l.matrix(own, "pwconv2", true, read_wide, read_hidden);
            if (l.count) continue;
            var part: Name = .{};
            (try l.file.tensor(try part.of("{s}grn.gamma", .{own}), &.{ 1, 1, read_hidden })).read(0, &b.gamma);
            (try l.file.tensor(try part.of("{s}grn.beta", .{own}), &.{ 1, 1, read_hidden })).read(0, &b.beta);
        }
        self.first = try l.matrix(top, "input_embed.proj", true, wide, line);
        self.near[0] = try l.filter(top, "input_embed.conv_pos_embed.conv1d.0", true, wide, wide / groups, near_places);
        self.near[1] = try l.filter(top, "input_embed.conv_pos_embed.conv1d.2", true, wide, wide / groups, near_places);
        self.time_in = try l.matrix(top, "time_embed.time_mlp.0", true, wide, waves);
        self.time_out = try l.matrix(top, "time_embed.time_mlp.2", true, wide, wide);
        for (&self.blocks, 0..) |*b, i| {
            var name: Name = .{};
            const own = try name.of(top ++ "transformer_blocks.{d}.", .{i});
            b.* = .{
                .attention = .{ .qkv = try sorted(l, own), .out = try l.matrix(own, "attn.to_out.0", true, wide, wide), .heads = heads },
                .up = try l.matrix(own, "ff.ff.0.0", true, hidden, wide),
                .down = try l.matrix(own, "ff.ff.2", true, wide, hidden),
                .gains = try l.matrix(own, "attn_norm.linear", true, 6 * wide, wide),
            };
        }
        self.last_gains = try l.matrix(top, "norm_out.linear", true, 2 * wide, wide);
        self.out = try l.matrix(top, "proj_out", true, bands, wide);
        self.turns = try l.h.d.take(max_rows * hand.lanes * 4);
        if (l.count) return;
        const T = struct {
            var turns: [max_rows * hand.lanes]f32 = undefined;
        };
        const half = hand.lanes / 2;
        for (0..max_rows) |r| for (0..half) |k| {
            const angle = @as(f64, @floatFromInt(r)) * std.math.pow(f64, 10000, -@as(f64, @floatFromInt(k)) / half);
            T.turns[(r * half + k) * 2] = @floatCast(@cos(angle));
            T.turns[(r * half + k) * 2 + 1] = @floatCast(@sin(angle));
        };
        try l.h.s.send(self.turns, &T.turns);
    }
    /// Queries, keys and values side by side. In the file two lanes that
    /// follow each other turn together, here lane k with lane k + 32; the
    /// lanes of queries and keys are sorted for that, which changes no score.
    fn sorted(l: *hand.Loader, own: []const u8) Error!Filter {
        const d = l.h.d;
        const kind = l.h.kind();
        const f: Filter = .{ .w = try d.take(3 * wide * wide * bytesOf(kind)), .bias = try d.take(3 * wide * 4), .in = wide, .out = 3 * wide, .kind = kind };
        for ([_][]const u8{ "q", "k", "v" }, 0..) |which, i| {
            var name: Name = .{};
            const w = try l.file.tensor(try name.of("{s}attn.to_{s}.weight", .{ own, which }), &.{ wide, wide });
            var other: Name = .{};
            const b = try l.file.tensor(try other.of("{s}attn.to_{s}.bias", .{ own, which }), &.{wide});
            if (l.count) continue;
            var bias: [wide]f32 = undefined;
            for (0..wide) |to| {
                const from = if (i == 2) to else laneOf(to);
                w.read(from * wide, S.matrix[to * wide ..][0..wide]);
                b.read(from, bias[to..][0..1]);
            }
            const place = f.w + i * wide * wide * bytesOf(kind);
            if (kind == .f32) try l.h.s.send(place, &S.matrix) else {
                for (&S.half, &S.matrix) |*y, x| y.* = @floatCast(x);
                try d.put(place, std.mem.sliceAsBytes(&S.half));
            }
            try l.h.s.send(f.bias + i * wide * 4, &bias);
            try l.tell(wide * wide);
            gen.device.Pages.done(w.bytes);
        }
        return f;
    }
    fn laneOf(to: usize) usize {
        const half = hand.lanes / 2;
        const lane = to % hand.lanes;
        return to - lane + (if (lane < half) 2 * lane else 2 * (lane - half) + 1);
    }

    /// Memory for the largest work beside what stays.
    pub fn need(on_card: bool) u64 {
        const kind: u64 = if (on_card) 2 else 4;
        const n: u64 = max_rows;
        const stays = (layers * 6 + 2) * max_steps * wide * 4 + 4 * max_steps * wide * 4;
        const way = n * (2 * line * 4 + 5 * wide * 4 + hidden * (kind + 4) + 64);
        const attention = n * (3 * wide * 4 + 3 * 2 * wide * kind + 2 * wide * 4);
        // On the processor all scores are written down, 256 MB at a time.
        const scores: u64 = if (on_card) 0 else 2 * (257 << 20);
        return stays + way + attention + scores + (48 << 20);
    }

    /// What is the same for all steps. `given`: rows of the recording, then
    /// of nothing, for all that are painted; `said`: a number for each
    /// letter. It lies on the device until the caller sets `used` back.
    pub fn begin(self: *Painter, h: *const Hand, given: []const f32, n: usize, said: []const u16, steps: usize) Error!void {
        std.debug.assert(n != 0 and n <= max_rows and given.len <= n * bands and steps != 0 and steps <= max_steps);
        self.steps = steps;
        for (0..2) |without| {
            const read = try self.reading(h, said[0..@min(n, said.len)], n, without == 1);
            for (0..n) |r| {
                const to = S.rows[without][r * line ..][0..line];
                @memset(to[bands..][0..bands], 0);
                if (without == 0 and (r + 1) * bands <= given.len) @memcpy(to[bands..][0..bands], given[r * bands ..][0..bands]);
                @memcpy(to[2 * bands ..], read[r * read_wide ..][0..read_wide]);
            }
        }
        self.gain = try h.d.take((layers * 6 + 2) * steps * wide * 4);
        try self.times(h);
    }
    /// What the letters say to each row; `without`: as many of nothing.
    pub fn reading(self: *const Painter, h: *const Hand, said: []const u16, n: usize, without: bool) Error![]const f32 {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const kind = h.kind();
        const all = S.x[0 .. n * read_wide];
        @memset(all, 0);
        for (said, 0..) |s, i| {
            // (0 stands for nothing, so the letters begin at 1)
            const row = if (without) 0 else @as(usize, s) + 1;
            std.debug.assert(row < self.known);
            const half = read_wide / 2;
            for (all[i * read_wide ..][0..read_wide], S.table[row * read_wide ..][0..read_wide], 0..) |*o, v, k| {
                const angle = @as(f64, @floatFromInt(i)) * std.math.pow(f64, 10000, -@as(f64, @floatFromInt(k % half)) / half);
                o.* = v + @as(f32, @floatCast(if (k < half) @cos(angle) else @sin(angle)));
            }
        }
        const y = try d.take(n * read_wide * 4);
        const z = try d.take(n * read_wide * 4);
        const in = try d.take(n * read_wide * bytesOf(kind));
        const around = try d.take((n + 6) * read_wide * 4);
        const large = try d.take(n * read_hidden * 4);
        const both = try d.take(n * read_hidden * bytesOf(kind));
        try h.s.run(.clear, (n + 6) * read_wide, .{ .p = .{ around, 0, 0, 0, 0, 0 } });
        try h.s.send(y, all);
        const loud = S.large[0 .. n * read_hidden];
        for (&self.reads) |*b| {
            try h.s.copy(y, around + 3 * read_wide * 4, n * read_wide);
            try h.s.run(.along, n * read_wide, .{ .p = .{ around, b.along, b.along_bias, z, 0, 0 }, .n = .{ read_wide, 1, 0, 0, 0, 0, 0, 0, 0, 0 } });
            try h.norm(z, n, read_wide, epsilon, b.norm, kind, in);
            try h.apply(&b.up, in, n, 0, large, 0);
            try h.bendHere(large, .gelu, 0, n * read_hidden);
            try d.get(std.mem.sliceAsBytes(loud), large);
            respond(loud, &b.gamma, &b.beta);
            try h.s.send(large, loud);
            try h.narrow(large, n * read_hidden, both);
            try h.apply(&b.down, both, n, 0, z, 0);
            try h.s.add(y, z, n * read_wide);
            // Rows without a letter stay nothing.
            if (said.len < n) try h.s.run(.clear, (n - said.len) * read_wide, .{ .p = .{ y + said.len * read_wide * 4, 0, 0, 0, 0, 0 } });
        }
        try d.get(std.mem.sliceAsBytes(all), y);
        try d.breathe();
        return all;
    }

    fn times(self: *const Painter, h: *const Hand) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const n: u64 = self.steps;
        const kind = h.kind();
        var rows: [max_steps * waves]f32 = undefined;
        for (0..self.steps) |i| waveRow(1000 * timeOf(i, self.steps), rows[i * waves ..][0..waves]);
        const x = try d.take(n * wide * 4);
        const in = try d.take(n * wide * bytesOf(kind));
        try h.s.send(x, rows[0 .. self.steps * waves]);
        try h.narrow(x, n * waves, in);
        try h.apply(&self.time_in, in, n, 0, x, 0);
        try h.bend(x, .silu, 0, 1, n * wide, kind, in);
        try h.apply(&self.time_out, in, n, 0, x, 0);
        try h.bend(x, .silu, 0, 1, n * wide, kind, in);
        for (0..layers + 1) |i| {
            const parts: usize = if (i == layers) 2 else 6;
            const place = self.gainOf(i, 0);
            try h.apply(if (i == layers) &self.last_gains else &self.blocks[i].gains, in, n, 0, place, 0);
            const got = S.gains[0 .. self.steps * parts * wide];
            try d.get(std.mem.sliceAsBytes(got), place);
            for (0..self.steps) |s| {
                const row = got[s * parts * wide ..][0 .. parts * wide];
                if (i == layers) {
                    // (the last one names its scale first)
                    for (row[0..wide], row[wide..]) |*a, *b| std.mem.swap(f32, a, b);
                } else for (row[4 * wide ..][0..wide]) |*v| {
                    v.* += 1;
                }
                for (row[wide..][0..wide]) |*v| v.* += 1;
            }
            try h.s.send(place, got);
        }
        try d.breathe();
    }
    fn gainOf(self: *const Painter, layer: usize, step: usize) u64 {
        const parts: usize = if (layer == layers) 2 else 6;
        return self.gain + (layer * 6 * self.steps + step * parts) * wide * 4;
    }

    /// The way to go for x[row][bands] at a step.
    pub fn ask(self: *const Painter, h: *const Hand, x: []const f32, step: usize, without: bool, out: []f32) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const n: u64 = x.len / bands;
        std.debug.assert(n != 0 and n <= max_rows and step < self.steps and out.len == x.len);
        const kind = h.kind();
        const all = S.rows[@intFromBool(without)][0 .. x.len / bands * line];
        for (0..x.len / bands) |r| @memcpy(all[r * line ..][0..bands], x[r * bands ..][0..bands]);
        const y = try d.take(n * wide * 4);
        const z = try d.take(n * wide * 4);
        {
            const inside = d.used;
            defer d.used = inside;
            const sent = try d.take(n * line * 4);
            const in = try d.take(n * line * bytesOf(kind));
            try h.s.send(sent, all);
            try h.narrow(sent, n * line, in);
            try h.apply(&self.first, in, n, 0, y, 0);
            const more = try d.take(n * wide * 4);
            try nearby(h, &self.near[0], y, n, more);
            try nearby(h, &self.near[1], more, n, z);
            try h.s.add(y, z, n * wide);
        }
        const in = try d.take(n * hidden * bytesOf(kind));
        const large = try d.take(n * hidden * 4);
        for (&self.blocks, 0..) |*b, i| {
            const gains = self.gainOf(i, step);
            try h.norm(y, n, wide, epsilon, gains, kind, in);
            try b.attention.run(h, in, n, self.turns, z);
            try d.run(.add_gated, n * wide, .{ .p = .{ y, z, gains + 2 * wide * 4, 0, 0, 0 }, .n = .{ wide, 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
            try h.norm(y, n, wide, epsilon, gains + 3 * wide * 4, kind, in);
            try h.apply(&b.up, in, n, 0, large, 0);
            // (this one is the gelu made of tanh)
            try d.run(.gelu, n * hidden, .{ .p = .{ large, 0, 0, in, 0, 0 }, .n = .{ hidden, nn.number(kind), 0, 0, 0, 0, 0, 0, 0, 0 } });
            try h.apply(&b.down, in, n, 0, z, 0);
            try d.run(.add_gated, n * wide, .{ .p = .{ y, z, gains + 5 * wide * 4, 0, 0, 0 }, .n = .{ wide, 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
            try d.breathe();
        }
        try h.norm(y, n, wide, epsilon, self.gainOf(layers, step), kind, in);
        try h.apply(&self.out, in, n, 0, z, 0);
        try d.get(std.mem.sliceAsBytes(out), z);
    }
    /// What lies up to 15 rows around, bent.
    fn nearby(h: *const Hand, f: *const Filter, x: u64, n: u64, out: u64) Error!void {
        const each = wide / groups;
        for (0..groups) |g| {
            const own: Filter = .{ .w = f.w + g * each * near_places * each * bytesOf(f.kind), .in = each, .out = each, .places = near_places, .kind = f.kind };
            try h.slide(&own, x + g * each * 4, n, n, .{ .before = near_places / 2, .line = wide, .out_line = wide }, out + g * each * 4);
        }
        try h.s.bias(out, f.bias, n, wide);
        try h.bendHere(out, .mish, 0, n * wide);
    }

    /// Goes one step with all of x.
    pub fn advance(self: *const Painter, h: *const Hand, x: []f32, step: usize, guidance: f32) Error!void {
        const with = S.ways[0][0..x.len];
        try self.ask(h, x, step, false, with);
        if (guidance > 0) {
            const without = S.ways[1][0..x.len];
            try self.ask(h, x, step, true, without);
            for (with, without) |*w, o| w.* += guidance * (w.* - o);
        }
        const by: f32 = @floatCast(timeOf(step + 1, self.steps) - timeOf(step, self.steps));
        for (x, with) |*v, w| {
            if (!std.math.isFinite(w)) return error.NotSound;
            v.* += by * w;
        }
    }
};

/// Where a step begins. The makers' choice: small steps first, and for some
/// numbers of steps those that they found to be worth it.
pub fn timeOf(step: usize, steps: usize) f64 {
    const chosen = [_][]const u8{
        &.{ 0, 2, 4, 8, 16, 32 },
        &.{ 0, 2, 4, 6, 8, 16, 32 },
        &.{ 0, 2, 4, 6, 8, 16, 24, 32 },
        &.{ 0, 2, 4, 6, 8, 12, 16, 20, 24, 28, 32 },
        &.{ 0, 2, 4, 6, 8, 10, 12, 14, 16, 20, 24, 28, 32 },
        &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 10, 12, 14, 16, 20, 24, 28, 32 },
    };
    const even = for (chosen) |c| {
        if (c.len == steps + 1) break @as(f64, @floatFromInt(c[step])) / 32;
    } else @as(f64, @floatFromInt(step)) / @as(f64, @floatFromInt(steps));
    return 1 - @cos(std.math.pi / 2.0 * even);
}
/// What the network reads of a time: sines, then cosines.
fn waveRow(time: f64, out: *[waves]f32) void {
    const half = waves / 2;
    for (0..half) |i| {
        const angle = time * @exp(-@log(@as(f64, 10000)) * @as(f64, @floatFromInt(i)) / (half - 1));
        out[i] = @floatCast(@sin(angle));
        out[half + i] = @floatCast(@cos(angle));
    }
}
/// Channels that are louder than the others over all rows grow ("global
/// response normalization", paper 2301.00808).
fn respond(x: []f32, gamma: *const [read_hidden]f32, beta: *const [read_hidden]f32) void {
    var sums: [read_hidden]f64 = @splat(0);
    const n = x.len / read_hidden;
    for (0..n) |r| for (x[r * read_hidden ..][0..read_hidden], &sums) |v, *s| {
        s.* += @as(f64, v) * v;
    };
    var mean: f64 = 0;
    for (&sums) |*s| {
        s.* = @sqrt(s.*);
        mean += s.* / read_hidden;
    }
    var by: [read_hidden]f32 = undefined;
    for (&by, sums, gamma) |*b, s, g| b.* = @floatCast(1 + g * s / (mean + 1e-6));
    for (0..n) |r| for (x[r * read_hidden ..][0..read_hidden], by, beta) |*v, b, c| {
        v.* = v.* * b + c;
    };
}

test "dialects: the steps' times, and lanes that turn together" {
    const t = std.testing;
    try t.expectEqual(@as(f64, 0), timeOf(0, 32));
    try t.expectApproxEqAbs(@as(f64, 1), timeOf(32, 32), 1e-15);
    try t.expectApproxEqAbs(@as(f64, 1 - 0.7071067811865476), timeOf(16, 32), 1e-15);
    // 10 steps: the fifth begins at 8 of 32.
    try t.expectApproxEqAbs(@as(f64, 1 - 0.9238795325112867), timeOf(4, 10), 1e-15);
    try t.expectEqual(@as(usize, 64), Painter.laneOf(64));
    try t.expectEqual(@as(usize, 66), Painter.laneOf(65));
    try t.expectEqual(@as(usize, 65), Painter.laneOf(96));
    try t.expectEqual(@as(usize, 127), Painter.laneOf(127));
}
test "dialects: louder channels grow" {
    const t = std.testing;
    const S = struct {
        var x: [2 * read_hidden]f32 = @splat(0);
        var gamma: [read_hidden]f32 = @splat(0.5);
        var beta: [read_hidden]f32 = @splat(0.25);
    };
    // Lengths 5 and 0 else: the mean is 5 / 1024.
    S.x[3] = 3;
    S.x[read_hidden + 3] = 4;
    respond(&S.x, &S.gamma, &S.beta);
    const by = 1 + 0.5 * 5.0 / (5.0 / 1024.0 + 1e-6);
    try t.expectApproxEqRel(@as(f32, @floatCast(3 * by + 0.25)), S.x[3], 1e-5);
    try t.expectEqual(@as(f32, 0.25), S.x[4]);
}
