//! From what is said, and how high, to what the generator of one voice
//! speaks: the two middle networks of VITS (paper 2106.06103).
//!
//!   rows of what is said + 255 heights -> six layers of attention that know
//!   how far apart two rows are (1803.02155) -> a mean and a spread ->
//!   noise between them -> four couplings, taken backwards -> 192 numbers
//!
//! Layers and names after RVC's infer/module (MIT License, Copyright (c)
//! 2023 liujing04, 源文雨, Ftps), which come from VITS (MIT License,
//! Copyright (c) 2021 Jaehyeon Kim), written anew here.
//!
//! The attention itself is worked out on this processor: it is small, and
//! none of the card programs knows such distances.
const std = @import("std");
const gen = @import("image_gen");
const hand = @import("../voices/hand.sig");
const files = @import("files.sig");
const Hand = hand.Hand;
const Filter = hand.Filter;
const Name = gen.weights.Name;
const Pool = @import("task_pool").Pool;
const number = gen.nn.number;
pub const Error = hand.Error;

pub const wide = 192;
const half = wide / 2;
pub const heights = 256;
/// Numbers that tell who speaks.
pub const own = 256;
const heads = 2;
const lanes = wide / heads;
const layers = 6;
const hidden = 768;
/// Rows whose distance is known.
const near = 10;
const couplings = 4;
const waves = 3;
const epsilon = 1e-5;
/// Rows at once: half a minute.
pub const max_rows = 3000;

const Block = struct {
    qkv: Filter,
    out: Filter,
    first: u64,
    up: Filter,
    down: Filter,
    second: u64,
};
const Coupling = struct {
    in: Filter,
    look: [waves]Filter,
    give: [waves]Filter,
    out: Filter,
};

/// Of one file at a time.
const S = struct {
    var by_key: [layers][(2 * near + 1) * lanes]f32 = undefined;
    var by_value: [layers][(2 * near + 1) * lanes]f32 = undefined;
    var height: [heights * wide]f32 = undefined;
    /// The filters' own shifts; what tells who speaks is added to them.
    var shifts: [couplings][waves][2 * wide]f32 = undefined;
    /// Queries, keys and values: head by head, row by row.
    var parts: [3][max_rows * wide]f32 = undefined;
    var three: [max_rows * 3 * wide]f32 = undefined;
    var mixed: [max_rows * wide]f32 = undefined;
    var two: [max_rows * 2 * wide]f32 = undefined;
    var one: [max_rows * half]f32 = undefined;
};

pub const Way = struct {
    said: Filter = .{},
    pitched: bool = false,
    blocks: [layers]Block = undefined,
    spread: Filter = .{},
    couplings: [couplings]Coupling = undefined,

    pub fn load(self: *Way, l: *hand.Loader, form: *const files.Form) Error!void {
        const top = "enc_p.";
        self.said = try l.matrix(top, "emb_phone", true, wide, form.said);
        self.pitched = form.pitched;
        if (!l.count and form.pitched) (try l.file.tensor(top ++ "emb_pitch.weight", &.{ heights, wide })).read(0, &S.height);
        var name: Name = .{};
        for (&self.blocks, 0..) |*b, i| {
            const looks = try name.of(top ++ "encoder.attn_layers.{d}.", .{i});
            b.qkv = try l.stack(looks, &.{ "conv_q", "conv_k", "conv_v" }, &.{ true, true, true }, wide, wide);
            b.out = try l.matrix(looks, "conv_o", true, wide, wide);
            if (!l.count) inline for (.{ "emb_rel_k", "emb_rel_v" }, .{ &S.by_key, &S.by_value }) |end, to| {
                var full: Name = .{};
                (try l.file.tensor(try full.of("{s}" ++ end, .{looks}), &.{ 1, 2 * near + 1, lanes })).read(0, &to[i]);
            };
            b.first = try normOf(l, try name.of(top ++ "encoder.norm_layers_1.{d}", .{i}));
            const makes = try name.of(top ++ "encoder.ffn_layers.{d}.", .{i});
            b.up = try l.filter(makes, "conv_1", true, hidden, wide, 3);
            b.down = try l.filter(makes, "conv_2", true, wide, hidden, 3);
            b.second = try normOf(l, try name.of(top ++ "encoder.norm_layers_2.{d}", .{i}));
        }
        self.spread = try l.matrix(top, "proj", true, 2 * wide, wide);
        const kind = l.h.kind();
        for (&self.couplings, 0..) |*c, i| {
            const n = 2 * i;
            c.in = try l.matrix(try name.of("flow.flows.{d}.", .{n}), "pre", true, wide, half);
            for (&c.look, &c.give, 0..) |*f, *g, k| {
                f.* = try l.wound(try name.of("flow.flows.{d}.enc.in_layers.{d}", .{ n, k }), 2 * wide, wide, 5, kind);
                if (!l.count) (try l.file.tensor(try name.of("flow.flows.{d}.enc.in_layers.{d}.bias", .{ n, k }), &.{2 * wide})).read(0, &S.shifts[i][k]);
                g.* = try l.wound(try name.of("flow.flows.{d}.enc.res_skip_layers.{d}", .{ n, k }), if (k + 1 < waves) 2 * wide else wide, wide, 1, kind);
            }
            c.out = try l.matrix(try name.of("flow.flows.{d}.", .{n}), "post", true, half, wide);
        }
    }
    /// Shift and scale one after the other, under the names they have here.
    fn normOf(l: *hand.Loader, prefix: []const u8) Error!u64 {
        const to = try l.h.d.take(wide * 8);
        if (l.count) return to;
        var x: [2 * wide]f32 = undefined;
        var name: Name = .{};
        (try l.file.tensor(try name.of("{s}.beta", .{prefix}), &.{wide})).read(0, x[0..wide]);
        (try l.file.tensor(try name.of("{s}.gamma", .{prefix}), &.{wide})).read(0, x[wide..]);
        try l.h.s.send(to, &x);
        return to;
    }

    /// Who speaks from now on; the file is the one that was loaded.
    pub fn speaker(self: *const Way, h: *const Hand, file: *const hand.File, who: *const [own]f32) Error!void {
        const T = struct {
            var w: [own]f32 = undefined;
            var lengths: [2 * wide * waves]f32 = undefined;
            var shifts: [2 * wide * waves]f32 = undefined;
        };
        const all = 2 * wide * waves;
        for (&self.couplings, &S.shifts, 0..) |*c, *shifts, i| {
            var name: Name = .{};
            const from = 2 * i;
            const v = try file.tensor(try name.of("flow.flows.{d}.enc.cond_layer.parametrizations.weight.original1", .{from}), &.{ all, own, 1 });
            (try file.tensor(try name.of("flow.flows.{d}.enc.cond_layer.parametrizations.weight.original0", .{from}), &.{ all, 1, 1 })).read(0, &T.lengths);
            (try file.tensor(try name.of("flow.flows.{d}.enc.cond_layer.bias", .{from}), &.{all})).read(0, &T.shifts);
            for (&T.shifts, T.lengths, 0..) |*y, length, o| {
                v.read(o * own, &T.w);
                var sum: f64 = 0;
                var both: f64 = 0;
                for (T.w, who) |w, g| {
                    sum += @as(f64, w) * w;
                    both += @as(f64, w) * g;
                }
                if (sum > 0) y.* += @floatCast(both * length / @sqrt(sum));
            }
            for (&c.look, shifts, 0..) |*f, *plain, k| {
                const more = T.shifts[k * 2 * wide ..][0 .. 2 * wide];
                for (more, plain) |*y, x| y.* += x;
                try h.s.send(f.bias, more);
            }
        }
        // (the numbers sent are used again for the next voice)
        try h.d.breathe();
    }

    /// Memory for `max_rows` beside what stays.
    pub fn need() u64 {
        return 10 * max_rows * hidden * 4 + (32 << 20) + (4 << 20);
    }

    /// said[row][form.said] and a height of 1 to 255 for each row, to the
    /// mean and the logarithm of the spread, [row][wide] each.
    pub fn read(self: *const Way, h: *const Hand, said: []const f32, steps: []const u8, mean: []f32, spread: []f32) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const rows = steps.len;
        const n = rows * wide;
        std.debug.assert(rows != 0 and rows <= max_rows and said.len == rows * self.said.in and mean.len == n and spread.len == n);
        const kind = h.kind();
        const x = try d.take(n * 4);
        const z = try d.take(n * 4);
        const narrowed = try d.take(rows * @max(wide, self.said.in) * hand.width(kind));
        {
            const inside = d.used;
            defer d.used = inside;
            const in = try d.take(said.len * 4);
            try h.s.send(in, said);
            try h.narrow(in, said.len, narrowed);
            try h.apply(&self.said, narrowed, rows, 0, x, 0);
            if (self.pitched) {
                for (steps, 0..) |s, i| @memcpy(S.mixed[i * wide ..][0..wide], S.height[@as(usize, s) * wide ..][0..wide]);
                try h.s.send(z, S.mixed[0..n]);
                try h.s.add(x, z, n);
            }
            try d.breathe();
        }
        try h.bend(x, .leaky, 0.1, @sqrt(@as(f32, wide)), n, .f32, x);
        const three = try d.take(3 * n * 4);
        const up = try d.take(rows * hidden * 4);
        for (&self.blocks, 0..) |*b, i| {
            try h.narrow(x, n, narrowed);
            try h.apply(&b.qkv, narrowed, rows, 0, three, 0);
            try d.get(std.mem.sliceAsBytes(S.three[0 .. 3 * n]), three);
            look(d.pool, i, rows);
            try h.s.send(z, S.mixed[0..n]);
            try h.narrow(z, n, narrowed);
            try h.apply(&b.out, narrowed, rows, 0, z, 0);
            try h.s.add(x, z, n);
            try h.norm(x, rows, wide, epsilon, b.first, .f32, x);
            try h.slide(&b.up, x, rows, rows, .{ .before = 1 }, up);
            try h.bendHere(up, .relu, 0, rows * hidden);
            try h.slide(&b.down, up, rows, rows, .{ .before = 1 }, z);
            try h.s.add(x, z, n);
            try h.norm(x, rows, wide, epsilon, b.second, .f32, x);
        }
        try h.narrow(x, n, narrowed);
        try h.apply(&self.spread, narrowed, rows, 0, three, 0);
        const two = S.two[0 .. 2 * n];
        try d.get(std.mem.sliceAsBytes(two), three);
        for (0..rows) |r| {
            @memcpy(mean[r * wide ..][0..wide], two[2 * r * wide ..][0..wide]);
            @memcpy(spread[r * wide ..][0..wide], two[(2 * r + 1) * wide ..][0..wide]);
        }
    }

    /// The four couplings backwards, in place: x[row][wide].
    pub fn back(self: *const Way, h: *const Hand, x: []f32) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const rows = x.len / wide;
        std.debug.assert(rows != 0 and rows <= max_rows and x.len == rows * wide);
        const kind = h.kind();
        const a = try d.take(rows * wide * 4);
        const read_ = try d.take(rows * wide * hand.width(kind));
        const kept = try d.take(rows * wide * 4);
        const y = try d.take(rows * 2 * wide * 4);
        const u = try d.take(rows * 2 * wide * 4);
        const v = try d.take(rows * wide * 4);
        const some = S.one[0 .. rows * half];
        var left: usize = couplings;
        while (left != 0) {
            left -= 1;
            const c = &self.couplings[left];
            // All numbers of a row the other way round.
            for (0..rows) |r| {
                const row = x[r * wide ..][0..wide];
                std.mem.reverse(f32, row);
                @memcpy(some[r * half ..][0..half], row[0..half]);
            }
            try h.s.send(a, some);
            try h.narrow(a, some.len, read_);
            try h.apply(&c.in, read_, rows, 0, a, 0);
            for (&c.look, &c.give, 0..) |*looks, *gives, k| {
                try h.slide(looks, a, rows, rows, .{ .before = 2 }, y);
                // tanh of one half times the curve from 0 to 1 of the other:
                // the first is bent alone, then both stand side by side again.
                try take(h, y + wide * 4, rows, v);
                try h.bendHere(y, .tanh, 0, rows * 2 * wide);
                {
                    const inside = d.used;
                    defer d.used = inside;
                    const t = try d.take(rows * wide * 4);
                    try take(h, y, rows, t);
                    try h.run(.beside, rows * 2 * wide, .{ .p = .{ t, v, u, 0, 0, 0 }, .n = .{ wide, wide, 0, 0, 0, 0, 0, 0, 0, 0 } });
                }
                try h.run(.joined, rows * wide, .{ .p = .{ u, read_, 0, 0, 0, 0 }, .n = .{ wide, number(kind), 0, 0, 0, 0, 0, 0, 0, 0 } });
                try h.apply(gives, read_, rows, 0, y, 0);
                if (k + 1 < waves) {
                    try take(h, y, rows, v);
                    try h.s.add(a, v, rows * wide);
                    try take(h, y + wide * 4, rows, v);
                }
                // (the last one gives only this)
                const given = if (k + 1 < waves) v else y;
                if (k == 0) try h.s.copy(given, kept, rows * wide) else try h.s.add(kept, given, rows * wide);
            }
            try h.narrow(kept, rows * wide, read_);
            try h.apply(&c.out, read_, rows, 0, y, 0);
            try d.get(std.mem.sliceAsBytes(some), y);
            for (0..rows) |r| for (x[r * wide + half ..][0..half], some[r * half ..][0..half]) |*o, m| {
                o.* -= m;
            };
        }
    }
    /// The first `wide` numbers of rows that are twice as long.
    fn take(h: *const Hand, from: u64, rows: u64, to: u64) Error!void {
        return h.run(.unfold, rows * wide, .{ .p = .{ from, to, 0, 0, 0, 0 }, .n = .{ wide, 1, 1, 0, @intCast(rows), 1, number(.f32), 2 * wide, 0, 1 } });
    }
};

/// Attention of `S.three` to `S.mixed`:
///   score = q . (k + key distance) / root of the lanes
///   out = sum of share * (v + value distance)
fn look(pool: *Pool, layer: usize, rows: usize) void {
    for (0..rows) |r| for (0..3) |p| for (0..heads) |head| {
        @memcpy(S.parts[p][(head * rows + r) * lanes ..][0..lanes], S.three[(r * 3 + p) * wide + head * lanes ..][0..lanes]);
    };
    const Job = struct {
        layer: usize,
        rows: usize,
        const share = 16;
        const Eight = @Vector(8, f32);
        fn at(x: []const f32, i: usize) Eight {
            return x[i..][0..8].*;
        }
        pub fn run(j: *const @This(), part: usize) void {
            const n = j.rows;
            const first = part * share;
            for (first..@min(heads * n, first + share)) |line| {
                const head = line / n;
                const row = line % n;
                const q = S.parts[0][line * lanes ..][0..lanes];
                const k = S.parts[1][head * n * lanes ..][0 .. n * lanes];
                const v = S.parts[2][head * n * lanes ..][0 .. n * lanes];
                var scores: [max_rows]f32 = undefined;
                var most: f32 = -std.math.inf(f32);
                for (scores[0..n], 0..) |*s, i| {
                    var sum: Eight = @splat(0);
                    var l: usize = 0;
                    if (i + near >= row and i <= row + near) {
                        const far = S.by_key[j.layer][(i + near - row) * lanes ..][0..lanes];
                        while (l < lanes) : (l += 8) sum += at(q, l) * (at(k, i * lanes + l) + at(far, l));
                    } else while (l < lanes) : (l += 8) sum += at(q, l) * at(k, i * lanes + l);
                    s.* = @reduce(.Add, sum) / @sqrt(@as(f32, lanes));
                    most = @max(most, s.*);
                }
                var whole: f32 = 0;
                for (scores[0..n]) |*s| {
                    s.* = @exp(s.* - most);
                    whole += s.*;
                }
                var out: [lanes / 8]Eight = @splat(@splat(0));
                for (scores[0..n], 0..) |s, i| {
                    const by: Eight = @splat(s / whole);
                    if (i + near >= row and i <= row + near) {
                        const far = S.by_value[j.layer][(i + near - row) * lanes ..][0..lanes];
                        for (&out, 0..) |*o, l| o.* += by * (at(v, i * lanes + 8 * l) + at(far, 8 * l));
                    } else for (&out, 0..) |*o, l| {
                        o.* += by * at(v, i * lanes + 8 * l);
                    }
                }
                for (out, 0..) |o, l| S.mixed[row * wide + head * lanes + 8 * l ..][0..8].* = o;
            }
        }
    };
    pool.each((heads * rows + Job.share - 1) / Job.share, &Job{ .layer = layer, .rows = rows });
}

test "rvc: attention that knows how far apart two rows are, by hand" {
    const t = std.testing;
    var pool: Pool = .{};
    const rows = 25;
    gen.schedule.noise(1, S.three[0 .. rows * 3 * wide]);
    gen.schedule.noise(2, &S.by_key[0]);
    gen.schedule.noise(3, &S.by_value[0]);
    look(&pool, 0, rows);
    for ([_]usize{ 0, 12, 24 }) |row| for (0..heads) |head| {
        var shares: [rows]f64 = undefined;
        var whole: f64 = 0;
        for (&shares, 0..) |*s, key| {
            var sum: f64 = 0;
            for (0..lanes) |l| {
                const q: f64 = S.three[row * 3 * wide + head * lanes + l];
                var k: f64 = S.three[(key * 3 + 1) * wide + head * lanes + l];
                const far = @as(i64, @intCast(key)) - @as(i64, @intCast(row));
                if (@abs(far) <= near) k += S.by_key[0][@as(usize, @intCast(far + near)) * lanes + l];
                sum += q * k;
            }
            s.* = @exp(sum / @sqrt(96.0));
            whole += s.*;
        }
        for ([_]usize{ 0, 50, 95 }) |l| {
            var sum: f64 = 0;
            for (shares, 0..) |s, key| {
                var v: f64 = S.three[(key * 3 + 2) * wide + head * lanes + l];
                const far = @as(i64, @intCast(key)) - @as(i64, @intCast(row));
                if (@abs(far) <= near) v += S.by_value[0][@as(usize, @intCast(far + near)) * lanes + l];
                sum += s / whole * v;
            }
            try t.expectApproxEqAbs(sum, @as(f64, S.mixed[row * wide + head * lanes + l]), 1e-4);
        }
    };
}
