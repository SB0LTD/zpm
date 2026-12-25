//! Pronounces words no lexicon has: the small spelling-to-sound network misaki
//! falls back on (PeterReid/graphemes_to_phonemes_en_us, a one-layer BART,
//! Apache-2.0). Letters go through the encoder once; phonemes come out one at
//! a time, always the likeliest.
const std = @import("std");
const kernels = @import("kernels.sig");
const nn = @import("nn.sig");
const phonemes = @import("phonemes.sig");

const WIDTH = 128;
const VOCABULARY = 63;
/// The network's 66 positions less the two it never uses.
const MAX_LETTERS = 60;
pub const MAX_SOUNDS = 60;
const START = 1;
const END = 2;
const UNKNOWN = 3;
/// Token by token, from the model's config.json.
const letters = "____AIOWYbdfhijklmnpstuvwz'-.BCDEFGHJKLMNPQRSTUVXZacegoqrxy";
const sounds = [_]u21{ 0, 0, 0, 0, 'A', 'I', 'O', 'W', 'Y', 'b', 'd', 'f', 'h', 'i', 'j', 'k', 'l', 'm', 'n', 'p', 's', 't', 'u', 'v', 'w', 'z', 0xe6, 0xf0, 0x14b, 0x251, 0x254, 0x259, 0x25b, 0x25c, 0x261, 0x26a, 0x279, 0x27e, 0x283, 0x28a, 0x28c, 0x292, 0x294, 0x2a4, 0x2a7, 0x2c8, 0x2cc, 0x3b8, 0x1d4a, 0x1d7b };

/// The phonemes of `word`, written to `out`. The network is `net`'s index.
pub fn spell(net: *const nn.Net, word: []const u8, out: []u8) nn.Error![]u8 {
    const arena = net.arena;
    const start = arena.keep();
    defer arena.free(start);
    const count = @min(word.len, MAX_LETTERS) + 2;
    var tokens: [MAX_LETTERS + 2]u8 = undefined;
    tokens[0] = START;
    for (word[0 .. count - 2], tokens[1 .. count - 1]) |c, *token| {
        // Below four are the marks that are not letters.
        token.* = if (std.mem.findScalarPos(u8, letters, 4, c)) |i| @intCast(i) else UNKNOWN;
    }
    tokens[count - 1] = END;

    const table = try net.find("model.shared", ".weight", VOCABULARY * WIDTH);
    const encoder = try Side.load(net, "model.encoder");
    const x = try arena.signal(count, WIDTH);
    for (tokens[0..count], 0..) |token, t| encoder.embed(table, x.row(t), token, t);
    net.layerNorm(x, encoder.first.gain, encoder.first.shift, 1e-5);
    {
        const attention = try Attention.load(net, "model.encoder.layers.0.self_attn");
        const keys = try arena.signal(count, WIDTH);
        const values = try arena.signal(count, WIDTH);
        const queries = try arena.signal(count, WIDTH);
        const mixed = try arena.signal(count, WIDTH);
        try net.multiply(keys, x, attention.key);
        try net.multiply(values, x, attention.value);
        try net.multiply(queries, x, attention.query);
        for (0..count) |t| attend(queries.row(t), keys, values, count, mixed.row(t));
        try net.multiply(queries, mixed, attention.out);
        net.blend(x, queries, 1, 1);
        try net.storedLayerNorm(x, "model.encoder.layers.0.self_attn_layer_norm", ".weight", ".bias", 1e-5);
    }
    try encoder.feedForward(net, x, "model.encoder.layers.0.final_layer_norm");

    const decoder = try Side.load(net, "model.decoder");
    const itself = try Attention.load(net, "model.decoder.layers.0.self_attn");
    const across = try Attention.load(net, "model.decoder.layers.0.encoder_attn");
    const letter_keys = try arena.signal(count, WIDTH);
    const letter_values = try arena.signal(count, WIDTH);
    try net.multiply(letter_keys, x, across.key);
    try net.multiply(letter_values, x, across.value);
    const keys = try arena.signal(MAX_SOUNDS + 1, WIDTH);
    const values = try arena.signal(MAX_SOUNDS + 1, WIDTH);
    const y = try arena.signal(1, WIDTH);
    const query = try arena.signal(1, WIDTH);
    const mixed = try arena.signal(1, WIDTH);
    const bias = try net.find("final_logits_bias", "", VOCABULARY);
    var previous: u8 = START;
    var written: usize = 0;
    for (0..MAX_SOUNDS + 1) |t| {
        decoder.embed(table, y.row(0), previous, t);
        net.layerNorm(y, decoder.first.gain, decoder.first.shift, 1e-5);
        try net.multiply(rowOf(keys, t), y, itself.key);
        try net.multiply(rowOf(values, t), y, itself.value);
        try net.multiply(query, y, itself.query);
        attend(query.row(0), keys, values, t + 1, mixed.row(0));
        try net.multiply(query, mixed, itself.out);
        net.blend(y, query, 1, 1);
        try net.storedLayerNorm(y, "model.decoder.layers.0.self_attn_layer_norm", ".weight", ".bias", 1e-5);
        try net.multiply(query, y, across.query);
        attend(query.row(0), letter_keys, letter_values, count, mixed.row(0));
        try net.multiply(query, mixed, across.out);
        net.blend(y, query, 1, 1);
        try net.storedLayerNorm(y, "model.decoder.layers.0.encoder_attn_layer_norm", ".weight", ".bias", 1e-5);
        try decoder.feedForward(net, y, "model.decoder.layers.0.final_layer_norm");
        var best: usize = END;
        var best_score = -std.math.inf(f32);
        for (0..VOCABULARY) |token| {
            var score = bias.at(token);
            for (y.row(0), 0..) |v, i| score += v * table.at(token * WIDTH + i);
            if (score > best_score) {
                best_score = score;
                best = token;
            }
        }
        if (best == END) break;
        previous = @intCast(best);
        if (best < 4 or best >= sounds.len) continue;
        if (written == out.len) break;
        out[written] = phonemes.number(sounds[best]) orelse continue;
        written += 1;
    }
    return out[0..written];
}

fn rowOf(signal: nn.Signal, t: usize) nn.Signal {
    return .{ .data = @alignCast(signal.data + t * signal.stride), .rows = 1, .cols = signal.cols, .stride = signal.stride };
}

/// One head as wide as the network.
fn attend(query: []const f32, keys: nn.Signal, values: nn.Signal, count: usize, out: []f32) void {
    var scores: [MAX_LETTERS + 8]f32 = @splat(0);
    for (scores[0..count], 0..) |*score, t| {
        for (query, keys.row(t)) |q, k| score.* += q * k;
        score.* *= 1.0 / @sqrt(@as(f32, WIDTH));
    }
    kernels.softmax(&scores, count);
    @memset(out, 0);
    for (scores[0..count], 0..) |score, t| {
        for (out, values.row(t)) |*o, v| o.* += score * v;
    }
}

const Attention = struct {
    query: nn.Linear,
    key: nn.Linear,
    value: nn.Linear,
    out: nn.Linear,

    fn load(net: *const nn.Net, comptime name: []const u8) nn.Error!Attention {
        return .{
            .query = try net.prepare(name ++ ".q_proj", WIDTH, WIDTH),
            .key = try net.prepare(name ++ ".k_proj", WIDTH, WIDTH),
            .value = try net.prepare(name ++ ".v_proj", WIDTH, WIDTH),
            .out = try net.prepare(name ++ ".out_proj", WIDTH, WIDTH),
        };
    }
};

const Side = struct {
    places: nn.Weights,
    first: struct { gain: []f32, shift: []f32 },
    widen: nn.Linear,
    narrow: nn.Linear,

    fn load(net: *const nn.Net, comptime name: []const u8) nn.Error!Side {
        const gain = try net.arena.floats(WIDTH);
        const shift = try net.arena.floats(WIDTH);
        (try net.find(name ++ ".layernorm_embedding", ".weight", WIDTH)).copy(0, gain);
        (try net.find(name ++ ".layernorm_embedding", ".bias", WIDTH)).copy(0, shift);
        return .{
            .places = try net.find(name ++ ".embed_positions", ".weight", 66 * WIDTH),
            .first = .{ .gain = gain, .shift = shift },
            .widen = try net.prepare(name ++ ".layers.0.fc1", 1024, WIDTH),
            .narrow = try net.prepare(name ++ ".layers.0.fc2", WIDTH, 1024),
        };
    }

    fn embed(self: Side, table: nn.Weights, row: []f32, token: u8, t: usize) void {
        for (row, 0..) |*v, i| v.* = table.at(@as(usize, token) * WIDTH + i) + self.places.at((t + 2) * WIDTH + i);
    }

    fn feedForward(self: Side, net: *const nn.Net, x: nn.Signal, norm: []const u8) nn.Error!void {
        const mark = net.arena.keep();
        defer net.arena.free(mark);
        const wide = try net.arena.signal(x.rows, 1024);
        const back = try net.arena.signal(x.rows, WIDTH);
        try net.multiply(wide, x, self.widen);
        for (wide.values()) |*v| v.* = gelu(v.*);
        try net.multiply(back, wide, self.narrow);
        net.blend(x, back, 1, 1);
        try net.storedLayerNorm(x, norm, ".weight", ".bias", 1e-5);
    }
};

/// The exact form, with Abramowitz and Stegun 7.1.26 for erf (1.5e-7).
fn gelu(x: f32) f32 {
    const z = @abs(x) * std.math.sqrt1_2;
    const t = 1 / (1 + 0.3275911 * z);
    const p = ((((1.061405429 * t - 1.453152027) * t + 1.421413741) * t - 0.284496736) * t + 0.254829592) * t;
    const e = 1 - p * @exp(-z * z);
    return 0.5 * x * (1 + if (x < 0) -e else e);
}
