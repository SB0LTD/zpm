//! A DFlash-2 drafter against its published formulas, worked out number by
//! number with 64 bits, on a small one of random numbers: for one answer and
//! for several at once, after its ring went round, after guesses that were
//! wrong and after a conversation became another's.
const std = @import("std");
const exported = @import("model_export");
const Pool = @import("task_pool").Pool;
const model = @import("model.sig");
const decoder = @import("decoder.sig");
const dflash = @import("dflash.sig");
const Cards = @import("cards.sig").Cards;

const width = 64;
const inner = 96;
const heads = 4;
const groups = 2;
const head = 32;
const layers = 2;
const block = 4;
const window = 6;
const reach = 2;
const cluster = 16;
const clusters = width / cluster;
const rank = 8;
const tops = 5;
const vocabulary = 48;
const blank = 47;
const taps = [_]u32{ 0, 2 };
const places = 300;
const slots = 3;
const eps: f64 = @as(f32, 1e-5);
const speed_base = 5000.0;

const Part = enum { attn_norm, attn_q, attn_k, attn_v, attn_output, attn_q_norm, attn_k_norm, ffn_norm, ffn_gate, ffn_up, ffn_down, attn_conv_proj, ffn_conv_proj, attn_conv_base, ffn_conv_base };
/// What goes in and what comes out; 0: a row of gains.
fn sizesOf(part: Part) [2]usize {
    return switch (part) {
        .attn_norm, .ffn_norm => .{ width, 0 },
        .attn_q_norm, .attn_k_norm => .{ head, 0 },
        .attn_q => .{ width, heads * head },
        .attn_k, .attn_v => .{ width, groups * head },
        .attn_output => .{ heads * head, width },
        .ffn_gate, .ffn_up => .{ width, inner },
        .ffn_down => .{ inner, width },
        .attn_conv_proj, .ffn_conv_proj => .{ width, 2 * reach * clusters },
        .attn_conv_base, .ffn_conv_base => .{ width, 2 * reach },
    };
}
const all_parts = std.enums.values(Part);

const Small = struct {
    var numbers: [150_000]f32 = undefined;
    var used: usize = 0;
    var join: []f32 = undefined;
    var join_norm: []f32 = undefined;
    var norm: []f32 = undefined;
    var hidden: []f32 = undefined;
    var before: []f32 = undefined;
    var after: []f32 = undefined;
    var parts: [layers][all_parts.len][]f32 = undefined;
    var file: [1 << 20]u8 align(64) = undefined;
    var memory: [8 << 20]u8 align(64) = undefined;
    var pool: Pool = .{};
    /// Of the large model only its words and last matrix are looked at.
    var words: [vocabulary * width]f32 = undefined;
    var last: [vocabulary * width]f32 = undefined;
    var target_layers: [4]model.Layer = undefined;
    var m: model.Model = undefined;
    var d: decoder.Decoder = undefined;
    var cards: Cards = .{};
    var x: dflash.Drafter = .{};

    /// What went into the tapped layers, for two conversations.
    var given: [2][places][taps.len * width]f32 = undefined;

    fn tensor(b: *exported.gguf.Builder, r: std.Random, name: []const u8, in: usize, out: usize, spread: f32) []f32 {
        const all = numbers[used..][0 .. in * @max(1, out)];
        for (all) |*w| w.* = if (out == 0) 0.5 + r.float(f32) else r.floatNorm(f32) * spread;
        const deep = std.mem.endsWith(u8, name, "_base");
        b.tensor(&.{ .name = name, .dims = if (deep) .{ in, reach, 2, 1 } else .{ in, @max(1, out), 1, 1 }, .n_dims = if (out == 0) 1 else if (deep) 3 else 2, .type = .f32, .offset = 4 * used });
        used += all.len;
        return all;
    }
    fn make() ![]const u8 {
        var random = std.Random.DefaultPrng.init(21);
        const r = random.random();
        var b: exported.gguf.Builder = .init(&file);
        b.string("general.architecture", "dflash");
        inline for (.{
            .{ "block_count", layers },             .{ "context_length", 4096 },      .{ "embedding_length", width }, .{ "feed_forward_length", inner },
            .{ "attention.head_count", heads },     .{ "attention.head_count_kv", groups }, .{ "attention.key_length", head }, .{ "block_size", block },
            .{ "attention.sliding_window", window }, .{ "conv_kernel_size", reach }, .{ "conv_group_size", cluster }, .{ "selector_rank", rank },
            .{ "selector_top_k", tops },
        }) |one| b.number("dflash." ++ one[0], u32, one[1]);
        b.number("dflash.rope.freq_base", f32, speed_base);
        b.number("dflash.attention.layer_norm_rms_epsilon", f32, 1e-5);
        b.numbers("dflash.target_layers", u32, &taps);
        b.number("tokenizer.ggml.mask_token_id", u32, blank);
        used = 0;
        join = tensor(&b, r, "fc.weight", taps.len * width, width, 0.09);
        join_norm = tensor(&b, r, "enc.output_norm.weight", width, 0, 1);
        norm = tensor(&b, r, "output_norm.weight", width, 0, 1);
        hidden = tensor(&b, r, "selector_hidden.weight", width, rank, 0.12);
        before = tensor(&b, r, "selector_predecessor.weight", rank, vocabulary, 0.8);
        after = tensor(&b, r, "selector_successor.weight", rank, vocabulary, 0.8);
        for (&parts, 0..) |*layer, i| for (layer, all_parts) |*to, part| {
            var name: [64]u8 = undefined;
            const in, const out = sizesOf(part);
            const ending = if (part == .attn_conv_base or part == .ffn_conv_base) "" else ".weight";
            const spread: f32 = switch (part) {
                .attn_conv_base, .ffn_conv_base => 0.6,
                .attn_conv_proj, .ffn_conv_proj => 0.03,
                else => 0.13,
            };
            to.* = tensor(&b, r, try std.fmt.bufPrint(&name, "blk.{d}.{s}{s}", .{ i, @tagName(part), ending }), in, out, spread);
        };
        const begins = (try b.finish()).len;
        const data = std.mem.sliceAsBytes(numbers[0..used]);
        @memcpy(file[begins..][0..data.len], data);
        for (&words, &last) |*a, *c| {
            a.* = r.floatNorm(f32);
            c.* = r.floatNorm(f32) * 0.3;
        }
        for (&given) |*all| for (all) |*row| for (row) |*a| {
            a.* = r.floatNorm(f32);
        };
        m.width = width;
        m.vocabulary = vocabulary;
        m.layers = &target_layers;
        m.words = .{ .type = .f32, .bytes = std.mem.sliceAsBytes(&words), .out = vocabulary, .in = width };
        m.out = .{ .type = .f32, .bytes = std.mem.sliceAsBytes(&last), .out = vocabulary, .in = width };
        d.m = &m;
        d.card = &cards;
        return file[0 .. begins + data.len];
    }

    // ── The formulas ────────────────────────────────────────────────────

    fn kind(layer: usize, part: Part) []const f32 {
        return parts[layer][@backingInt(part)];
    }
    fn normed(row: []const f64, gain: []const f32, to: []f64) void {
        var sum: f64 = 0;
        for (row) |a| sum += a * a;
        const by = @sqrt(sum / @as(f64, @floatFromInt(row.len)) + eps);
        for (to, row, gain) |*o, a, g| o.* = a / by * g;
    }
    fn times(weights: []const f32, row: []const f64, to: []f64) void {
        for (to, 0..) |*o, i| {
            var sum: f64 = 0;
            for (row, weights[i * row.len ..][0..row.len]) |a, w| sum += a * w;
            o.* = sum;
        }
    }
    /// The first half of a head turns with the second.
    fn turn(row: []f64, place: usize) void {
        for (0..head / 2) |i| {
            const angle = @as(f64, @floatFromInt(place)) * std.math.pow(f64, speed_base, -2 * @as(f64, @floatFromInt(i)) / head);
            const a = row[i];
            const b = row[head / 2 + i];
            row[i] = a * @cos(angle) - b * @sin(angle);
            row[head / 2 + i] = a * @sin(angle) + b * @cos(angle);
        }
    }
    const Kept = struct { k: [groups * head]f64, v: [groups * head]f64 };
    /// Of a row that is normed already, in halves as the engine keeps them.
    fn keep(layer: usize, row: []const f64, place: usize) Kept {
        var o: Kept = undefined;
        times(kind(layer, .attn_k), row, &o.k);
        times(kind(layer, .attn_v), row, &o.v);
        for (0..groups) |g| {
            const one = o.k[g * head ..][0..head];
            normed(one, kind(layer, .attn_k_norm), one);
            turn(one, place);
        }
        for (&o.k, &o.v) |*a, *b| {
            a.* = @as(f16, @floatCast(a.*));
            b.* = @as(f16, @floatCast(b.*));
        }
        return o;
    }
    fn convolve(base: []const f32, change: *const [block][2 * reach * clusters]f64, side: usize, z: *const [block][width]f64) [block][width]f64 {
        var out: [block][width]f64 = @splat(@splat(0));
        for (0..block) |t| for (0..reach) |tap| if (t >= tap) for (0..width) |i| {
            out[t][i] += (base[(side * reach + tap) * width + i] + change[t][(side * reach + tap) * clusters + i / cluster]) * z[t - tap][i];
        };
        return out;
    }
    const Said = struct { tokens: [block - 1]u32, shares: [block - 1]f64 };
    /// What follows `tokens`, all but the last of which the large model has
    /// read as `all` says, the ones before `lost` without being kept.
    fn formulas(all: []const [taps.len * width]f32, tokens: []const u32, lost: usize) Said {
        const known = tokens.len - 1;
        var row: [block][width]f64 = undefined;
        for (&row, 0..) |*to, t| for (to, words[(if (t == 0) tokens[known] else blank) * width ..][0..width]) |*a, w| {
            a.* = w;
        };
        for (0..layers) |l| {
            var h: [block][width]f64 = undefined;
            var change: [block][2 * reach * clusters]f64 = undefined;
            for (&row, &h, &change) |*from, *to, *c| {
                normed(from, kind(l, .attn_norm), to);
                times(kind(l, .attn_conv_proj), to, c);
            }
            h = convolve(kind(l, .attn_conv_base), &change, 0, &h);
            var its: [window + block]Kept = undefined;
            const first = @max(lost, (known + 1) -| window);
            for (first..known) |place| {
                var joined: [taps.len * width]f64 = undefined;
                for (&joined, all[place]) |*a, b| a.* = b;
                var g: [width]f64 = undefined;
                times(join, &joined, &g);
                normed(&g, join_norm, &g);
                its[place - first] = keep(l, &g, place);
            }
            for (0..block) |t| its[known + t - first] = keep(l, &h[t], known + t);
            var gave: [block][width]f64 = undefined;
            for (0..block) |t| {
                var q: [heads * head]f64 = undefined;
                times(kind(l, .attn_q), &h[t], &q);
                var mixed: [heads * head]f64 = @splat(0);
                for (0..heads) |one| {
                    const its_q = q[one * head ..][0..head];
                    normed(its_q, kind(l, .attn_q_norm), its_q);
                    turn(its_q, known + t);
                    const g = one / (heads / groups);
                    var share: [window + block]f64 = @splat(0);
                    var sum: f64 = 0;
                    for (@max(first, (known + t + 1) -| window)..known + block) |place| {
                        var score: f64 = 0;
                        for (its_q, its[place - first].k[g * head ..][0..head]) |a, b| score += a * b;
                        share[place - first] = @exp(score / @sqrt(@as(f64, head)));
                        sum += share[place - first];
                    }
                    for (share[0 .. known + block - first], its[0 .. known + block - first]) |s, *o| for (mixed[one * head ..][0..head], o.v[g * head ..][0..head]) |*to, b| {
                        to.* += s / sum * b;
                    };
                }
                times(kind(l, .attn_output), &mixed, &gave[t]);
            }
            gave = convolve(kind(l, .attn_conv_base), &change, 1, &gave);
            for (&row, &gave, &h, &change) |*to, *more, *f, *c| {
                for (to, more) |*a, b| a.* += b;
                normed(to, kind(l, .ffn_norm), f);
                times(kind(l, .ffn_conv_proj), f, c);
            }
            h = convolve(kind(l, .ffn_conv_base), &change, 0, &h);
            for (&h, &gave) |*f, *to| {
                var bent: [inner]f64 = undefined;
                var up: [inner]f64 = undefined;
                times(kind(l, .ffn_gate), f, &bent);
                times(kind(l, .ffn_up), f, &up);
                for (&bent, up) |*b, u| b.* = b.* / (1 + @exp(-b.*)) * u;
                times(kind(l, .ffn_down), &bent, to);
            }
            gave = convolve(kind(l, .ffn_conv_base), &change, 1, &gave);
            for (&row, &gave) |*to, *more| for (to, more) |*a, b| {
                a.* += b;
            };
        }
        var said: Said = undefined;
        var token = tokens[known];
        for (&said.tokens, &said.shares, row[1..]) |*to, *share, *from| {
            var e: [width]f64 = undefined;
            normed(from, norm, &e);
            var scores: [vocabulary]f64 = undefined;
            times(&last, &e, &scores);
            var code: [rank]f64 = undefined;
            times(hidden, &e, &code);
            var best: f64 = -std.math.inf(f64);
            var next: u32 = 0;
            var chosen: [tops]f64 = undefined;
            for (&chosen) |*c| {
                const s = std.mem.findMax(f64, &scores);
                c.* = scores[s];
                scores[s] = -std.math.inf(f64);
                for (before[token * rank ..][0..rank], code, after[s * rank ..][0..rank]) |a, b, g| c.* += a * b * g;
                if (c.* > best) {
                    best = c.*;
                    next = @intCast(s);
                }
            }
            var sum: f64 = 0;
            for (chosen) |c| sum += @exp(c - best);
            to.* = next;
            share.* = 1 / sum;
            token = next;
        }
        return said;
    }

    // ── The engine ──────────────────────────────────────────────────────

    /// The large model reads these places of a conversation, some at once.
    fn read(slot: u32, all: []const [taps.len * width]f32, from: usize, end: usize, step: usize) !void {
        var at = from;
        while (at < end) {
            const n = @min(step, end - at);
            var rows: [8]decoder.Row = undefined;
            for (rows[0..n], at..) |*row, place| {
                row.* = .{ .slot = slot, .place = @intCast(place) };
                for (0..taps.len) |tap| x.take(tap, place - at, all[place][tap * width ..][0..width]);
            }
            try x.feed(rows[0..n]);
            at += n;
        }
    }
    fn same(want: Said, one: *const dflash.Wanted) !void {
        const t = std.testing;
        try t.expectEqual(one.out.len, one.found);
        try t.expectEqualSlices(u32, want.tokens[0..one.found], one.out);
        for (want.shares[0..one.found], one.shares) |a, b| try t.expectApproxEqAbs(a, b, 2e-3);
    }
};

test "a drafter says what its formulas say, for one answer and for several at once" {
    const t = std.testing;
    const S = Small;
    const x = &S.x;
    const file = try S.make();
    var space: exported.Storage = .init(&S.memory);
    try t.expect(dflash.Drafter.isOne(file, &space));
    x.open(file, &S.m, slots, &space) catch |err| {
        std.debug.print("{s}\n", .{x.problem()});
        return err;
    };
    try S.pool.start(2);
    defer S.pool.stop();
    try x.settle(&S.d, &S.cards, &S.pool, 8, true, true);
    defer x.close();
    try t.expect(!x.on_card and x.places == 128 and x.longest() == 3);

    var random = std.Random.DefaultPrng.init(22);
    var tokens: [2][places]u32 = undefined;
    for (&tokens) |*all| for (all) |*one| {
        one.* = random.random().uintLessThan(u32, vocabulary);
    };
    var out: [3][block - 1]u32 = undefined;
    var shares: [3][block - 1]f32 = undefined;
    var wanted: [3]dflash.Wanted = undefined;
    const ask = struct {
        fn one(to: *dflash.Wanted, i: usize, slot: usize, all: []const u32, count: usize, o: *[3][block - 1]u32, s: *[3][block - 1]f32) void {
            to.* = .{ .slot = slot, .tokens = all, .out = o[i][0..count], .shares = s[i][0..count] };
        }
    }.one;

    // Nothing was read: nothing is guessed.
    ask(&wanted[0], 0, 0, tokens[0][0..3], 3, &out, &shares);
    x.guess(wanted[0..1]);
    try t.expectEqual(0, wanted[0].found);

    // Fewer places than the window, then more, then round the ring.
    var read: usize = 0;
    for ([_]usize{ 1, 3, 40, 127, 131, 290 }) |known| {
        try S.read(0, &S.given[0], read, known, 7);
        read = known;
        ask(&wanted[0], 0, 0, tokens[0][0 .. known + 1], 3, &out, &shares);
        x.guess(wanted[0..1]);
        try S.same(S.formulas(&S.given[0], tokens[0][0 .. known + 1], 0), &wanted[0]);
    }
    // Several, each with its own place and count; one of them is not known.
    try S.read(2, &S.given[1], 0, 21, 8);
    ask(&wanted[0], 0, 2, tokens[1][0..22], 2, &out, &shares);
    ask(&wanted[1], 1, 1, tokens[1][0..9], 3, &out, &shares);
    ask(&wanted[2], 2, 0, tokens[0][0..291], 3, &out, &shares);
    x.guess(&wanted);
    try S.same(S.formulas(&S.given[1], tokens[1][0..22], 0), &wanted[0]);
    try t.expectEqual(0, wanted[1].found);
    try S.same(S.formulas(&S.given[0], tokens[0][0..291], 0), &wanted[2]);

    // The model read two guesses, and the first was wrong.
    try S.read(0, &S.given[0], 290, 293, 3);
    ask(&wanted[0], 0, 0, tokens[0][0..292], 3, &out, &shares);
    x.guess(wanted[0..1]);
    try S.same(S.formulas(&S.given[0], tokens[0][0..292], 0), &wanted[0]);

    // A conversation goes on from the beginning of another's.
    try x.copy(2, 1, 12);
    try S.read(1, &S.given[1], 12, 15, 1);
    ask(&wanted[0], 0, 1, tokens[1][0..16], 3, &out, &shares);
    x.guess(wanted[0..1]);
    try S.same(S.formulas(&S.given[1], tokens[1][0..16], 0), &wanted[0]);
    // And from a place whose beginning was read elsewhere: only what follows
    // is known.
    try S.read(1, &S.given[1], 30, 33, 3);
    ask(&wanted[0], 0, 1, tokens[1][0..34], 3, &out, &shares);
    x.guess(wanted[0..1]);
    try S.same(S.formulas(&S.given[1], tokens[1][0..34], 30), &wanted[0]);
}
test "a drafter for another model is refused, and says why" {
    const t = std.testing;
    const S = Small;
    const file = try S.make();
    var space: exported.Storage = .init(&S.memory);
    var other = S.m;
    other.width = 128;
    var x: dflash.Drafter = .{};
    try t.expectError(error.Unsupported, x.open(file, &other, 1, &space));
    try t.expect(std.mem.find(u8, x.problem(), "128") != null);
    other = S.m;
    other.layers = S.target_layers[0..2];
    try t.expectError(error.Unsupported, x.open(file, &other, 1, &space));
    try t.expect(!dflash.Drafter.isOne("GGUF", &space));
}
