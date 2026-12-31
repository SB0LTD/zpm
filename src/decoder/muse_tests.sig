//! Muse against its published formulas, worked out number by number with 64
//! bits, on a small model of random numbers whose text goes round its rings
//! more than twice.
const std = @import("std");
const exported = @import("model_export");
const Pool = @import("task_pool").Pool;
const model = @import("model.sig");
const decoder = @import("decoder.sig");
const kept = @import("kept.sig");
const Cards = @import("cards.sig").Cards;

const width = 64;
const inner = 96;
const heads = 4;
const groups = 2;
const head = 32;
const layers = 5;
const window = 6;
const vocabulary = 48;
const places = 304;
const eps: f64 = @as(f32, 1e-5);
const speed_base = 5000.0;
const out_times = 0.5;
const out_most = 1.0;

const Part = enum { attn_norm, attn_q, attn_k, attn_v, attn_gate, attn_output, attn_q_norm, attn_k_norm, post_attention_norm, ffn_norm, ffn_gate, ffn_up, ffn_down, post_ffw_norm };
/// What goes in and what comes out; 0: a row of gains.
fn sizesOf(part: Part) [2]usize {
    return switch (part) {
        .attn_norm, .post_attention_norm, .ffn_norm, .post_ffw_norm => .{ width, 0 },
        .attn_q_norm, .attn_k_norm => .{ head, 0 },
        .attn_q, .attn_gate => .{ width, heads * head },
        .attn_k, .attn_v => .{ width, groups * head },
        .attn_output => .{ heads * head, width },
        .ffn_gate, .ffn_up => .{ width, inner },
        .ffn_down => .{ inner, width },
    };
}
const all_parts = std.enums.values(Part);

const Small = struct {
    var numbers: [300_000]f32 = undefined;
    var used: usize = 0;
    var words: []f32 = undefined;
    var last: []f32 = undefined;
    var norm: []f32 = undefined;
    var parts: [layers][all_parts.len][]f32 = undefined;
    var file: [1 << 21]u8 align(64) = undefined;
    var memory: [48 << 20]u8 align(64) = undefined;
    var m: model.Model = undefined;
    var d: decoder.Decoder = undefined;
    var cards: Cards = .{};
    var pool: Pool = .{};

    // Of the calculation here.
    var x: [places][width]f64 = undefined;
    var q: [places][heads * head]f64 = undefined;
    var k: [places][groups * head]f64 = undefined;
    var v: [places][groups * head]f64 = undefined;
    var scores: [places][vocabulary]f64 = undefined;
    var got: [places * vocabulary]f32 = undefined;

    fn tensor(b: *exported.gguf.Builder, r: std.Random, name: []const u8, in: usize, out: usize) []f32 {
        const all = numbers[used..][0 .. in * @max(1, out)];
        for (all) |*w| w.* = if (out == 0) 0.5 + r.float(f32) else r.floatNorm(f32) * 0.19;
        b.tensor(&.{ .name = name, .dims = .{ in, @max(1, out), 1, 1 }, .n_dims = if (out == 0) 1 else 2, .type = .f32, .offset = 4 * used });
        used += all.len;
        return all;
    }
    /// The file, whose weights stay in `numbers` as well.
    fn make() ![]const u8 {
        var random = std.Random.DefaultPrng.init(11);
        const r = random.random();
        var b: exported.gguf.Builder = .init(&file);
        b.string("general.architecture", "muse-glimmer");
        const own = "muse-glimmer.";
        inline for (.{
            .{ "block_count", layers }, .{ "context_length", 4096 }, .{ "embedding_length", width }, .{ "feed_forward_length", inner }, .{ "attention.head_count", heads }, .{ "attention.head_count_kv", groups },
            .{ "attention.key_length", head }, .{ "attention.value_length", head }, .{ "rope.dimension_count", head }, .{ "attention.sliding_window", window },
        }) |one| b.number(own ++ one[0], u32, one[1]);
        inline for (.{
            .{ "rope.freq_base", 300 }, .{ "rope.freq_base_swa", speed_base }, .{ "attention.layer_norm_rms_epsilon", 1e-5 },
            .{ "logit_scale", out_times }, .{ "final_logit_softcapping", out_most },
        }) |one| b.number(own ++ one[0], f32, one[1]);
        b.array(own ++ "attention.sliding_window_pattern", .boolean, layers);
        for (0..layers) |i| b.value(u8, @intFromBool((i + 1) % 4 != 0));

        used = 0;
        words = tensor(&b, r, "token_embd.weight", width, vocabulary);
        last = tensor(&b, r, "output.weight", width, vocabulary);
        norm = tensor(&b, r, "output_norm.weight", width, 0);
        for (&parts, 0..) |*layer, i| for (layer, all_parts) |*to, part| {
            var name: [64]u8 = undefined;
            const in, const out = sizesOf(part);
            to.* = tensor(&b, r, try std.fmt.bufPrint(&name, "blk.{d}.{s}.weight", .{ i, @tagName(part) }), in, out);
        };
        const begins = (try b.finish()).len;
        const data = std.mem.sliceAsBytes(numbers[0..used]);
        @memcpy(file[begins..][0..data.len], data);
        return file[0 .. begins + data.len];
    }

    // ── The formulas ────────────────────────────────────────────────────

    fn root(row: []const f64, little: f64) f64 {
        var sum: f64 = 0;
        for (row) |a| sum += a * a;
        return @sqrt(sum / @as(f64, @floatFromInt(row.len)) + little);
    }
    fn normed(row: []const f64, gain: []const f32, little: f64, to: []f64) void {
        const by = root(row, little);
        for (to, row, gain) |*o, a, g| o.* = a / by * g;
    }
    fn times(weights: []const f32, row: []const f64, to: []f64) void {
        for (to, 0..) |*o, i| {
            var sum: f64 = 0;
            for (row, weights[i * row.len ..][0..row.len]) |a, w| sum += a * w;
            o.* = sum;
        }
    }
    /// Pairs of neighbours turn, on layers that see a window only.
    fn turn(row: []f64, place: usize) void {
        for (0..head / 2) |i| {
            const angle = @as(f64, @floatFromInt(place)) * std.math.pow(f64, speed_base, -2 * @as(f64, @floatFromInt(i)) / head);
            const a = row[2 * i];
            const b = row[2 * i + 1];
            row[2 * i] = a * @cos(angle) - b * @sin(angle);
            row[2 * i + 1] = a * @sin(angle) + b * @cos(angle);
        }
    }
    fn kind(layer: usize, part: Part) []const f32 {
        return parts[layer][@backingInt(part)];
    }
    /// Scores after each of `tokens`.
    fn formulas(tokens: []const u32) void {
        const n = tokens.len;
        for (tokens, x[0..n]) |t, *row| {
            for (row, words[t * width ..][0..width]) |*to, w| to.* = w;
            const by = root(row, eps);
            for (row) |*a| a.* /= by;
        }
        for (0..layers) |i| {
            const near = (i + 1) % 4 != 0;
            for (0..n) |place| {
                var h: [width]f64 = undefined;
                normed(&x[place], kind(i, .attn_norm), eps, &h);
                times(kind(i, .attn_q), &h, &q[place]);
                times(kind(i, .attn_k), &h, &k[place]);
                times(kind(i, .attn_v), &h, &v[place]);
                for (0..heads) |a| {
                    const one = q[place][a * head ..][0..head];
                    normed(one, kind(i, .attn_q_norm), eps, one);
                    if (near) turn(one, place);
                }
                for (0..groups) |a| {
                    const one = k[place][a * head ..][0..head];
                    normed(one, kind(i, .attn_k_norm), eps, one);
                    if (near) turn(one, place);
                }
                // The engine keeps both in halves.
                for (&k[place], &v[place]) |*a, *b| {
                    a.* = @as(f16, @floatCast(a.*));
                    b.* = @as(f16, @floatCast(b.*));
                }
            }
            for (0..n) |place| {
                var h: [width]f64 = undefined;
                normed(&x[place], kind(i, .attn_norm), eps, &h);
                var mixed: [heads * head]f64 = @splat(0);
                const first = if (near) place + 1 -| window else 0;
                for (0..heads) |a| {
                    const g = a / (heads / groups);
                    var share: [places]f64 = undefined;
                    var most = -std.math.inf(f64);
                    for (first..place + 1) |p| {
                        var sum: f64 = 0;
                        for (q[place][a * head ..][0..head], k[p][g * head ..][0..head]) |b, c| sum += b * c;
                        share[p] = sum / @sqrt(@as(f64, head));
                        most = @max(most, share[p]);
                    }
                    var sum: f64 = 0;
                    for (share[first .. place + 1]) |*s| {
                        s.* = @exp(s.* - most);
                        sum += s.*;
                    }
                    for (first..place + 1) |p| for (mixed[a * head ..][0..head], v[p][g * head ..][0..head]) |*to, b| {
                        to.* += share[p] / sum * b;
                    };
                }
                var gate: [heads * head]f64 = undefined;
                times(kind(i, .attn_gate), &h, &gate);
                for (&mixed, gate) |*to, g| to.* /= 1 + @exp(-g);
                var gave: [width]f64 = undefined;
                times(kind(i, .attn_output), &mixed, &gave);
                normed(&gave, kind(i, .post_attention_norm), 1e-8, &gave);
                for (&x[place], gave) |*to, a| to.* += a;

                normed(&x[place], kind(i, .ffn_norm), eps, &h);
                var bent: [inner]f64 = undefined;
                var up: [inner]f64 = undefined;
                times(kind(i, .ffn_gate), &h, &bent);
                times(kind(i, .ffn_up), &h, &up);
                for (&bent, up) |*b, u| b.* = b.* / (1 + @exp(-b.*)) * u;
                times(kind(i, .ffn_down), &bent, &gave);
                normed(&gave, kind(i, .post_ffw_norm), 1e-8, &gave);
                for (&x[place], gave) |*to, a| to.* += a;
            }
        }
        for (0..n) |place| {
            var h: [width]f64 = undefined;
            normed(&x[place], norm, eps, &h);
            times(last, &h, &scores[place]);
            for (&scores[place]) |*s| s.* = out_most * std.math.tanh(s.* * out_times / out_most);
        }
    }

    // ── The engine ──────────────────────────────────────────────────────

    /// Reads the places from `from` to `end` of a slot, some at once.
    fn read(slot: u32, tokens: []const u32, from: usize, end: usize, step: usize) !void {
        var at = from;
        while (at < end) {
            const n = @min(step, end - at);
            var rows: [8]decoder.Row = undefined;
            for (rows[0..n], at..) |*row, place| row.* = .{ .slot = slot, .place = @intCast(place) };
            try d.read(.{ .tokens = tokens[at..][0..n], .rows = rows[0..n], .prompt = true, .to = got[at * vocabulary ..][0 .. n * vocabulary] }, Never{});
            at += n;
        }
    }
    fn same(row: []const f32, place: usize) !void {
        for (scores[place], row) |want, have| try std.testing.expectApproxEqAbs(want, have, 2e-3);
    }
};
const Never = struct {
    pub fn now(_: Never) bool {
        return false;
    }
};

test "Muse gives what its formulas say, also after its rings went round" {
    const t = std.testing;
    const S = Small;
    const file = try S.make();
    var space: exported.Storage = .init(&S.memory);
    S.m.open(&space, file) catch |err| {
        std.debug.print("{s}\n", .{S.m.why});
        return err;
    };
    S.m.read(320) catch |err| {
        std.debug.print("{s}\n", .{S.m.why});
        return err;
    };
    try S.pool.start(2);
    defer S.pool.stop();
    const plan: decoder.Plan = .{ .context = 320, .slots = 2, .batch = 8, .spare = 8 };
    try t.expectEqual(128, decoder.placesOf(&S.m, plan, 0));
    try t.expectEqual(320, decoder.placesOf(&S.m, plan, 3));
    try t.expectEqual(128, decoder.ringOf(&S.m, plan).?);
    try S.d.open(&S.m, &S.cards, &S.pool, plan, &space);
    // Four layers of 128 places and one of 320, of two slots.
    try t.expectEqual((4 * 128 + 320) * 2 * 2 * 2 * groups * head, S.d.memory.len);

    var random = std.Random.DefaultPrng.init(12);
    var tokens: [places]u32 = undefined;
    for (&tokens) |*x| x.* = random.random().uintLessThan(u32, vocabulary);
    S.formulas(&tokens);
    try S.read(0, &tokens, 0, 300, 8);
    for (0..300) |place| try S.same(S.got[place * vocabulary ..][0..vocabulary], place);
    // Beside another conversation, one token of each at once.
    try S.read(1, &tokens, 0, 40, 5);
    for (0..places - 300) |i| {
        const rows = [_]decoder.Row{ .{ .slot = 0, .place = @intCast(300 + i) }, .{ .slot = 1, .place = @intCast(40 + i) } };
        try S.d.read(.{ .tokens = &.{ tokens[300 + i], tokens[40 + i] }, .rows = &rows }, Never{});
        try S.same(S.d.logits[0..vocabulary], 300 + i);
        try S.same(S.d.logits[vocabulary..][0..vocabulary], 40 + i);
    }

    // It can go back as far as the ring has what is looked at there.
    try t.expectEqual(181, S.d.reusable(0, 181));
    try t.expectEqual(0, S.d.reusable(0, 180));
    try t.expectEqual(3, S.d.reusable(1, 3));
    for (tokens[181..]) |*x| x.* = (x.* + 1) % vocabulary;
    S.formulas(&tokens);
    try S.read(0, &tokens, 181, places, 7);
    for (181..places) |place| try S.same(S.got[place * vocabulary ..][0..vocabulary], place);
    // What was read once still counts, though less of it is used now.
    try t.expectEqual(0, S.d.reusable(0, 180));
    // And one that begins anew does not remember.
    try S.read(0, &tokens, 0, 20, 8);
    try t.expectEqual(1, S.d.reusable(0, 1));
}

test "a ring keeps what is looked at from where a text goes on" {
    const t = std.testing;
    try t.expect(decoder.stillThere(6, 128, 128, 0));
    try t.expect(decoder.stillThere(6, 128, 129, 6));
    try t.expect(!decoder.stillThere(6, 128, 129, 5));
    try t.expect(!decoder.stillThere(6, 128, 300, 0));
    try t.expect(decoder.stillThere(2048, 7168, 10000, 4879));
    try t.expect(!decoder.stillThere(2048, 7168, 10000, 4878));

    const s: kept.Shape = .of(.q8, 32, 1, 10);
    try t.expectEqual(3, s.spot(3));
    try t.expectEqual(3, s.spot(23));
    // Places 18 to 23: two before the end of the ring and four after it.
    const all = s.runs(18, 24);
    const want = [_]kept.Shape.Run{ .{ .at = 8 * 32, .len = 2 * 32 }, .{ .at = 0, .len = 4 * 32 }, .{ .at = 320 + 8 * 2, .len = 2 * 2 }, .{ .at = 320, .len = 4 * 2 } };
    for (want, all) |a, b| try t.expectEqual(a, b);
    const plain = s.runs(0, 7);
    try t.expectEqual(7 * 32, plain[0].len);
    try t.expectEqual(0, plain[1].len);
    try t.expectEqual(320, plain[2].at);
}

test "the card's kernels keep rows in a ring and open a gate" {
    const t = std.testing;
    const kernels = @import("card_kernels.sig");
    try t.expectEqual(9, kernels.wrapped(9, 10));
    try t.expectEqual(0, kernels.wrapped(10, 10));
    try t.expectEqual(4, kernels.wrapped(14, 10));

    const ring = 8;
    var x: [2 * 32]f32 align(16) = undefined;
    for (&x, 0..) |*a, i| a.* = @as(f32, @floatFromInt(i)) / 8 - 3;
    // The last place of the ring and the first.
    var table = [_]u32{ 0, 23, 0, 24 };
    var turned = [_]f32{ 1, 0 };
    var held: [ring * 64]u8 align(16) = @splat(0);
    var others: [ring * 64]u8 align(16) = @splat(0);
    var a: kernels.Args = .{};
    a.p[0..6].* = .{ @intFromPtr(&x), @intFromPtr(&held), @intFromPtr(&turned), @intFromPtr(&x), @intFromPtr(&others), @intFromPtr(&table) };
    a.n[0..8].* = .{ 32, 1, 32, 1, ring, 1, 32, 0 };
    for (0..32) |i| kernels.list.turn(@intCast(i), a);
    try t.expectEqualSlices(u8, &held, &others);
    const Read = struct {
        fn same(shape: kept.Shape, bytes: []align(2) u8, want: []const f32, near: f32) !void {
            const g: kept.Group = .{ .shape = shape, .bytes = bytes };
            for ([_]usize{ 7, 0 }, 0..) |place, row| {
                var out: [32]f32 = @splat(0);
                g.add(place, &out, 1);
                for (want[row * 32 ..][0..32], out) |b, c| try t.expectApproxEqAbs(b, c, near);
            }
            // Nothing anywhere else.
            var out: [32]f32 = @splat(0);
            for (1..7) |place| g.add(place, &out, 1);
            for (out) |c| try t.expectEqual(0, c);
        }
    };
    try Read.same(.of(.f16, 32, 1, ring), &held, &x, 0);

    var halves: [2 * 32]f16 align(16) = undefined;
    for (&halves, x) |*to, b| to.* = @floatCast(b);
    var small: [ring * 34]u8 align(16) = @splat(0);
    a = .{};
    a.p[0..3].* = .{ @intFromPtr(&halves), @intFromPtr(&small), @intFromPtr(&table) };
    a.n[0..6].* = .{ 32, 1, 2, ring, 1, @backingInt(kernels.Kept.q8) };
    for (0..2) |i| kernels.list.keep(@intCast(i), a);
    try Read.same(.of(.q8, 32, 1, ring), &small, &x, 0.03);

    var gates = [_]f32{ 0, 2, -3 };
    var ups = [_]f32{ 4, 1, -2 };
    var out: [3]f32 = undefined;
    a = .{};
    a.p[0..3].* = .{ @intFromPtr(&gates), @intFromPtr(&ups), @intFromPtr(&out) };
    a.n[0..2].* = .{ @backingInt(kernels.Store.f32), 2 };
    for (0..3) |i| kernels.list.gated(@intCast(i), a);
    for ([_]f32{ 2, 1 / (1 + @exp(@as(f32, -2))), -2 / (1 + @exp(@as(f32, 3))) }, out) |want, got| try t.expectApproxEqAbs(want, got, 1e-6);
}
