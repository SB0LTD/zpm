//! A tiny made-up model of the family of Qwen4 (streams.sig): the processor
//! against sums written down from the formulas, also where a query does not
//! see all places; going back; the disk; and the card's kernels against the
//! processor.
const std = @import("std");
const exported = @import("model_export");
const quantized = @import("quantized_linear");
const Pool = @import("task_pool").Pool;
const model = @import("model.sig");
const decoder = @import("decoder.sig");
const states = @import("states.sig");
const streams = @import("streams.sig");
const kept = @import("kept.sig");
const card = @import("card.sig");
const kernels = @import("card_kernels.sig");
const play = @import("card_play.sig");
const Cards = @import("cards.sig").Cards;
const Shelf = @import("shelf.sig").Shelf;
const Never = @import("engine.sig").Never;
const testing = std.testing;

const width = 16;
const lanes = 4;
const across = lanes * width;
const rank = 8;
const heads = 2;
const head = 8;
const experts = 4;
const used = 2;
const inner = 16;
const vocabulary = 12;
const shape: states.Shape = .{ .keys = 2, .key = 8, .values = 4, .value = 4, .kernel = 4 };
/// A query sees the best four pools of four places.
const index: streams.Index = .{ .heads = 2, .size = 8, .pool = 4, .top = 4 };
const tables = 4;
const gram = 8;
const sizes = [tables]u64{ 11, 13, 7, 17 };
const firsts = [tables]u64{ 0, 11, 24, 31 };
const factors = [3]u64{ 23703573157769, 20109073645365, 8052911324071 };
const eos = 3;
const places = 256;
/// Of the four layers this one looks back, and this one into the table.
const looking = 2;
const reading = 1;

const Tiny = struct {
    var file: [1 << 19]u8 align(64) = undefined;
    var data: [1 << 18]u8 align(64) = undefined;
    var header: [1 << 15]u8 = undefined;
    var names: [1 << 13]u8 = undefined;
    var work: [1 << 20]u8 align(64) = undefined;
    var rooms: [16 << 20]u8 align(64) = undefined;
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

        /// Numbers around `middle`, `lines` rows of `cols`.
        fn add(k: *Make, comptime format: []const u8, args: anytype, cols: usize, lines: usize, middle: f32, wide: f32) !void {
            k.b.tensor(&.{ .name = try k.names.print(format, args), .n_dims = if (lines == 1) 1 else 2, .dims = .{ cols, lines, 1, 1 }, .type = .f32, .offset = k.at });
            for (0..cols * lines) |i| {
                const x = middle + wide * k.random.random().floatNorm(f32);
                std.mem.writeInt(u32, data[k.at + 4 * i ..][0..4], @bitCast(x), .little);
            }
            k.at = std.mem.alignForward(usize, k.at + 4 * cols * lines, k.b.alignment);
        }
    };
    /// Four layers, and a fifth that only guesses further tokens.
    fn open(slots: usize) !void {
        @memset(&data, 0);
        var k: Make = .{ .b = .init(&header), .names = .init(&names), .random = .init(11) };
        const b = &k.b;
        b.string("general.architecture", "qwen4exp");
        b.number("qwen4exp.embedding_length", u32, width);
        b.number("qwen4exp.block_count", u32, 5);
        b.number("qwen4exp.context_length", u32, 1024);
        b.number("qwen4exp.attention.head_count", u32, heads);
        b.number("qwen4exp.attention.head_count_kv", u32, 1);
        b.number("qwen4exp.attention.key_length", u32, head);
        b.number("qwen4exp.attention.value_length", u32, head);
        b.number("qwen4exp.attention.layer_norm_rms_epsilon", f32, 1e-6);
        b.number("qwen4exp.rope.dimension_count", u32, 4);
        b.number("qwen4exp.rope.freq_base", f32, 10000);
        b.numbers("qwen4exp.rope.dimension_sections", i32, &.{ 1, 1, 0, 0 });
        b.number("qwen4exp.expert_count", u32, experts);
        b.number("qwen4exp.expert_used_count", u32, used);
        b.number("qwen4exp.expert_feed_forward_length", u32, inner);
        b.number("qwen4exp.expert_shared_feed_forward_length", u32, inner);
        b.number("qwen4exp.ssm.conv_kernel", u32, shape.kernel);
        b.number("qwen4exp.ssm.state_size", u32, shape.key);
        b.number("qwen4exp.ssm.group_count", u32, shape.keys);
        b.number("qwen4exp.ssm.time_step_rank", u32, shape.values);
        b.number("qwen4exp.ssm.inner_size", u32, comptime shape.out());
        b.number("qwen4exp.hyper_connection.count", u32, lanes);
        b.number("qwen4exp.hyper_connection.low_rank", u32, rank);
        b.number("qwen4exp.attention.indexer.head_count", u32, index.heads);
        b.number("qwen4exp.attention.indexer.key_length", u32, index.size);
        b.number("qwen4exp.attention.indexer.top_k", u32, index.top * index.pool);
        b.numbers("qwen4exp.attention.compress_ratios", u32, &.{ 0, 0, index.pool, 0, index.pool });
        b.numbers("qwen4exp.ple.layers", u32, &.{reading});
        b.number("qwen4exp.ple.ngram_size", u32, 3);
        b.number("qwen4exp.ple.heads_per_ngram", u32, tables / 2);
        b.number("qwen4exp.ple.conv_kernel", u32, 4);
        b.number("qwen4exp.ple.eos_token_id", u32, eos);
        b.number("qwen4exp.embedding_length_per_layer_input", u32, gram);
        b.numbers("qwen4exp.ple.layer_multipliers", u64, &factors);
        b.numbers("qwen4exp.ple.head_offsets", u64, &firsts);
        b.numbers("qwen4exp.ple.head_vocab_sizes", u64, &sizes);
        try k.add("token_embd.weight", .{}, width, vocabulary, 0, 1);
        try k.add("per_layer_token_embd.weight", .{}, gram, 48, 0, 1);
        try k.add("output_hc_norm.weight", .{}, across, 1, 1, 0.1);
        try k.add("output_hc_down.weight", .{}, across, rank, 0, 0.25);
        try k.add("output_hc_up.weight", .{}, rank, across, 0, 0.7);
        try k.add("output.weight", .{}, width, vocabulary, 0, 0.5);
        for (0..4) |i| {
            inline for (.{ "attn", "ffn" }) |part| {
                try k.add("blk.{d}.hc_" ++ part ++ "_norm.weight", .{i}, across, 1, 1, 0.1);
                try k.add("blk.{d}.hc_" ++ part ++ "_down_inject.weight", .{i}, across, rank + lanes, 0, 0.25);
                try k.add("blk.{d}.hc_" ++ part ++ "_up.weight", .{i}, rank, across, 0, 0.7);
            }
            try k.add("blk.{d}.ffn_gate_inp.weight", .{i}, width, experts, 0, 0.5);
            try k.add("blk.{d}.ffn_gate_inp_shexp.weight", .{i}, width, 1, 0, 0.5);
            try k.add("blk.{d}.ffn_gate_exps.weight", .{i}, width, experts * inner, 0, 0.4);
            try k.add("blk.{d}.ffn_up_exps.weight", .{i}, width, experts * inner, 0, 0.4);
            try k.add("blk.{d}.ffn_down_exps.weight", .{i}, inner, experts * width, 0, 0.3);
            try k.add("blk.{d}.ffn_gate_shexp.weight", .{i}, width, inner, 0, 0.4);
            try k.add("blk.{d}.ffn_up_shexp.weight", .{i}, width, inner, 0, 0.4);
            try k.add("blk.{d}.ffn_down_shexp.weight", .{i}, inner, width, 0, 0.3);
            if (i == reading) {
                try k.add("blk.{d}.ple_key.weight", .{i}, tables * gram, across, 0, 0.25);
                try k.add("blk.{d}.ple_value.weight", .{i}, tables * gram, width, 0, 0.25);
                try k.add("blk.{d}.ple_norm_key.weight", .{i}, across, 1, 1, 0.1);
                try k.add("blk.{d}.ple_norm_query.weight", .{i}, across, 1, 1, 0.1);
                try k.add("blk.{d}.ple_norm_conv.weight", .{i}, across, 1, 1, 0.1);
                try k.add("blk.{d}.ple_conv1d.weight", .{i}, 4, across, 0, 0.5);
            }
            if (i == looking) {
                try k.add("blk.{d}.attn_q.weight", .{i}, width, 2 * heads * head, 0, 0.5);
                try k.add("blk.{d}.attn_k.weight", .{i}, width, head, 0, 0.5);
                try k.add("blk.{d}.attn_v.weight", .{i}, width, head, 0, 0.5);
                try k.add("blk.{d}.attn_output.weight", .{i}, heads * head, width, 0, 0.5);
                try k.add("blk.{d}.attn_q_norm.weight", .{i}, head, 1, 1, 0.1);
                try k.add("blk.{d}.attn_k_norm.weight", .{i}, head, 1, 1, 0.1);
                try k.add("blk.{d}.indexer.q_proj.weight", .{i}, width, index.heads * index.size, 0, 0.5);
                try k.add("blk.{d}.indexer.k_proj.weight", .{i}, width, index.size, 0, 0.5);
                try k.add("blk.{d}.indexer.q_norm.weight", .{i}, index.size, 1, 1, 0.1);
                try k.add("blk.{d}.indexer.k_norm.weight", .{i}, index.size, 1, 1, 0.1);
                continue;
            }
            try k.add("blk.{d}.attn_qkv_gate.weight", .{i}, width, comptime shape.mixed() + shape.out(), 0, 0.5);
            try k.add("blk.{d}.ssm_beta_alpha.weight", .{i}, width, 2 * shape.values, 0, 0.5);
            try k.add("blk.{d}.ssm_conv1d.weight", .{i}, shape.kernel, comptime shape.mixed(), 0, 0.6);
            try k.add("blk.{d}.ssm_a", .{i}, shape.values, 1, -4, 1);
            try k.add("blk.{d}.ssm_dt.bias", .{i}, shape.values, 1, -3, 0.5);
            try k.add("blk.{d}.ssm_norm.weight", .{i}, shape.value, 1, 1, 0.1);
            try k.add("blk.{d}.ssm_out.weight", .{i}, comptime shape.out(), width, 0, 0.5);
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
        const bytes = decoder.Decoder.bytesFor(&m, &cards, plan, pool.helpers + 1);
        try testing.expect(bytes <= rooms.len);
        // No more than it said.
        more = .init(rooms[0..bytes]);
        try d.open(&m, &cards, &pool, plan, &more);
    }
    fn close() void {
        pool.stop();
    }
    /// The scores after each of these tokens, which go on at `place`.
    fn read(slot: u32, tokens: []const u32, place: usize, prompt: bool, to: []f32) !void {
        var rows: [places]decoder.Row = undefined;
        for (rows[0..tokens.len], place..) |*row, p| row.* = .{ .slot = slot, .place = @intCast(p) };
        try d.read(.{ .tokens = tokens, .rows = rows[0..tokens.len], .prompt = prompt, .to = to }, Never{});
    }
};

// ── The formulas ────────────────────────────────────────────────────────────

/// One text through the model, token by token, in f64. Keys and values are
/// kept in halves, as the decoder keeps them.
const Plain = struct {
    /// Of the short sums, with empty tokens before the first.
    var history: [4][places + 4][shape.mixed()]f64 = undefined;
    var s: [4][shape.values][shape.key][shape.value]f64 = undefined;
    var keys: [places][head]f64 = undefined;
    var values: [places][head]f64 = undefined;
    var index_keys: [places][index.size]f64 = undefined;
    var lines: [places + 9][across]f64 = undefined;
    /// How often a query saw less than all.
    var few: usize = 0;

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
    /// The first four numbers, halves together.
    fn turn(x: []f64, place: usize) void {
        for (0..2) |p| {
            const a = @as(f64, @floatFromInt(place)) * std.math.pow(f64, 10000, -@as(f64, @floatFromInt(2 * p)) / 4);
            const one = x[p];
            const two = x[p + 2];
            x[p] = one * @cos(a) - two * @sin(a);
            x[p + 2] = one * @sin(a) + two * @cos(a);
        }
    }
    const Streams = [lanes][width]f64;
    fn mix(x: *const Streams, gain: []const f32, down: *const model.Matrix, up: *const model.Matrix, eps: f64, out: []f64, shares: ?*[lanes]f64) void {
        var n: [across]f64 = undefined;
        for (x, 0..) |*row, i| norm(row, gain[i * width ..][0..width], eps, n[i * width ..][0..width]);
        var low: [rank + lanes]f64 = undefined;
        times(down, &n, low[0..down.out]);
        if (shares) |to| for (to, low[rank..]) |*v, l| {
            v.* = 2 * sigmoid(l / lanes);
        };
        for (low[0..rank]) |*v| v.* = v.* / lanes * sigmoid(v.* / lanes);
        var gate: [across]f64 = undefined;
        times(up, low[0..rank], &gate);
        for (out, 0..) |*o, c| {
            o.* = 0;
            for (0..lanes) |i| o.* += n[i * width + c] * sigmoid(gate[i * width + c]) / lanes;
        }
    }
    fn spread(x: *Streams, y: []const f64, shares: *const [lanes]f64) void {
        for (x, shares) |*row, by| for (row, y) |*v, more| {
            v.* += by * more;
        };
    }
    fn run(m: *const model.Model, tokens: []const u32, out: []f64) void {
        history = @splat(@splat(@splat(0)));
        s = @splat(@splat(@splat(@splat(0))));
        lines = @splat(@splat(0));
        few = 0;
        for (tokens, 0..) |token, t| {
            var x: Streams = undefined;
            for (&x) |*row| for (row, 0..) |*v, c| {
                v.* = @as(f32, @bitCast(std.mem.readInt(u32, m.words.row(token)[4 * c ..][0..4], .little)));
            };
            for (m.layers, 0..) |*l, i| {
                var n: [width]f64 = undefined;
                var y: [width]f64 = undefined;
                var shares: [lanes]f64 = undefined;
                if (i == reading) table(m, l, tokens, t, &x);
                mix(&x, l.look_norm, &l.look_down, &l.look_up, m.eps, &n, &shares);
                if (i == looking) attend(l, m.eps, t, &n, &y) else carry(l, i, m.eps, t, &n, &y);
                spread(&x, &y, &shares);
                mix(&x, l.work_norm, &l.work_down, &l.work_up, m.eps, &n, &shares);
                work(l, &n, &y);
                spread(&x, &y, &shares);
            }
            var n: [width]f64 = undefined;
            mix(&x, m.norm, &m.end_down, &m.end_up, m.eps, &n, null);
            times(&m.out, &n, out[t * vocabulary ..][0..vocabulary]);
        }
    }
    fn table(m: *const model.Model, l: *const model.Layer, tokens: []const u32, t: usize, x: *Streams) void {
        const last = if (t > 0) tokens[t - 1] else eos;
        const older = if (last == eos or t < 2) eos else tokens[t - 2];
        const two = (@as(u64, tokens[t]) *% factors[0]) ^ (@as(u64, last) *% factors[1]);
        const three = two ^ (@as(u64, older) *% factors[2]);
        var from: [tables * gram]f64 = undefined;
        for (0..tables) |i| {
            const row = firsts[i] + (if (i < tables / 2) two else three) % sizes[i];
            for (from[i * gram ..][0..gram], 0..) |*v, c| v.* = @as(f32, @bitCast(std.mem.readInt(u32, m.gram_table.row(@intCast(row))[4 * c ..][0..4], .little)));
        }
        var key: [across]f64 = undefined;
        var value: [width]f64 = undefined;
        times(&l.gram_key, &from, &key);
        times(&l.gram_value, &from, &value);
        var taken: Streams = undefined;
        for (x, 0..) |*row, i| {
            var k: [width]f64 = undefined;
            var q: [width]f64 = undefined;
            norm(key[i * width ..][0..width], l.gram_key_norm[i * width ..][0..width], m.eps, &k);
            norm(row, l.gram_ask_norm[i * width ..][0..width], m.eps, &q);
            var dot: f64 = 0;
            for (k, q) |a, b| dot += a * b / @sqrt(@as(f64, width));
            const share = sigmoid(std.math.sign(dot) * @sqrt(@max(@abs(dot), 1e-6)));
            for (&taken[i], value) |*to, v| to.* = share * v;
            norm(&taken[i], l.gram_row_norm[i * width ..][0..width], m.eps, lines[t + 9][i * width ..][0..width]);
        }
        for (x, 0..) |*row, i| for (row, 0..) |*v, c| {
            var sum: f64 = 0;
            for (0..4) |tap| sum += lines[t + 9 - (3 - tap) * 3][i * width + c] * l.gram_filter[tap * across + i * width + c];
            v.* += taken[i][c] + sum * sigmoid(sum);
        };
    }
    fn forward(gate: *const model.Matrix, up: *const model.Matrix, down: *const model.Matrix, n: []const f64, y: []f64) void {
        var g: [inner]f64 = undefined;
        var u: [inner]f64 = undefined;
        times(gate, n, &g);
        times(up, n, &u);
        for (&g, u) |*v, more| v.* = v.* * sigmoid(v.*) * more;
        times(down, &g, y);
    }
    fn work(l: *const model.Layer, n: []const f64, y: []f64) void {
        var votes: [experts]f64 = undefined;
        times(&l.router, n, &votes);
        var chosen: [used]usize = undefined;
        var sum: f64 = 0;
        for (&chosen, 0..) |*to, k| {
            to.* = std.mem.findMax(f64, &blk: {
                var rest = votes;
                for (chosen[0..k]) |e| rest[e] = -1e9;
                break :blk rest;
            });
            sum += @exp(votes[to.*]);
        }
        @memset(y, 0);
        var one: [width]f64 = undefined;
        for (chosen) |e| {
            forward(&l.gate.some(e * inner, inner), &l.up.some(e * inner, inner), &l.down.some(e * width, width), n, &one);
            for (y, one) |*to, v| to.* += v * @exp(votes[e]) / sum;
        }
        var much: [1]f64 = undefined;
        times(&l.shared_router, n, &much);
        forward(&l.shared_gate, &l.shared_up, &l.shared_down, n, &one);
        for (y, one) |*to, v| to.* += v * sigmoid(much[0]);
    }
    /// Which places the query at `t` sees.
    fn find(l: *const model.Layer, eps: f64, t: usize, n: []const f64) [places]bool {
        times(&l.index_k, n, &index_keys[t]);
        const pools = (t + 1) / index.pool;
        if (pools <= index.top) return @splat(true);
        few += 1;
        var asks: [index.heads * index.size]f64 = undefined;
        times(&l.index_q, n, &asks);
        for (0..index.heads) |h| {
            const q = asks[h * index.size ..][0..index.size];
            norm(q, l.index_q_norm, eps, q);
            turn(q, t);
        }
        var scores: [places / index.pool]f64 = undefined;
        for (scores[0..pools], 0..) |*score, p| {
            var key: [index.size]f64 = @splat(0);
            for (index_keys[p * index.pool ..][0..index.pool]) |*k| for (&key, k) |*to, v| {
                to.* += v / index.pool;
            };
            norm(&key, l.index_k_norm, eps, &key);
            turn(&key, p * index.pool);
            score.* = 0;
            for (0..index.heads) |h| {
                var dot: f64 = 0;
                for (asks[h * index.size ..][0..index.size], key) |a, b| dot += a * b;
                score.* += @max(0, dot) / @sqrt(@as(f64, index.size));
            }
        }
        var seen: [places]bool = @splat(false);
        for (0..index.top) |_| {
            var best: usize = 0;
            for (scores[0..pools], 0..) |score, p| if (score > scores[best]) {
                best = p;
            };
            scores[best] = -1;
            @memset(seen[best * index.pool ..][0..index.pool], true);
        }
        @memset(seen[pools * index.pool ..], true);
        return seen;
    }
    fn attend(l: *const model.Layer, eps: f64, t: usize, n: []const f64, y: []f64) void {
        const open = find(l, eps, t, n);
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
            for (shares[0 .. t + 1], keys[0 .. t + 1], open[0 .. t + 1]) |*to, *key, yes| {
                var score: f64 = 0;
                for (q, key) |a, b| score += a * b;
                to.* = if (yes) @exp(score / @sqrt(@as(f64, head))) else 0;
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
            var given: [shape.value]f64 = undefined;
            for (&given, 0..) |*to, c| {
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
            norm(&given, l.gain, eps, &given);
            // (Here the gate itself is not a factor.)
            for (seen[h * shape.value ..][0..shape.value], given, z[h * shape.value ..][0..shape.value]) |*to, a, b| to.* = a * sigmoid(b);
        }
        times(&l.o, &seen, y);
    }
};

const long = 60;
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

test "qwen4: a model with streams, a table and an index gives what its formulas say" {
    try Tiny.open(1);
    defer Tiny.close();
    const m = &Tiny.m;
    // The layer that only guesses is left alone.
    try testing.expect(m.layers.len == 4 and m.streams == lanes and m.rank == rank and m.grams.layer == reading and !m.carries(looking) and m.carries(0));
    try testing.expectEqual(shape.size() + 9 * across, m.stateSize(reading));
    try testing.expectEqual(index.ring(), m.stateSize(looking));
    try testing.expectEqual(index, m.index);
    const tokens = someTokens(long, 1);
    Plain.run(m, &tokens, &Scores.want);
    // From the twentieth place on there are more pools than a query sees.
    try testing.expectEqual(long - 19, Plain.few);
    try Tiny.read(0, &tokens, 0, true, &Scores.first);
    for (Scores.want, Scores.first[0..Scores.want.len]) |a, b| try testing.expectApproxEqAbs(a, b, 5e-3);
}

test "qwen4: one by one, in parts and beside others is the same as at once" {
    try Tiny.open(3);
    defer Tiny.close();
    const tokens = someTokens(long, 2);
    const all = Scores.first[0 .. long * vocabulary];
    const again = Scores.again[0 .. long * vocabulary];
    try Tiny.read(0, &tokens, 0, true, all);
    for (tokens, 0..) |_, i| try Tiny.read(1, tokens[i..][0..1], i, false, again[i * vocabulary ..][0..vocabulary]);
    try near(all, again, 1e-4);
    var at: usize = 0;
    for ([_]usize{ 2, 1, 7, 13, 37 }) |n| {
        try Tiny.read(1, tokens[at..][0..n], at, true, again[at * vocabulary ..][0 .. n * vocabulary]);
        at += n;
    }
    try near(all, again, 1e-4);
    // Two conversations in one pass, the second with two tokens at once, one
    // of them past the places where all are seen.
    try Tiny.read(1, tokens[0..10], 0, true, again);
    try Tiny.read(2, tokens[0..30], 0, true, again);
    try Tiny.d.read(.{ .tokens = &.{ tokens[10], tokens[30], tokens[31] }, .rows = &.{ .{ .slot = 1, .place = 10 }, .{ .slot = 2, .place = 30 }, .{ .slot = 2, .place = 31 } }, .to = again }, Never{});
    try near(all[10 * vocabulary ..][0..vocabulary], again[0..vocabulary], 1e-4);
    try near(all[30 * vocabulary ..][0 .. 2 * vocabulary], again[vocabulary..][0 .. 2 * vocabulary], 1e-4);
}

test "qwen4: going back to an earlier place is the same as a fresh text" {
    try Tiny.open(2);
    defer Tiny.close();
    const d = &Tiny.d;
    const old = someTokens(long, 3);
    var new = someTokens(long, 4);
    // The copy stands inside a pool, and so many tokens in that the short sum
    // behind the table reaches over it.
    @memcpy(new[0..32], old[0..32]);
    const all = Scores.first[0 .. long * vocabulary];
    const again = Scores.again[0 .. long * vocabulary];
    try Tiny.read(1, &new, 0, true, all);
    try Tiny.read(0, old[0..30], 0, true, again);
    try d.mark(0);
    try Tiny.read(0, old[30..], 30, true, again);
    try testing.expectEqual(@as(usize, 30), d.goBack(0, 32));
    try Tiny.read(0, new[30..], 30, true, again);
    try near(all[30 * vocabulary ..], again[0 .. (long - 30) * vocabulary], 1e-4);
    try testing.expectEqual(@as(usize, 0), d.goBack(0, 5));
    try Tiny.read(0, &new, 0, true, again);
    try near(all, again, 1e-4);
}

test "qwen4: a conversation comes back from the disk" {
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
    try shelf.save(d, 0, 78, &tokens);
    const found = shelf.find(78, tokens[0..199]).?;
    try testing.expect(found.common == 150 and found.len == 150);
    try shelf.load(d, 1, &found);
    try testing.expectEqual(@as(usize, 150), d.goBack(1, 150));
    try Tiny.read(1, tokens[150..], 150, true, again);
    try near(all, again, 1e-4);
}

// ── Weights in one or two bits ──────────────────────────────────────────────

test "qwen4: weights in one bit open to the same numbers in both readers" {
    var random = std.Random.DefaultPrng.init(21);
    var one: [256]f32 = undefined;
    var two: [256]f32 = undefined;
    for ([_]exported.quantize.Type{ .iq1_s, .iq1_m, .iq2_xxs, .iq2_xs }) |kind| for (0..20) |_| {
        const size = kind.blockBytes();
        var bytes: [80]u8 = undefined;
        random.random().bytes(bytes[0..size]);
        // A scale that is a number: 0.01 or so.
        if (kind == .iq1_m) {
            for (0..4) |i| bytes[49 + 2 * i] = (bytes[49 + 2 * i] & 0x0f) | (@as(u8, @truncate(@as(u16, 0x211f) >> @intCast(4 * i))) << 4);
        } else std.mem.writeInt(u16, bytes[0..2], 0x211f, .little);
        try exported.quantize.decodeRow(kind, bytes[0..size], &one);
        try quantized.dequantizeGgml(&two, bytes[0..size], @backingInt(kind));
        try near(&two, &one, 1e-6);
        // And as a card gets them, in four bits.
        var line: [kernels.lineBytes(.q4_0, 256)]u8 align(16) = undefined;
        card.layRow(.q4_0, kind, bytes[0..size], 256, &line);
        for (0..4) |part| {
            const raw = kernels.fetch(.q4_0, @intFromPtr(&line), 256, @intCast(64 * part));
            const open = kernels.open(.q4_0, &raw, @intCast(64 * part));
            for (0..2) |half| {
                const want = one[64 * part + 32 * half ..][0..32];
                var most: f32 = 0;
                for (want) |v| most = @max(most, @abs(v));
                // (half a step, and a whole one at the upper end)
                try near(want, open[32 * half ..][0..32], most / 7.9);
            }
        }
    };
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
/// Runs of rows of three conversations: what the kernels are told of them.
const Rows = struct {
    const n = 23;
    const list = blk: {
        var all: [n]decoder.Row = undefined;
        // One token, more than the sums reach back over, and a few.
        for (&all, 0..) |*row, i| row.* = if (i == 0) .{ .slot = 2, .place = 47 } else if (i < 18) .{ .slot = 0, .place = 21 + i } else .{ .slot = 1, .place = i - 18 };
        break :blk all;
    };
    var runs: [3][4]u32 = undefined;
    var begins: [n]u32 = undefined;
    fn fill() usize {
        var count: usize = 0;
        var first: usize = 0;
        while (states.runAt(&list, first)) |run| : (first += run.count) {
            runs[count] = .{ @intCast(run.first), @intCast(run.count), @intCast(run.slot), 0 };
            @memset(begins[run.first..][0..run.count], @intCast(run.first));
            count += 1;
        }
        return count;
    }
};
fn noise(r: std.Random, all: []const []f32) void {
    for (all) |some| for (some) |*v| {
        v.* = r.floatNorm(f32);
    };
}

test "qwen4: the card's kernels mix streams as the processor does" {
    const n = 3;
    const low_line = comptime kernels.lineOf(@as(u32, rank + lanes));
    const slim = comptime kernels.lineOf(@as(u32, rank));
    const S = struct {
        var x: [n * across]f32 = undefined;
        var gate: [n * across]f32 = undefined;
        var low: [n * (rank + lanes)]f32 = undefined;
        var low_there: [n * low_line]f32 = @splat(0);
        var given: [n * width]f32 = undefined;
        var narrow: [n * rank]f32 = undefined;
        var narrow_there: [n * slim]f32 = undefined;
        var shares: [n * lanes]f32 = undefined;
        var one: [n * width]f32 = undefined;
        var one_there: [n * width]f32 = undefined;
        var x_there: [n * across]f32 = undefined;
        var brains: [n * width]u16 = undefined;
    };
    var random = std.Random.DefaultPrng.init(13);
    noise(random.random(), &.{ &S.x, &S.gate, &S.low, &S.given });
    for (0..n) |i| @memcpy(S.low_there[i * low_line ..][0 .. rank + lanes], S.low[i * (rank + lanes) ..][0 .. rank + lanes]);
    S.x_there = S.x;
    const narrow: streams.Narrow = .{ .streams = lanes, .rank = rank, .line = rank + lanes, .low = &S.low, .out = &S.narrow, .shares = &S.shares };
    const blend: streams.Blend = .{ .streams = lanes, .width = width, .x = &S.x, .gate = &S.gate, .out = &S.one };
    const spread: streams.Spread = .{ .streams = lanes, .width = width, .x = &S.x, .given = &S.given, .shares = &S.shares };
    for (0..n) |i| narrow.run(i);
    for (0..blend.parts(n)) |i| blend.run(i);
    each(.narrow, n * slim, argsOf(.{ &S.low_there, &S.narrow_there }, .{ low_line, slim, rank, lanes, 0 }, 0));
    each(.merge, n * width, argsOf(.{ &S.x, &S.gate, &S.one_there }, .{ width, lanes, 0 }, 0));
    for (0..n) |i| {
        try near(S.narrow[i * rank ..][0..rank], S.narrow_there[i * slim ..][0..rank], 1e-6);
        try testing.expect(S.narrow_there[i * slim + rank] == 0);
    }
    try near(&S.one, &S.one_there, 1e-6);
    for (0..n) |i| spread.run(i);
    each(.spread, n * across, argsOf(.{ &S.x_there, &S.given, &S.low_there }, .{ width, lanes, low_line, rank }, 0));
    try near(&S.x, &S.x_there, 1e-5);
    each(.recast, n * width, argsOf(.{ &S.one, &S.brains }, .{@backingInt(kernels.Store.bf16)}, 0));
    for (S.one, S.brains) |v, b| try testing.expectApproxEqRel(v, @as(f32, @bitCast(@as(u32, b) << 16)), 0.005);
}

test "qwen4: the card's kernels read the table as the processor does" {
    const n = Rows.n;
    const g: streams.Grams = .{ .each = 2, .size = gram, .kernel = 4, .apart = 3 };
    // Something else of the state lies before the earlier rows.
    const own = 5;
    const size = own + comptime g.reach() * across;
    const S = struct {
        var keys: [n * across]f32 = undefined;
        var asks: [n * across]f32 = undefined;
        var values: [n * width]f32 = undefined;
        var taken: [n * across]f32 = undefined;
        var shares: [n * lanes]f32 = undefined;
        var lines: [n * across]f32 = undefined;
        var filter: [4 * across]f32 = undefined;
        var x: [n * across]f32 = undefined;
        var x_there: [n * across]f32 = undefined;
        var held: [3 * size]f32 = undefined;
        var held_there: [3 * size]f32 = undefined;
    };
    var random = std.Random.DefaultPrng.init(14);
    noise(random.random(), &.{ &S.keys, &S.asks, &S.values, &S.lines, &S.filter, &S.x, &S.held });
    S.x_there = S.x;
    S.held_there = S.held;
    each(.weigh, n * lanes, argsOf(.{ &S.keys, &S.asks, &S.shares }, .{width}, 0));
    each(.grant, n * across, argsOf(.{ &S.values, &S.shares, &S.taken }, .{ width, lanes }, 0));
    const weigh: streams.Weigh = .{ .streams = lanes, .width = width, .keys = &S.keys, .asks = &S.asks, .values = &S.values };
    for (0..n) |i| weigh.run(i);
    try near(&S.keys, &S.taken, 1e-5);

    const count = Rows.fill();
    try testing.expectEqual(@as(usize, 3), count);
    var first: usize = 0;
    while (states.runAt(&Rows.list, first)) |run| : (first += run.count) {
        const far: streams.Far = .{ .g = &g, .line = across, .x = S.lines[run.first * across ..], .taken = S.keys[run.first * across ..], .filter = &S.filter, .held = S.held[run.slot * size + own ..][0 .. size - own], .out = S.x[run.first * across ..], .count = run.count };
        for (0..far.parts()) |part| far.run(part);
    }
    each(.distant, n * across, argsOf(.{ &S.lines, &S.keys, &S.filter, S.held_there[own..].ptr, &Rows.list, &Rows.begins, &S.x_there }, .{ across, 4, 3, size }, 0));
    each(.recall, count * across, argsOf(.{ &S.lines, S.held_there[own..].ptr, &Rows.runs }, .{ across, across, g.reach() + 1, size }, 0));
    try near(&S.x, &S.x_there, 1e-5);
    try testing.expectEqualSlices(f32, &S.held, &S.held_there);
}

test "qwen4: the card's kernels keep the index and pick from it as the processor does" {
    const n = Rows.n;
    // More numbers than turn, and not a whole line.
    const x: streams.Index = .{ .heads = 3, .size = 24, .pool = 4, .top = 5 };
    const pairs = 4;
    const context = 64;
    const all_pools = context / x.pool;
    const line = comptime kernels.lineOf(@as(u32, x.size));
    const asks_line = comptime kernels.lineOf(@as(u32, x.heads * x.size));
    const size = comptime x.ring();
    const eps = 1e-6;
    const S = struct {
        var keys: [n * x.size]f32 = undefined;
        var keys_there: [n * line]f32 = @splat(0);
        var asks: [n * x.heads * x.size]f32 = undefined;
        var asks_there: [n * asks_line]f32 align(16) = @splat(0);
        var asks_turned: [n * asks_line]f32 align(16) = undefined;
        var room: [n * line]f32 align(16) = undefined;
        var gain: [x.size]f32 align(16) = undefined;
        var held: [3 * size]f32 = undefined;
        var held_there: [3 * size]f32 = undefined;
        var pools: [3 * all_pools * x.size]f32 = undefined;
        var pools_there: [3 * all_pools * x.size]f32 = undefined;
        var turns: [n * pairs][2]f32 = undefined;
        var pool_turns: [n * pairs][2]f32 = undefined;
        var suits: [n * all_pools]f32 = undefined;
        var picks: [n * x.top]u32 = undefined;
        var scores: [all_pools]f32 = undefined;
    };
    var random = std.Random.DefaultPrng.init(15);
    noise(random.random(), &.{ &S.keys, &S.asks, &S.gain, &S.held, &S.pools });
    S.held_there = S.held;
    S.pools_there = S.pools;
    for (0..n) |i| {
        @memcpy(S.keys_there[i * line ..][0..x.size], S.keys[i * x.size ..][0..x.size]);
        @memcpy(S.asks_there[i * asks_line ..][0 .. x.heads * x.size], S.asks[i * x.heads * x.size ..][0 .. x.heads * x.size]);
    }
    const speeds = [pairs]f64{ 1, 0.3, 0.05, 0.001 };
    for (Rows.list, 0..) |row, i| for (speeds, 0..) |speed, pair| {
        const a = @as(f64, @floatFromInt(row.place)) * speed;
        const b = @as(f64, @floatFromInt((row.place + 1) -| x.pool)) * speed;
        S.turns[i * pairs + pair] = .{ @floatCast(@cos(a)), @floatCast(@sin(a)) };
        S.pool_turns[i * pairs + pair] = .{ @floatCast(@cos(b)), @floatCast(@sin(b)) };
    };
    const count = Rows.fill();
    var first: usize = 0;
    while (states.runAt(&Rows.list, first)) |run| : (first += run.count)
        streams.keepPools(x, S.keys[run.first * x.size ..][0 .. run.count * x.size], run.place, &S.gain, eps, &speeds, S.held[run.slot * size ..][0..size], S.pools[run.slot * all_pools * x.size ..][0 .. all_pools * x.size]);

    play.open();
    defer play.close();
    each(.average, n * line, argsOf(.{ &S.keys_there, &S.held_there, &Rows.list, &Rows.begins, &S.room }, .{ line, x.size, x.pool, size }, 0));
    each(.ring, count * x.size, argsOf(.{ &S.keys_there, &S.held_there, &Rows.list, &Rows.runs }, .{ line, x.size, x.pool, size }, 0));
    play.run(.norm, &argsOf(.{ &S.room, &S.gain, &S.room }, .{ x.size, n, 1, line, line, 0 }, eps));
    each(.swing, n * line, argsOf(.{ &S.room, &S.pool_turns, &S.pools_there, &Rows.list }, .{ line, x.size, pairs, x.pool, all_pools }, 0));
    try testing.expectEqualSlices(f32, &S.held, &S.held_there);
    try near(&S.pools, &S.pools_there, 1e-5);

    play.run(.norm, &argsOf(.{ &S.asks_there, &S.gain, &S.asks_there }, .{ x.size, n * x.heads, x.heads, asks_line, asks_line, 0 }, eps));
    each(.swing, n * asks_line, argsOf(.{ &S.asks_there, &S.turns, &S.asks_turned }, .{ asks_line, x.size, pairs }, 0));
    @memset(&S.picks, 9999);
    // In two parts, as for a long prompt.
    for ([_]usize{ 0, 10 }, [_]usize{ 10, n - 10 }) |from, some| {
        @memset(&S.suits, -7);
        each(.suit, some * all_pools, argsOf(.{ &S.asks_turned, &S.pools_there, &Rows.list, &S.suits }, .{ asks_line, x.heads, x.size, x.pool, all_pools, from, all_pools }, 0));
        play.run(.pick, &argsOf(.{ &S.suits, &Rows.list, &S.picks }, .{ some, x.top, x.pool, all_pools, from }, 0));
    }
    var picked: usize = 0;
    for (Rows.list, 0..) |row, i| {
        const got = S.picks[i * x.top ..][0..x.top];
        if (!x.few(row.place)) {
            try testing.expectEqualSlices(u32, &@as([x.top]u32, @splat(9999)), got);
            continue;
        }
        const asks = S.asks[i * x.heads * x.size ..][0 .. x.heads * x.size];
        for (0..x.heads) |h| {
            const one = asks[h * x.size ..][0..x.size];
            @import("train").matrix.Matrix(f32).norm(one, &S.gain, eps, one);
            streams.turn(one, S.turns[i * pairs ..][0..pairs]);
        }
        var want: [x.top]u32 = undefined;
        streams.choose(x, asks, S.pools[row.slot * all_pools * x.size ..][0 .. all_pools * x.size], S.scores[0..x.poolsOf(row.place + 1)], &want);
        try testing.expectEqualSlices(u32, &want, got);
        picked += 1;
    }
    try testing.expect(picked > 10);
}

test "qwen4: a card picks the best of many pools, and of equal ones the first" {
    const S = struct {
        var suits: [2 * 1000]f32 = undefined;
        var got: [2 * 40]u32 = undefined;
    };
    var random = std.Random.DefaultPrng.init(16);
    // Few different numbers, a good part of them zero.
    for (&S.suits) |*v| v.* = @floatFromInt(random.random().uintLessThan(u32, 60) -| 20);
    const rows = [2]decoder.Row{ .{ .slot = 0, .place = 3999 }, .{ .slot = 0, .place = 1503 } };
    play.open();
    defer play.close();
    play.run(.pick, &argsOf(.{ &S.suits, &rows, &S.got }, .{ 2, 40, 4, 1000, 0 }, 0));
    for (rows, 0..) |row, i| {
        var want: [40]u32 = undefined;
        streams.best(S.suits[i * 1000 ..][0 .. (row.place + 1) / 4], &want);
        try testing.expectEqualSlices(u32, &want, S.got[i * 40 ..][0..40]);
    }
}

test "qwen4: a query on the card sees the picked pools and what is behind them" {
    const size = 64;
    const context = 64;
    const queries = 2;
    const many = 4;
    const pool = 4;
    const top = 3;
    const S = struct {
        var q: [many * queries * size]f16 align(16) = undefined;
        var memory: [2 * 2 * 2 * context * size]f16 align(16) = undefined;
        var out: [queries * many * size]f32 = undefined;
    };
    var random = std.Random.DefaultPrng.init(17);
    const r = random.random();
    for (&S.q) |*v| v.* = @floatCast(r.floatNorm(f32));
    // The first sees all it has; the other three pools and two places.
    const rows = [queries]decoder.Row{ .{ .slot = 1, .place = 14 }, .{ .slot = 0, .place = 41 } };
    const picks = [queries * top]u32{ 0, 0, 0, 1, 4, 8 };
    play.open();
    defer play.close();
    inline for (.{ kept.Kind.f16, kept.Kind.q8, kept.Kind.q4 }) |kind| {
        const form: kept.Shape = .of(kind, size, 2, context);
        const bytes = std.mem.sliceAsBytes(&S.memory);
        const Here = struct {
            fn group(f: kept.Shape, all: []align(16) u8, slot: usize, which: usize) kept.Group {
                const one = f.groupBytes();
                return .{ .shape = f, .bytes = @alignCast(all[(slot * 4 + which) * one ..][0..one]) };
            }
        };
        for (0..2) |slot| for (0..4) |which| for (0..context) |place| {
            var line: [size]f32 = undefined;
            for (&line) |*v| v.* = r.floatNorm(f32);
            Here.group(form, bytes, slot, which).put(place, &line);
        };
        // Keys of a slot's groups, then values.
        var args = argsOf(.{ &S.q, bytes.ptr, bytes[2 * form.groupBytes() ..].ptr, &S.out, &rows, &picks }, .{ queries, pool, size, many, 2, many * size, size, context, 0, top, 4 }, 0.125);
        // No limit of the scores.
        args.f[1] = 0;
        play.run(@field(kernels.Team, "few_" ++ @tagName(kind)), &args);
        for (rows, 0..) |row, i| for (0..many) |h| {
            const keys = Here.group(form, bytes, row.slot, h / 2);
            const values = Here.group(form, bytes, row.slot, 2 + h / 2);
            var q: [size]f32 = undefined;
            for (&q, S.q[(h * queries + i) * size ..][0..size]) |*to, v| to.* = v;
            var want: [size]f32 = @splat(0);
            var sum: f32 = 0;
            for (0..row.place + 1) |place| {
                const p = place / pool;
                const sees = i == 0 or place >= 40 or p == 1 or p == 4 or p == 8;
                if (!sees) continue;
                const share = @exp(keys.dot(place, &q) * 0.125);
                sum += share;
                values.add(place, &want, share);
            }
            for (want, S.out[(i * many + h) * size ..][0..size]) |w, got| try testing.expectApproxEqAbs(w / sum, got, 2e-3);
        };
    }
}
