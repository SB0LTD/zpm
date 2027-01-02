//! Layers that carry states, in a tiny made-up model of the family of Qwen3.5:
//! the processor against sums written down from the formulas, going back to
//! earlier places, and the card's kernels against the processor.
const std = @import("std");
const exported = @import("model_export");
const Pool = @import("task_pool").Pool;
const model = @import("model.sig");
const decoder = @import("decoder.sig");
const states = @import("states.sig");
const kernels = @import("card_kernels.sig");
const play = @import("card_play.sig");
const Cards = @import("cards.sig").Cards;
const Shelf = @import("shelf.sig").Shelf;
const eyes = @import("eyes.sig");
const Never = @import("engine.sig").Never;
const testing = std.testing;

const width = 16;
const inner = 24;
const heads = 2;
const head = 8;
const vocabulary = 12;
const shape: states.Shape = .{ .keys = 2, .key = 8, .values = 4, .value = 4, .kernel = 4 };
const places = 256;

/// The file, the model in it, and a decoder for it.
const Tiny = struct {
    var file: [1 << 18]u8 align(64) = undefined;
    var data: [1 << 17]u8 align(64) = undefined;
    var header: [1 << 15]u8 = undefined;
    var names: [1 << 13]u8 = undefined;
    var work: [1 << 20]u8 align(64) = undefined;
    var rooms: [8 << 20]u8 align(64) = undefined;
    var m: model.Model = undefined;
    var d: decoder.Decoder = undefined;
    var cards: Cards = .{};
    var pool: Pool = .{};
    var space: exported.Storage = undefined;
    var more: exported.Storage = undefined;

    const Make = struct {
        b: exported.gguf.Builder,
        names: exported.Storage,
        random: std.Random.DefaultPrng,
        at: usize = 0,

        /// Numbers around `middle`, `rows` lines of `cols`.
        fn add(k: *Make, comptime format: []const u8, args: anytype, cols: usize, rows: usize, middle: f32, wide: f32) !void {
            k.b.tensor(&.{ .name = try k.names.print(format, args), .n_dims = if (rows == 1) 1 else 2, .dims = .{ cols, rows, 1, 1 }, .type = .f32, .offset = k.at });
            for (0..cols * rows) |i| {
                const x = middle + wide * k.random.random().floatNorm(f32);
                std.mem.writeInt(u32, data[k.at + 4 * i ..][0..4], @bitCast(x), .little);
            }
            k.at = std.mem.alignForward(usize, k.at + 4 * cols * rows, k.b.alignment);
        }
    };
    /// Four layers, of which the third looks back, and a fifth that only
    /// guesses further tokens.
    fn open(slots: usize) !void {
        @memset(&data, 0);
        var k: Make = .{ .b = .init(&header), .names = .init(&names), .random = .init(7) };
        const b = &k.b;
        b.string("general.architecture", "qwen35");
        b.number("qwen35.embedding_length", u32, width);
        b.number("qwen35.feed_forward_length", u32, inner);
        b.number("qwen35.block_count", u32, 5);
        b.number("qwen35.context_length", u32, 1024);
        b.number("qwen35.attention.head_count", u32, heads);
        b.number("qwen35.attention.head_count_kv", u32, 1);
        b.number("qwen35.attention.key_length", u32, head);
        b.number("qwen35.attention.value_length", u32, head);
        b.number("qwen35.attention.layer_norm_rms_epsilon", f32, 1e-6);
        b.number("qwen35.rope.dimension_count", u32, 4);
        b.number("qwen35.rope.freq_base", f32, 10000);
        b.numbers("qwen35.rope.dimension_sections", i32, &.{ 1, 1, 0, 0 });
        b.number("qwen35.ssm.conv_kernel", u32, shape.kernel);
        b.number("qwen35.ssm.state_size", u32, shape.key);
        b.number("qwen35.ssm.group_count", u32, shape.keys);
        b.number("qwen35.ssm.time_step_rank", u32, shape.values);
        b.number("qwen35.ssm.inner_size", u32, comptime shape.out());
        try k.add("token_embd.weight", .{}, width, vocabulary, 0, 1);
        try k.add("output_norm.weight", .{}, width, 1, 1, 0.1);
        try k.add("output.weight", .{}, width, vocabulary, 0, 0.25);
        for (0..4) |i| {
            try k.add("blk.{d}.attn_norm.weight", .{i}, width, 1, 1, 0.1);
            try k.add("blk.{d}.post_attention_norm.weight", .{i}, width, 1, 1, 0.1);
            try k.add("blk.{d}.ffn_gate.weight", .{i}, width, inner, 0, 0.25);
            try k.add("blk.{d}.ffn_up.weight", .{i}, width, inner, 0, 0.25);
            try k.add("blk.{d}.ffn_down.weight", .{i}, inner, width, 0, 0.2);
            if (i == 2) {
                try k.add("blk.{d}.attn_q.weight", .{i}, width, 2 * heads * head, 0, 0.25);
                try k.add("blk.{d}.attn_k.weight", .{i}, width, head, 0, 0.25);
                try k.add("blk.{d}.attn_v.weight", .{i}, width, head, 0, 0.25);
                try k.add("blk.{d}.attn_output.weight", .{i}, heads * head, width, 0, 0.25);
                try k.add("blk.{d}.attn_q_norm.weight", .{i}, head, 1, 1, 0.1);
                try k.add("blk.{d}.attn_k_norm.weight", .{i}, head, 1, 1, 0.1);
                continue;
            }
            try k.add("blk.{d}.attn_qkv.weight", .{i}, width, comptime shape.mixed(), 0, 0.25);
            try k.add("blk.{d}.attn_gate.weight", .{i}, width, comptime shape.out(), 0, 0.25);
            try k.add("blk.{d}.ssm_alpha.weight", .{i}, width, shape.values, 0, 0.25);
            try k.add("blk.{d}.ssm_beta.weight", .{i}, width, shape.values, 0, 0.25);
            try k.add("blk.{d}.ssm_conv1d.weight", .{i}, shape.kernel, comptime shape.mixed(), 0, 0.6);
            try k.add("blk.{d}.ssm_a", .{i}, shape.values, 1, -4, 1);
            try k.add("blk.{d}.ssm_dt.bias", .{i}, shape.values, 1, -3, 0.5);
            try k.add("blk.{d}.ssm_norm.weight", .{i}, shape.value, 1, 1, 0.1);
            try k.add("blk.{d}.ssm_out.weight", .{i}, comptime shape.out(), width, 0, 0.25);
        }
        try k.add("blk.{d}.nextn.eh_proj.weight", .{4}, 2 * width, width, 0, 1);
        const top = try b.finish();
        @memcpy(file[0..top.len], top);
        @memcpy(file[top.len..][0..k.at], data[0..k.at]);

        space = .init(&work);
        m = undefined;
        try m.open(&space, file[0 .. top.len + k.at]);
        m.read(places) catch |err| {
            std.debug.print("{s}\n", .{m.why});
            return err;
        };
        cards = .{};
        pool = .{};
        try pool.start(4);
        const plan: decoder.Plan = .{ .context = places, .slots = slots };
        try testing.expect(decoder.Decoder.bytesFor(&m, &cards, plan, pool.helpers + 1) <= rooms.len);
        // No more than it said.
        more = .init(rooms[0..decoder.Decoder.bytesFor(&m, &cards, plan, pool.helpers + 1)]);
        try d.open(&m, &cards, &pool, plan, &more);
    }
    fn close() void {
        pool.stop();
    }
    /// The scores after each of these tokens, which go on at `place`.
    fn read(slot: u32, tokens: []const u32, place: usize, prompt: bool, to: []f32) !void {
        try readUntil(slot, tokens, place, prompt, to, Never{});
    }
    fn readUntil(slot: u32, tokens: []const u32, place: usize, prompt: bool, to: []f32, stop: anytype) !void {
        var rows: [places]decoder.Row = undefined;
        for (rows[0..tokens.len], place..) |*row, p| row.* = .{ .slot = slot, .place = @intCast(p) };
        try d.read(.{ .tokens = tokens, .rows = rows[0..tokens.len], .prompt = prompt, .to = to }, stop);
    }
};

// ── The formulas ────────────────────────────────────────────────────────────

/// One text through the model, token by token, in f64. Keys and values are
/// kept in halves, as the decoder keeps them.
const Plain = struct {
    var history: [4][places + 4][shape.mixed()]f64 = undefined;
    var s: [4][shape.values][shape.key][shape.value]f64 = undefined;
    var keys: [places][head]f64 = undefined;
    var values: [places][head]f64 = undefined;
    /// Of a text with pictures: where each token stands, and the rows that
    /// pictures have in the place of words.
    var spots: ?[]const [3]i32 = null;
    var given: []const f32 = &.{};

    fn times(w: *const model.Matrix, x: []const f64, out: []f64) void {
        for (out, 0..) |*o, r| {
            o.* = 0;
            for (x, 0..) |v, c| o.* += v * @as(f32, @bitCast(std.mem.readInt(u32, w.row(r)[4 * c ..][0..4], .little)));
        }
    }
    fn norm(x: []const f64, gain: []const f32, eps: f64, out: []f64) void {
        var sum: f64 = 0;
        for (x) |v| sum += v * v;
        const by = 1 / @sqrt(sum / @as(f64, @floatFromInt(x.len)) + eps);
        for (out, x, gain) |*o, v, g| o.* = v * by * g;
    }
    fn sigmoid(x: f64) f64 {
        return 1 / (1 + @exp(-x));
    }
    fn short(x: []const f64, out: []f64) void {
        var sum: f64 = 1e-6;
        for (x) |v| sum += v * v;
        for (out, x) |*o, v| o.* = v / @sqrt(sum);
    }
    fn turn(x: *[head]f64, place: usize) void {
        for (0..2) |p| {
            // The first pair turns by the time, the second by the row.
            const at: usize = if (spots) |all| @intCast(all[place][p]) else place;
            const a = @as(f64, @floatFromInt(at)) * std.math.pow(f64, 10000, -@as(f64, @floatFromInt(2 * p)) / 4);
            const one = x[p];
            const two = x[p + 2];
            x[p] = one * @cos(a) - two * @sin(a);
            x[p + 2] = one * @sin(a) + two * @cos(a);
        }
    }
    fn run(m: *const model.Model, tokens: []const u32, out: []f64) void {
        history = @splat(@splat(@splat(0)));
        s = @splat(@splat(@splat(@splat(0))));
        for (tokens, 0..) |token, t| {
            var x: [width]f64 = undefined;
            for (&x, 0..) |*v, c| v.* = if (token >> 31 != 0) given[t * width + c] else @as(f32, @bitCast(std.mem.readInt(u32, m.words.row(token)[4 * c ..][0..4], .little)));
            for (m.layers, 0..) |*l, i| {
                var n: [width]f64 = undefined;
                var y: [width]f64 = undefined;
                norm(&x, l.attention_norm, m.eps, &n);
                if (i == 2) attend(l, m.eps, t, &n, &y) else carry(l, i, m.eps, t, &n, &y);
                for (&x, y) |*v, more| v.* += more;
                norm(&x, l.forward_norm, m.eps, &n);
                var gate: [inner]f64 = undefined;
                var up: [inner]f64 = undefined;
                times(&l.gate, &n, &gate);
                times(&l.up, &n, &up);
                for (&gate, up) |*g, u| g.* = g.* * sigmoid(g.*) * u;
                times(&l.down, &gate, &y);
                for (&x, y) |*v, more| v.* += more;
            }
            var n: [width]f64 = undefined;
            norm(&x, m.norm, m.eps, &n);
            times(&m.out, &n, out[t * vocabulary ..][0..vocabulary]);
        }
    }
    fn attend(l: *const model.Layer, eps: f64, t: usize, n: []const f64, y: []f64) void {
        var both: [2 * heads * head]f64 = undefined;
        times(&l.q, n, &both);
        var k: [head]f64 = undefined;
        var v: [head]f64 = undefined;
        times(&l.k, n, &k);
        times(&l.v, n, &v);
        norm(&k, l.k_norm, eps, &k);
        turn(&k, t);
        for (&keys[t], k) |*to, a| to.* = @as(f16, @floatCast(a));
        for (&values[t], v) |*to, a| to.* = @as(f16, @floatCast(a));
        var seen: [heads * head]f64 = @splat(0);
        for (0..heads) |h| {
            var q: [head]f64 = both[h * 2 * head ..][0..head].*;
            norm(&q, l.q_norm, eps, &q);
            turn(&q, t);
            var shares: [places]f64 = undefined;
            var sum: f64 = 0;
            for (shares[0 .. t + 1], keys[0 .. t + 1]) |*to, *key| {
                var score: f64 = 0;
                for (q, key) |a, b| score += a * b;
                to.* = @exp(score / @sqrt(@as(f64, head)));
                sum += to.*;
            }
            for (shares[0 .. t + 1], values[0 .. t + 1]) |share, *value| for (seen[h * head ..][0..head], value) |*to, a| {
                to.* += a * share / sum;
            };
            for (seen[h * head ..][0..head], both[(h * 2 + 1) * head ..][0..head]) |*to, gate| to.* *= sigmoid(gate);
        }
        times(&l.o, &seen, y);
    }
    fn carry(l: *const model.Layer, i: usize, eps: f64, t: usize, n: []const f64, y: []f64) void {
        const line = comptime shape.mixed();
        const out = comptime shape.out();
        // Three empty tokens stand before the first.
        times(&l.mixed, n, &history[i][t + 3]);
        var x: [line]f64 = undefined;
        for (&x, 0..) |*to, c| {
            var sum: f64 = 0;
            for (0..shape.kernel) |tap| sum += history[i][t + tap][c] * l.filter[tap * line + c];
            to.* = sum * sigmoid(sum);
        }
        var z: [out]f64 = undefined;
        var alpha: [shape.values]f64 = undefined;
        var beta: [shape.values]f64 = undefined;
        times(&l.zed, n, &z);
        times(&l.alpha, n, &alpha);
        times(&l.beta, n, &beta);
        var seen: [out]f64 = undefined;
        for (0..shape.values) |h| {
            const own = &s[i][h];
            const from = (h % shape.keys) * shape.key;
            var q: [shape.key]f64 = undefined;
            var k: [shape.key]f64 = undefined;
            short(x[from..][0..shape.key], &q);
            short(x[shape.keys * shape.key + from ..][0..shape.key], &k);
            const g = @exp(l.rate[h] * @log(1 + @exp(alpha[h] + l.step[h])));
            var shown: [shape.value]f64 = undefined;
            for (&shown, 0..) |*to, c| {
                var r: f64 = 0;
                for (own, k) |*row, a| {
                    row[c] *= g;
                    r += a * row[c];
                }
                const delta = sigmoid(beta[h]) * (x[2 * shape.keys * shape.key + h * shape.value + c] - r);
                to.* = 0;
                for (own, k, q) |*row, a, b| {
                    row[c] += a * delta;
                    to.* += b * row[c] / @sqrt(@as(f64, @floatFromInt(shape.key)));
                }
            }
            norm(&shown, l.gain, eps, &shown);
            for (seen[h * shape.value ..][0..shape.value], shown, z[h * shape.value ..][0..shape.value]) |*to, a, b| to.* = a * b * sigmoid(b);
        }
        times(&l.o, &seen, y);
    }
};

const long = 40;
const Scores = struct {
    var want: [long * vocabulary]f64 = undefined;
    var first: [places * vocabulary]f32 = undefined;
    var again: [places * vocabulary]f32 = undefined;
};
fn someTokens(comptime n: usize, seed: u64) [n]u32 {
    var r = std.Random.DefaultPrng.init(seed);
    var all: [n]u32 = undefined;
    for (&all) |*t| t.* = r.random().uintLessThan(u32, vocabulary);
    return all;
}
fn near(want: []const f32, got: []const f32, by: f32) !void {
    for (want, got) |a, b| try testing.expectApproxEqAbs(a, b, by);
}

test "a model whose layers carry states gives what its formulas say" {
    try Tiny.open(1);
    defer Tiny.close();
    const m = &Tiny.m;
    // The layer that only guesses is left alone, and the taps lie by tap.
    try testing.expect(m.layers.len == 4 and m.stateful() and m.countOf(0, 4, true) == 3 and !m.carries(2));
    try testing.expectEqualSlices(usize, &.{ 0, 1, 0, 2 }, m.order);
    const tokens = someTokens(long, 1);
    Plain.run(m, &tokens, &Scores.want);
    try Tiny.read(0, &tokens, 0, true, &Scores.first);
    for (Scores.want, Scores.first[0..Scores.want.len]) |a, b| try testing.expectApproxEqAbs(a, b, 3e-3);
}

test "a text with pictures turns by time, row and column" {
    try Tiny.open(3);
    defer Tiny.close();
    const d = &Tiny.d;
    d.sections = .{ 1, 1, 0 };
    defer Plain.spots = null;
    // 3 across and 2 down, and 2 across and 4 down.
    const pictures = [_]eyes.Seen{
        .{ .hash = 1, .size = .{ .width = 96, .height = 64 }, .at = 5 },
        .{ .hash = 2, .size = .{ .width = 64, .height = 128 }, .at = 20 },
    };
    const S = struct {
        var given: [long * width]f32 = undefined;
        var spots: [long][3]i32 = undefined;
        var rows: [long]decoder.Row = undefined;
        var x: [8 * heads * head]f32 align(16) = undefined;
        var turned: [8 * heads * head]u16 align(16) = undefined;

        fn read(slot: u32, tokens: []const u32, from: usize, to: usize, with: bool, out: []f32) !void {
            for (rows[from..to], from..) |*row, p| row.* = .{ .slot = slot, .place = @intCast(p) };
            const heard = if (tokens[from] >> 31 != 0) given[from * width .. to * width] else null;
            try Tiny.d.read(.{ .tokens = tokens[from..to], .rows = rows[from..to], .heard = heard, .spots = if (with) spots[from..to] else null, .prompt = true, .to = out[from * vocabulary ..][0 .. (to - from) * vocabulary] }, Never{});
        }
    };
    var random = std.Random.DefaultPrng.init(6);
    for (&S.given) |*v| v.* = random.random().floatNorm(f32);
    for (&S.spots, 0..) |*to, p| to.* = eyes.spotOf(&pictures, p);
    var tokens = someTokens(long, 8);
    for (pictures) |p| for (0..p.size.tokens()) |row| {
        tokens[p.at + row] = eyes.tokenOf(p.hash, row);
    };
    Plain.spots = &S.spots;
    Plain.given = &S.given;
    Plain.run(&Tiny.m, &tokens, &Scores.want);
    const all = Scores.first[0 .. long * vocabulary];
    const again = Scores.again[0 .. long * vocabulary];
    for ([_]usize{ 0, 5, 11, 20, 28 }, [_]usize{ 5, 11, 20, 28, long }) |from, to| try S.read(0, &tokens, from, to, true, all);
    for (Scores.want, all) |a, b| try testing.expectApproxEqAbs(a, b, 3e-3);
    // A picture in parts, with a copy of the states inside it to go back to.
    for ([_]usize{ 0, 5, 7, 11, 20 }, [_]usize{ 5, 7, 11, 20, 23 }) |from, to| try S.read(1, &tokens, from, to, true, again);
    try d.mark(1);
    try S.read(1, &tokens, 23, 28, true, again);
    try testing.expectEqual(@as(usize, 23), d.goBack(1, 25));
    for ([_]usize{ 23, 28 }, [_]usize{ 28, long }) |from, to| try S.read(1, &tokens, from, to, true, again);
    try near(all, again, 1e-5);
    // By their places alone they would give something else.
    for ([_]usize{ 0, 5, 11, 20, 28 }, [_]usize{ 5, 11, 20, 28, long }) |from, to| try S.read(1, &tokens, from, to, false, again);
    var most: f32 = 0;
    for (all, again) |a, b| most = @max(most, @abs(a - b));
    try testing.expect(most > 1e-2);

    // A text without pictures is the same to the last bit, beside them or not.
    const text = someTokens(long, 9);
    for (&S.spots, 0..) |*to, p| to.* = eyes.spotOf(&.{}, p);
    try S.read(2, &text, 0, long, false, all);
    try S.read(2, &text, 0, long, true, again);
    try testing.expectEqualSlices(f32, all, again);

    // The card turns by the same table.
    for (&S.spots, 0..) |*to, p| to.* = eyes.spotOf(&pictures, p);
    for ([_]usize{ 0, 5, 11, 20 }, [_]usize{ 5, 11, 20, 28 }) |from, to| try S.read(0, &tokens, from, to, true, again);
    for (&S.x) |*v| v.* = random.random().floatNorm(f32);
    each(.turn, 8 * heads * head / 2, argsOf(.{ &S.x, &S.turned, d.turns.ptr }, .{ head, heads, heads * head, 0, 8, 1, head, 2 }, 0));
    for (0..8) |i| for (0..heads) |h| {
        var want: [head]f64 = undefined;
        for (&want, S.x[(i * heads + h) * head ..][0..head]) |*to, v| to.* = v;
        Plain.turn(&want, 20 + i);
        for (want, S.turned[(h * 8 + i) * head ..][0..head]) |a, b| try testing.expectApproxEqAbs(a, @as(f16, @bitCast(b)), 4e-3);
    };
}

test "pairs of a head by sections" {
    // Those of Qwen3.5: 11 pairs by time, 11 by row, 10 by column.
    var counts: [3]usize = @splat(0);
    for (0..32) |pair| counts[decoder.Decoder.axisOf(.{ 11, 11, 10 }, pair)] += 1;
    try testing.expectEqual([3]usize{ 11, 11, 10 }, counts);
    for ([_]usize{ 0, 1, 2, 3, 29, 30, 31 }, [_]usize{ 0, 1, 2, 0, 2, 0, 1 }) |pair, want| try testing.expectEqual(want, decoder.Decoder.axisOf(.{ 11, 11, 10 }, pair));
    // What is over turns by the time, and so does all of a model without.
    for ([_]usize{ 0, 1, 2, 3, 4, 5 }, [_]usize{ 0, 1, 2, 0, 0, 0 }) |pair, want| try testing.expectEqual(want, decoder.Decoder.axisOf(.{ 4, 1, 1 }, pair));
    for (0..8) |pair| try testing.expectEqual(@as(usize, 0), decoder.Decoder.axisOf(@splat(0), pair));
}

test "states: one by one, in parts and beside others is the same as at once" {
    try Tiny.open(3);
    defer Tiny.close();
    const tokens = someTokens(long, 2);
    const all = Scores.first[0 .. long * vocabulary];
    const again = Scores.again[0 .. long * vocabulary];
    try Tiny.read(0, &tokens, 0, true, all);
    for (tokens, 0..) |_, i| try Tiny.read(1, tokens[i..][0..1], i, false, again[i * vocabulary ..][0..vocabulary]);
    try near(all, again, 1e-5);
    var at: usize = 0;
    for ([_]usize{ 2, 1, 7, 30 }) |n| {
        try Tiny.read(1, tokens[at..][0..n], at, true, again[at * vocabulary ..][0 .. n * vocabulary]);
        at += n;
    }
    try near(all, again, 1e-5);
    // Two conversations in one pass, the second with two tokens at once.
    try Tiny.read(1, tokens[0..10], 0, true, again);
    try Tiny.read(2, tokens[0..20], 0, true, again);
    try Tiny.d.read(.{ .tokens = &.{ tokens[10], tokens[20], tokens[21] }, .rows = &.{ .{ .slot = 1, .place = 10 }, .{ .slot = 2, .place = 20 }, .{ .slot = 2, .place = 21 } }, .to = again }, Never{});
    try near(all[10 * vocabulary ..][0..vocabulary], again[0..vocabulary], 1e-5);
    try near(all[20 * vocabulary ..][0 .. 2 * vocabulary], again[vocabulary..][0 .. 2 * vocabulary], 1e-5);
}

test "states: going back to an earlier place is the same as a fresh text" {
    try Tiny.open(2);
    defer Tiny.close();
    const d = &Tiny.d;
    const old = someTokens(long, 3);
    var new = someTokens(long, 4);
    @memcpy(new[0..14], old[0..14]);
    const all = Scores.first[0 .. long * vocabulary];
    const again = Scores.again[0 .. long * vocabulary];
    try Tiny.read(1, &new, 0, true, all);
    const rest = struct {
        fn same(tokens: []const u32, from: usize, want: []const f32, got: []f32) !void {
            try Tiny.read(0, tokens[from..], from, true, got);
            try near(want[from * vocabulary ..], got[0 .. (tokens.len - from) * vocabulary], 1e-5);
        }
    }.same;

    try Tiny.read(0, old[0..12], 0, true, again);
    try d.mark(0);
    try Tiny.read(0, old[12..], 12, true, again);
    // Where it stands, it stays.
    try testing.expectEqual(@as(usize, long), d.goBack(0, long));
    // They part at 14, and the nearest copy is that of 12.
    try testing.expectEqual(@as(usize, 12), d.goBack(0, 14));
    try rest(&new, 12, all, again);
    // Before any copy there is only the beginning.
    try testing.expectEqual(@as(usize, 0), d.goBack(0, 11));
    try rest(&new, 0, all, again);

    // A pass that is broken off leaves layers that took the tokens in and
    // others that did not.
    const Soon = struct {
        left: *usize,
        pub fn now(s: @This()) bool {
            if (s.left.* == 0) return true;
            s.left.* -= 1;
            return false;
        }
    };
    try testing.expectEqual(@as(usize, 0), d.goBack(0, 0));
    try Tiny.read(0, new[0..9], 0, true, again);
    try d.mark(0);
    var left: usize = 2;
    try testing.expectError(error.Cancelled, Tiny.readUntil(0, new[9..], 9, true, again, Soon{ .left = &left }));
    try testing.expectEqual(@as(usize, 9), d.goBack(0, 9));
    try rest(&new, 9, all, again);
}

test "copies of states: the newest stay, and those that lie far apart" {
    var m: states.Marks = .{};
    try testing.expect(m.last() == null);
    _ = m.add(100);
    _ = m.add(1000);
    const kept = m.add(1040);
    try testing.expectEqual(kept, m.add(1040));
    // 1000 lies between near neighbours.
    _ = m.add(2000);
    try testing.expectEqualSlices(usize, &.{ 100, 1040, 2000 }, &m.places);
    try testing.expectEqual(kept, m.rooms[1]);
    // Each has a room of its own.
    try testing.expect(m.rooms[0] != m.rooms[1] and m.rooms[1] != m.rooms[2] and m.rooms[0] != m.rooms[2]);
    m.cut(1999);
    try testing.expectEqual(@as(usize, 1040), m.last().?.place);
    m.cut(99);
    try testing.expect(m.last() == null);
}

test "a conversation with states comes back from the disk" {
    try Tiny.open(2);
    defer Tiny.close();
    const d = &Tiny.d;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [200]u8 = undefined;
    const shelf: Shelf = .{ .folder = try std.fmt.bufPrint(&buf, ".sig-cache/tmp/{s}/kept", .{&tmp.sub_path}), .limit = 1 << 30, .io = testing.io, .whole = true };
    try testing.expect(shelf.ready());
    const tokens = someTokens(200, 5);
    const all = Scores.first[0 .. 50 * vocabulary];
    const again = Scores.again[0 .. 50 * vocabulary];
    for ([_]usize{ 0, 100 }, [_]usize{ 100, 50 }) |at, n| try Tiny.read(0, tokens[at..][0..n], at, true, &Scores.first);
    try d.mark(0);
    try Tiny.read(0, tokens[150..], 150, true, all);
    // It is kept as it stood at the copy.
    try shelf.save(d, 0, 77, &tokens);
    try testing.expect(shelf.find(77, tokens[0..149]) == null);
    const found = shelf.find(77, tokens[0..199]).?;
    try testing.expect(found.common == 150 and found.len == 150);
    try shelf.load(d, 1, &found);
    try testing.expectEqual(@as(usize, 150), d.goBack(1, 150));
    try Tiny.read(1, tokens[150..], 150, true, again);
    try near(all, again, 1e-5);
}

// ── The card's kernels ──────────────────────────────────────────────────────

/// All items of a launch.
fn each(comptime kernel: kernels.Kernel, items: usize, a: kernels.Args) void {
    for (0..items) |i| @field(kernels.list, @tagName(kernel))(@intCast(i), a);
}
fn argsOf(p: anytype, n: anytype, f: f32) kernels.Args {
    var a: kernels.Args = .{ .f = .{ f, 1 } };
    inline for (0..p.len) |i| a.p[i] = @intFromPtr(p[i]);
    inline for (0..n.len) |i| a.n[i] = @intCast(n[i]);
    return a;
}

test "the card's kernels for states do what the processor does" {
    // Neither keys nor values fill whole groups of 32.
    const s: states.Shape = .{ .keys = 2, .key = 40, .values = 4, .value = 36, .kernel = 3 };
    const line = comptime kernels.lineOf(s.mixed());
    const wide = comptime kernels.lineOf(s.out());
    const mixed = comptime s.mixed();
    const out = comptime s.out();
    const n = 9;
    const Row = decoder.Row;
    const S = struct {
        var x: [n * mixed]f32 = undefined;
        var summed: [n * mixed]f32 = undefined;
        var given: [n * out]f32 = undefined;
        var filter: [s.kernel * mixed]f32 = undefined;
        var z: [n * out]f32 = undefined;
        var held: [3 * s.size()]f32 align(16) = undefined;
        // What the card has: lines with room at the end.
        var lines: [n * line]f32 align(16) = @splat(0);
        var lines_summed: [n * line]f32 align(16) = undefined;
        var lines_z: [n * wide]f32 align(16) = @splat(0);
        var lines_given: [n * wide]f32 align(16) = @splat(0);
        var bent: [n * wide]f32 align(16) = undefined;
        var held_there: [3 * s.size()]f32 align(16) = undefined;
        var lengths: [n * 2 * s.keys]f32 = undefined;
        var rates: [n * s.values][2]f32 = undefined;
        var gain: [s.value]f32 align(16) = undefined;
    };
    var random = std.Random.DefaultPrng.init(9);
    const r = random.random();
    for ([_][]f32{ &S.x, &S.filter, &S.z }) |some| for (some) |*v| {
        v.* = r.floatNorm(f32);
    };
    for (&S.held) |*v| v.* = 0.1 * r.floatNorm(f32);
    for (&S.gain) |*v| v.* = 1 + 0.1 * r.floatNorm(f32);
    S.held_there = S.held;
    var alpha: [n * s.values]f32 = undefined;
    var beta: [n * s.values]f32 = undefined;
    // From what keeps nothing to what forgets nothing.
    for (&alpha) |*v| v.* = 6 * r.floatNorm(f32);
    for (&beta) |*v| v.* = 2 * r.floatNorm(f32);
    const rate = [_]f32{ -0.5, -1, -4, -15 };
    const step = [_]f32{ -2, -3, 0, -5 };
    for (0..n) |i| {
        @memcpy(S.lines[i * line ..][0..mixed], S.x[i * mixed ..][0..mixed]);
        @memcpy(S.lines_z[i * wide ..][0..out], S.z[i * out ..][0..out]);
    }
    // One token in the last conversation, more in the first than the sum sees.
    const rows = [n]Row{
        .{ .slot = 2, .place = 7 }, .{ .slot = 0, .place = 3 }, .{ .slot = 0, .place = 4 }, .{ .slot = 0, .place = 5 }, .{ .slot = 0, .place = 6 },
        .{ .slot = 0, .place = 7 }, .{ .slot = 1, .place = 90 }, .{ .slot = 1, .place = 91 }, .{ .slot = 1, .place = 92 },
    };
    const eps = 1e-6;
    var runs: [3][4]u32 = undefined;
    var begins: [n]u32 = undefined;
    var count: usize = 0;
    var first: usize = 0;
    while (states.runAt(&rows, first)) |run| : (first += run.count) {
        runs[count] = .{ @intCast(run.first), @intCast(run.count), @intCast(run.slot), 0 };
        count += 1;
        @memset(begins[run.first..][0..run.count], @intCast(run.first));
        const all = S.held[run.slot * s.size() ..][0..s.size()];
        const short: states.Short = .{ .s = s, .x = S.x[run.first * mixed ..], .out = S.summed[run.first * mixed ..], .filter = &S.filter, .held = all[0..s.history()], .count = run.count };
        for (0..states.Short.parts(s)) |part| short.run(part);
        const rule: states.Rule = .{ .s = s, .mixed = S.summed[run.first * mixed ..], .alpha = alpha[run.first * s.values ..], .beta = beta[run.first * s.values ..], .z = S.z[run.first * out ..], .rate = &rate, .step = &step, .gain = &S.gain, .eps = eps, .sums = all[s.history()..], .out = S.given[run.first * out ..], .count = run.count };
        for (0..s.values) |h| rule.run(h);
    }
    try testing.expectEqual(@as(usize, 3), count);

    play.open();
    defer play.close();
    each(.short, n * line, argsOf(.{ &S.lines, &S.filter, &S.held_there, &rows, &begins, &S.lines_summed }, .{ line, mixed, s.kernel, s.size() }, 0));
    each(.recall, count * mixed, argsOf(.{ &S.lines, &S.held_there, &runs }, .{ line, mixed, s.kernel, s.size() }, 0));
    each(.lengths, n * 2 * s.keys, argsOf(.{ &S.lines_summed, &S.lengths }, .{ line, 2 * s.keys, s.key }, states.small));
    each(.rates, n * s.values, argsOf(.{ &alpha, &beta, &rate, &step, &S.rates }, .{s.values}, 0));
    play.run(.rule, &argsOf(.{ &S.lines_summed, &S.held_there, &S.lines_given, &S.lengths, &S.rates, &runs }, .{ 3, s.values, s.value, s.key, s.keys, line, wide, s.size(), s.history() }, 1 / @sqrt(@as(f32, @floatFromInt(s.key)))));
    play.run(.norm, &argsOf(.{ &S.lines_given, &S.gain, &S.lines_given }, .{ s.value, n * s.values, s.values, wide, wide, 0 }, eps));
    each(.gated, n * wide, argsOf(.{ &S.lines_z, &S.lines_given, &S.bent }, .{ 0, 0 }, 0));
    for (0..n) |i| {
        try near(S.summed[i * mixed ..][0..mixed], S.lines_summed[i * line ..][0..mixed], 1e-5);
        try near(S.given[i * out ..][0..out], S.bent[i * wide ..][0..out], 2e-4);
    }
    try near(&S.held, &S.held_there, 1e-5);
}

test "the card's kernels part questions from their gates and shut what heads see" {
    const line = comptime kernels.lineOf(@as(u32, 2 * heads * head));
    const row = comptime kernels.lineOf(@as(u32, heads * head));
    var both: [2 * line]f32 = undefined;
    for (&both, 0..) |*v, i| v.* = @floatFromInt(i);
    var asks: [2 * row]f32 = undefined;
    var gates: [2 * row]f32 = undefined;
    each(.split, 2 * row, argsOf(.{ &both, &asks, &gates }, .{ head, line, row, heads * head }, 0));
    // The second head of the second row, and its gate.
    try testing.expectEqualSlices(f32, both[line + 2 * head ..][0..head], asks[row + head ..][0..head]);
    try testing.expectEqualSlices(f32, both[line + 3 * head ..][0..head], gates[row + head ..][0..head]);
    try testing.expect(asks[heads * head] == 0 and gates[row - 1] == 0);

    const gate = [_]f32{ 0, 2, -3, 50 };
    var whole = [_]f32{ 4, -1, 2, 8 };
    var short: [4]u16 = undefined;
    for (&short, whole) |*to, v| to.* = @intCast(@as(u32, @bitCast(v)) >> 16);
    each(.shut, 4, argsOf(.{ &whole, &gate }, .{@backingInt(kernels.Store.f32)}, 0));
    each(.shut, 4, argsOf(.{ &short, &gate }, .{@backingInt(kernels.Store.bf16)}, 0));
    for (whole, short, gate, [_]f32{ 4, -1, 2, 8 }) |a, b, g, v| {
        const want = v * states.sigmoid(g);
        try testing.expectApproxEqAbs(want, a, 1e-5);
        try testing.expectApproxEqAbs(want, @as(f32, @bitCast(@as(u32, b) << 16)), 0.02);
    }
}
