//! Qwen3-4B as an encoder of prompts: the template of Z-Image, the tokens,
//! and the numbers after its last layer but one.
//!
//! The matrices stay in the file and go to the device one layer at a time:
//! a prompt is short, and the card is full of the picture model.
const std = @import("std");
const gguf = @import("gguf");
const tokenizer = @import("tokenizer");
const indexes = @import("tokenizer_index");
const unicode = @import("unicode");
const device = @import("device.sig");
const weights = @import("weights.sig");
const nn = @import("nn.sig");
const Device = device.Device;
const Error = nn.Error;

pub const width = 2560;
const hidden = 9728;
const heads = 32;
const key_heads = 8;
const lanes = 128;
const layers_run = 35;
const epsilon = 1e-6;
/// Tokens the picture model was made for, the template's included.
pub const max_tokens = 512;
pub const max_prompt = 16 << 10;

pub const Tokens = struct { count: usize, cut: bool };

const Vocabulary = indexes.VocabularyIndex(151_936, 1 << 18);
const Merges = indexes.MergeIndex(1 << 18, 512);

/// (?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}| ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+
pub fn pieceLength(text: []const u8) usize {
    if (text[0] == '\'' and text.len >= 2) {
        const second = std.ascii.toLower(text[1]);
        if (second == 's' or second == 't' or second == 'm' or second == 'd') return 2;
        if (text.len >= 3) {
            const third = std.ascii.toLower(text[2]);
            if ((second == 'l' and third == 'l') or (second == 'v' and third == 'e') or (second == 'r' and third == 'e')) return 3;
        }
    }
    const first = scalarAt(text, 0);
    const second: Scalar = if (first.end < text.len) scalarAt(text, first.end) else .{ .class = .none, .end = first.end };
    if (first.class == .letter) return runOf(text, first.end, .letter);
    if (first.class == .number) return first.end;
    if (first.class != .newline and second.class == .letter) return runOf(text, second.end, .letter);
    if (first.class == .other or (text[0] == ' ' and second.class == .other)) return runOf(text, runOf(text, first.end, .other), .newline);
    var end = first.end;
    var last_newline: usize = if (first.class == .newline) end else 0;
    var last_start: usize = 0;
    while (end < text.len) {
        const next = scalarAt(text, end);
        if (next.class != .space and next.class != .newline) break;
        last_start = end;
        end = next.end;
        if (next.class == .newline) last_newline = end;
    }
    if (last_newline != 0) return last_newline;
    // The last space belongs to the word after it.
    return if (end == text.len or last_start == 0) end else last_start;
}
const Class = enum { none, letter, number, space, newline, other };
const Scalar = struct { class: Class, end: usize };
fn runOf(text: []const u8, from: usize, class: Class) usize {
    var end = from;
    while (end < text.len) {
        const next = scalarAt(text, end);
        if (next.class != class) break;
        end = next.end;
    }
    return end;
}
fn scalarAt(text: []const u8, at: usize) Scalar {
    var end = at;
    const cp = unicode.decode(text, &end);
    return .{ .end = end, .class = switch (cp) {
        '\r', '\n' => .newline,
        else => switch (unicode.generalCategory(cp)) {
            .Lu, .Ll, .Lt, .Lm, .Lo => .letter,
            .Nd, .Nl, .No => .number,
            else => if (unicode.isWhiteSpace(cp)) .space else .other,
        },
    } };
}

pub const Encoder = struct {
    file: weights.Gguf = .{},
    vocabulary: Vocabulary = .{},
    merges: Merges = .{},
    pieces: [max_prompt + 256]u32 = undefined,

    pub fn open(self: *Encoder, bytes: []const u8) Error!void {
        try self.file.open(bytes);
        const s = &self.file.index.summary;
        self.vocabulary.build(self.file.source(), s.tokenizer_tokens) catch |err| return weights.wrong("tokenizer.ggml.tokens: {t}", .{err});
        self.merges.build(self.file.source(), s.tokenizer_merges, &self.vocabulary) catch |err| return weights.wrong("tokenizer.ggml.merges: {t}", .{err});
        // Every matrix is looked up now, so that a wrong file shows at once.
        _ = try self.file.tensor("token_embd.weight", &.{ self.vocabulary.count, width });
        for (0..layers_run) |i| _ = try self.layer(i);
    }

    /// How its matrices are written.
    pub fn kind(self: *const Encoder) Error!device.Type {
        return (try self.layer(layers_run - 1)).down.from.kind;
    }

    /// <|im_start|>user\n{prompt}<|im_end|>\n<|im_start|>assistant\n
    pub fn tokens(self: *Encoder, prompt: []const u8, out: *[max_tokens]u32) error{ TooLong, NotText, WrongModel }!Tokens {
        const S = struct {
            var text: [max_prompt]u8 = undefined;
        };
        if (!std.unicode.utf8ValidateSlice(prompt)) return error.NotText;
        const len = unicode.normalize(prompt, .nfc, &S.text) orelse return error.TooLong;
        const text = S.text[0..len];
        const source = self.file.source();
        const start = self.vocabulary.lookup(source, "<|im_start|>") orelse return weights.wrong("the token <|im_start|> is not in the file", .{});
        const end = self.vocabulary.lookup(source, "<|im_end|>") orelse return weights.wrong("the token <|im_end|> is not in the file", .{});
        var n: usize = 0;
        self.pieces[0] = start;
        n = try self.encode("user\n", 1);
        n = try self.encode(text, n);
        self.pieces[n] = end;
        n = try self.encode("\n", n + 1);
        self.pieces[n] = start;
        n = try self.encode("assistant\n", n + 1);
        // As the model's own code cuts it: from the end, the template's too.
        const kept = @min(n, max_tokens);
        @memcpy(out[0..kept], self.pieces[0..kept]);
        return .{ .count = kept, .cut = kept < n };
    }
    fn encode(self: *Encoder, text: []const u8, from: usize) error{ TooLong, WrongModel }!usize {
        var n = from;
        var at: usize = 0;
        while (at < text.len) {
            const len = pieceLength(text[at..]);
            // Work grows with the square of a piece. No word is this long.
            var rest = text[at..][0..len];
            while (rest.len != 0) {
                const some = rest[0..@min(rest.len, 1024)];
                n = tokenizer.encodePiece(self.file.source(), &self.vocabulary, &self.merges, some, &self.pieces, n) catch |err| return switch (err) {
                    error.TokenCapacity => error.TooLong,
                    else => error.WrongModel,
                };
                rest = rest[some.len..];
            }
            at += len;
        }
        return n;
    }

    const Layer = struct {
        q: nn.Matrix,
        k: nn.Matrix,
        v: nn.Matrix,
        out: nn.Matrix,
        gate: nn.Matrix,
        up: nn.Matrix,
        down: nn.Matrix,
        norm: weights.Tensor,
        q_norm: weights.Tensor,
        k_norm: weights.Tensor,
        forward_norm: weights.Tensor,

        fn matrices(l: *const Layer) [7][]const u8 {
            return .{ l.q.from.bytes, l.k.from.bytes, l.v.from.bytes, l.out.from.bytes, l.gate.from.bytes, l.up.from.bytes, l.down.from.bytes };
        }
    };
    fn layer(self: *const Encoder, i: usize) Error!Layer {
        const f = &self.file;
        var name: weights.Name = .{};
        return .{
            .q = try .open(f, try name.of("blk.{d}.attn_q.weight", .{i}), heads * lanes, width),
            .k = try .open(f, try name.of("blk.{d}.attn_k.weight", .{i}), key_heads * lanes, width),
            .v = try .open(f, try name.of("blk.{d}.attn_v.weight", .{i}), key_heads * lanes, width),
            .out = try .open(f, try name.of("blk.{d}.attn_output.weight", .{i}), width, heads * lanes),
            .gate = try .open(f, try name.of("blk.{d}.ffn_gate.weight", .{i}), hidden, width),
            .up = try .open(f, try name.of("blk.{d}.ffn_up.weight", .{i}), hidden, width),
            .down = try .open(f, try name.of("blk.{d}.ffn_down.weight", .{i}), width, hidden),
            .norm = try f.tensor(try name.of("blk.{d}.attn_norm.weight", .{i}), &.{width}),
            .q_norm = try f.tensor(try name.of("blk.{d}.attn_q_norm.weight", .{i}), &.{lanes}),
            .k_norm = try f.tensor(try name.of("blk.{d}.attn_k_norm.weight", .{i}), &.{lanes}),
            .forward_norm = try f.tensor(try name.of("blk.{d}.ffn_norm.weight", .{i}), &.{width}),
        };
    }

    /// out[token][width], f32 on the device.
    pub fn run(self: *const Encoder, d: *Device, ids: []const u32, out: u64) Error!void {
        const mark = d.used;
        defer d.used = mark;
        const n = ids.len;
        const table = try self.file.tensor("token_embd.weight", &.{ self.vocabulary.count, width });
        var row: [width]f32 = undefined;
        for (ids, 0..) |id, i| {
            if (id >= self.vocabulary.count) return weights.wrong("token {d} is past the {d} of token_embd.weight", .{ id, self.vocabulary.count });
            table.read(@as(u64, id) * width, &row);
            try d.put(out + i * width * 4, std.mem.sliceAsBytes(&row));
        }
        const turns = try d.take(n * lanes / 2 * 8);
        for (0..n) |i| {
            var line: [lanes / 2][2]f32 = undefined;
            for (&line, 0..) |*t, k| {
                const angle = @as(f64, @floatFromInt(i)) / std.math.pow(f64, 1e6, @as(f64, @floatFromInt(2 * k)) / lanes);
                t.* = .{ @floatCast(@cos(angle)), @floatCast(@sin(angle)) };
            }
            try d.put(turns + i * @sizeOf(@TypeOf(line)), std.mem.asBytes(&line));
        }
        for (0..layers_run) |i| {
            // The disk works two layers ahead.
            for (0..3) |ahead| if ((i == 0 or ahead == 2) and i + ahead < layers_run) {
                for ((try self.layer(i + ahead)).matrices()) |bytes| device.Pages.soon(bytes);
            };
            try self.runLayer(d, i, n, turns, out);
            for ((try self.layer(i)).matrices()) |bytes| device.Pages.done(bytes);
            try d.breathe();
        }
    }

    fn runLayer(self: *const Encoder, d: *Device, index: usize, n: u64, turns: u64, x: u64) Error!void {
        const l = try self.layer(index);
        const wide = device.width(d.operand);
        const mark = d.used;
        defer d.used = mark;
        const norm = try nn.vector(d, l.norm);
        const q_norm = try nn.vector(d, l.q_norm);
        const k_norm = try nn.vector(d, l.k_norm);
        const forward_norm = try nn.vector(d, l.forward_norm);
        {
            const inside = d.used;
            defer d.used = inside;
            const in = try d.take(n * width * wide);
            try nn.normed(d, x, n, width, epsilon, norm, 0, in);
            const q = try d.take(n * heads * lanes * wide);
            const k = try d.take(n * key_heads * lanes * wide);
            const v = try d.take(n * key_heads * lanes * wide);
            const y = try d.take(n * heads * lanes * 4);
            const rms = try d.take(n * heads * 4);
            try l.q.apply(d, in, n, y, 0);
            try sort(d, y, n, heads, rms, q_norm, turns, q);
            try l.k.apply(d, in, n, y, 0);
            try sort(d, y, n, key_heads, rms, k_norm, turns, k);
            try l.v.apply(d, in, n, y, 0);
            try d.run(.sort_heads, n * key_heads * lanes, .{ .p = .{ y, 0, 0, 0, v, 0 }, .n = .{ lanes, key_heads, 0, key_heads * lanes, @intCast(n), nn.number(d.operand), 0, 0, 0, 0 } });
            try (nn.Attention{ .q = q, .k = k, .v = v, .heads = heads, .share = heads / key_heads, .lanes = lanes, .queries = n, .keys = n, .causal = true }).run(d, y);
            try d.run(.convert, n * heads * lanes, .{ .p = .{ y, q, 0, 0, 0, 0 }, .n = .{ nn.number(.f32), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
            try l.out.apply(d, q, n, y, 0);
            try d.run(.add, n * width, .{ .p = .{ x, y, 0, 0, 0, 0 } });
        }
        const in = try d.take(n * width * wide);
        const y = try d.take(n * width * 4);
        try nn.normed(d, x, n, width, epsilon, forward_norm, 0, in);
        const gate = try l.gate.unpack(d);
        const up = try l.up.unpack(d);
        const down = try l.down.unpack(d);
        try nn.feedForward(d, in, n, width, hidden, gate, up, down, y);
        try d.run(.add, n * width, .{ .p = .{ x, y, 0, 0, 0, 0 } });
    }
    fn sort(d: *Device, y: u64, n: u64, comptime count: u32, rms: u64, gain: u64, turns: u64, out: u64) Error!void {
        try d.run(.row_rms, n * count, .{ .p = .{ y, rms, 0, 0, 0, 0 }, .n = .{ lanes, count, count * lanes, 0, 0, 0, 0, 0, 0, 0 }, .f = .{ epsilon, 0 } });
        try d.run(.sort_heads_split, n * count * lanes, .{ .p = .{ y, rms, gain, turns, out, 0 }, .n = .{ lanes, count, 0, count * lanes, @intCast(n), nn.number(d.operand), 0, 0, 0, 0 } });
    }
};
