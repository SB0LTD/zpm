//! Rows of loudness by pitch to sound at 24 kHz: a vocoder that is given the
//! voice's pitch as a tone with its overtones, HiFTNet (paper 2309.09493)
//! with the snakes of BigVGAN (2206.04658).
//!
//! Layers and names after CosyVoice's hifigan.py and f0_predictor.py
//! ("Copyright (c) 2024 Alibaba Inc (authors: Xiang Lyu, Kai Hu)",
//! Apache-2.0) in Chatterbox (MIT License, Copyright (c) 2025 Resemble AI),
//! written anew here. Chatterbox's own program puts a hidden mark into the
//! finished sound with another network; that network is not here.
const std = @import("std");
const gen = @import("image_gen");
const hand = @import("hand.sig");
const ears = @import("ears.sig");
const Hand = hand.Hand;
const Filter = hand.Filter;
pub const Error = hand.Error;

pub const rate = 24_000;
/// Samples of a row.
pub const frame = ears.hop;
const pitches = ears.pitches;
const wide = 512;
const steps = [_]u64{ 8, 5, 3 };
const reaches = [_]u64{ 16, 11, 7 };
const down_steps = [_]u64{ 15, 3, 1 };
const down_reaches = [_]u64{ 30, 6, 1 };
const sizes = [_]u64{ 3, 7, 11 };
const source_sizes = [_]u64{ 7, 7, 11 };
const spans = [_]u64{ 1, 3, 5 };
const tones = 9;
/// Rows made at a time, and rows around them that are made as well and left
/// out: what a sample depends on lies within 15 rows.
const piece = 200;
const around = 16;
const most = piece + 2 * around;
const pitch_piece = 1000;
const pitch_around = 5;
const bins = 2 * ears.short_bins;
const short_rows = frame / ears.short_hop;

const Turn = struct { snake: u64, w: Filter };
const Block = struct {
    turns: [spans.len][2]Turn,

    fn load(l: *hand.Loader, comptime form: []const u8, i: usize, channels: u64, size: u64) Error!Block {
        var b: Block = undefined;
        for (&b.turns, 0..) |*pair, k| for (pair, 0..) |*t, half| {
            var name: gen.weights.Name = .{};
            const kind = l.h.kind();
            t.w = try l.wound(try name.of("mel2wav." ++ form ++ ".{d}.convs{d}.{d}", .{ i, half + 1, k }), channels, channels, size, kind);
            t.snake = try l.vector(try name.of("mel2wav." ++ form ++ ".{d}.activations{d}.{d}", .{ i, half + 1, k }), ".alpha", &.{channels});
        };
        return b;
    }
    /// x[rows][channels] f32, in place.
    fn run(b: *const Block, h: *const Hand, x: u64, rows: u64) Error!void {
        const channels = b.turns[0][0].w.in;
        const n = rows * channels;
        const mark = h.d.used;
        defer h.d.used = mark;
        const y = try h.d.take(n * 4);
        const z = try h.d.take(n * 4);
        for (&b.turns, spans) |*pair, span| {
            var from = x;
            for (pair, [_]u64{ span, 1 }) |*t, apart| {
                try h.s.run(.snake, n, .{ .p = .{ from, t.snake, y, 0, 0, 0 }, .n = .{ @intCast(channels), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
                try h.slide(&t.w, y, rows, rows, .{ .before = t.w.places / 2 * apart, .apart = apart }, z);
                from = z;
            }
            try h.s.add(x, z, n);
        }
    }
};

pub const Throat = struct {
    hear: [5]Filter = undefined,
    say: Filter = .{},
    open: Filter = .{},
    ups: [3]Filter = undefined,
    downs: [3]Filter = undefined,
    source_blocks: [3]Block = undefined,
    blocks: [3][3]Block = undefined,
    close: Filter = .{},
    source: Source = .{},

    pub fn load(self: *Throat, l: *hand.Loader) Error!void {
        const kind = l.h.kind();
        const e = "mel2wav.";
        inline for (&self.hear, 0..) |*f, i| {
            f.* = try l.wound(std.fmt.comptimePrint(e ++ "f0_predictor.condnet.{d}", .{2 * i}), wide, if (i == 0) pitches else wide, 3, kind);
        }
        self.say = try l.matrix(e ++ "f0_predictor.", "classifier", true, 1, wide);
        self.open = try l.wound(e ++ "conv_pre", wide, pitches, 7, kind);
        for (&self.ups, &self.downs, &self.source_blocks, &self.blocks, 0..) |*u, *d, *s, *b, i| {
            const channels = @as(u64, wide) >> @intCast(i + 1);
            var name: gen.weights.Name = .{};
            u.* = try l.spread(try name.of(e ++ "ups.{d}", .{i}), 2 * channels, channels, reaches[i], steps[i]);
            d.* = try l.filter(try name.of(e ++ "source_downs.{d}", .{i}), "", true, channels, bins, down_reaches[i]);
            s.* = try Block.load(l, "source_resblocks", i, channels, source_sizes[i]);
            for (b, sizes, 0..) |*x, size, k| x.* = try Block.load(l, "resblocks", 3 * i + k, channels, size);
        }
        self.close = try l.wound(e ++ "conv_post", bins, wide >> 3, 7, kind);
        if (l.count) return;
        (try l.file.tensor(e ++ "m_source.l_linear.weight", &.{ 1, tones })).read(0, &self.source.w);
        (try l.file.tensor(e ++ "m_source.l_linear.bias", &.{1})).read(0, (&self.source.bias)[0..1]);
    }

    /// The voice's pitch in Hz for each row; small numbers where there is
    /// none.
    pub fn pitch(self: *const Throat, h: *const Hand, x: []const f32, out: []f32) Error!void {
        const d = h.d;
        const rows = out.len;
        std.debug.assert(x.len == rows * pitches);
        var done: usize = 0;
        while (done < rows) {
            const n: usize = @min(pitch_piece, rows - done);
            const from = done -| pitch_around;
            const to = @min(rows, done + n + pitch_around);
            const all: u64 = to - from;
            const mark = d.used;
            defer d.used = mark;
            var a = try d.take(all * wide * 4);
            var b = try d.take(all * wide * 4);
            try h.s.send(a, x[from * pitches .. to * pitches]);
            for (&self.hear) |*f| {
                try h.slide(f, a, all, all, .{ .before = 1 }, b);
                try h.bendHere(b, .elu, 0, all * wide);
                std.mem.swap(u64, &a, &b);
            }
            const S = struct {
                var got: [pitch_piece + 2 * pitch_around]f32 = undefined;
            };
            const read = try d.take(all * wide * hand.width(h.kind()));
            try h.narrow(a, all * wide, read);
            try h.apply(&self.say, read, all, 0, b, 0);
            try d.get(std.mem.sliceAsBytes(S.got[0..to - from]), b);
            for (out[done..][0..n], S.got[done - from ..][0..n]) |*y, v| y.* = @abs(v);
            done += n;
        }
    }

    pub const Tell = struct {
        context: ?*anyopaque = null,
        /// Rows made, of all.
        say: ?*const fn (*anyopaque, usize, usize) error{Cancelled}!void = null,
    };
    /// out: 480 samples for each row of x[rows][80].
    pub fn speak(self: *Throat, h: *const Hand, x: []const f32, hz: []const f32, seed: u64, tell: Tell, out: []f32) Error!void {
        const S = struct {
            var source: [most * frame]f32 = undefined;
            var sound: [most * frame]f32 = undefined;
        };
        const rows = hz.len;
        std.debug.assert(x.len == rows * pitches and out.len == rows * frame);
        self.source.begin(seed);
        var done: usize = 0;
        // The rows whose tone is there.
        var first: usize = 0;
        var end: usize = 0;
        while (done < rows) {
            // (a usize: @min alone gives the narrowest whole number that holds
            // `piece`, too narrow for the products below)
            const n: usize = @min(piece, rows - done);
            const from = done -| around;
            const to = @min(rows, done + n + around);
            std.mem.copyForwards(f32, S.source[0 .. (end - from) * frame], S.source[(from - first) * frame .. (end - first) * frame]);
            first = from;
            while (end < to) : (end += 1) self.source.row(hz[end], end, S.source[(end - first) * frame ..][0..frame]);
            const some = S.sound[0 .. (to - from) * frame];
            try self.make(h, x[from * pitches .. to * pitches], S.source[0..some.len], some);
            @memcpy(out[done * frame ..][0 .. n * frame], some[(done - from) * frame ..][0 .. n * frame]);
            done += n;
            if (tell.say) |f| try f(tell.context.?, done, rows);
        }
    }

    /// At most `most` rows and the tone below them to sound.
    pub fn make(self: *const Throat, h: *const Hand, x: []const f32, source: []const f32, out: []f32) Error!void {
        const S = struct {
            var short: [(most * short_rows + 1) * bins]f32 = undefined;
        };
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const rows: u64 = x.len / pitches;
        std.debug.assert(rows >= 1 and rows <= most and source.len == rows * frame and out.len == source.len);
        const short = S.short[0..@intCast((rows * short_rows + 1) * bins)];
        ears.shortRows(source, short);
        const tone = try d.take(short.len * 4);
        try h.s.send(tone, short);
        // Large enough for each stage: the last has 120 rows of 64 for one of
        // the picture, and a little around.
        const whole = (rows + 1) * short_rows * (wide >> 3) * 4 + 4096;
        const room = try d.take(whole);
        const one = try d.take(whole);
        const two = try d.take(whole);
        {
            const inside = d.used;
            defer d.used = inside;
            const in = try d.take(x.len * 4);
            try h.s.send(in, x);
            try h.slide(&self.open, in, rows, rows, .{ .before = 3 }, one);
        }
        var n = rows;
        var now = one;
        for (0..3) |i| {
            const up = &self.ups[i];
            const step = steps[i];
            const channels = up.out / step;
            const cut = (reaches[i] - step) / 2;
            try h.bendHere(now, .leaky, 0.1, n * up.in);
            try h.slide(up, now, n, n + 1, .{ .before = up.places - 1 }, room);
            n *= step;
            var made = room + cut * channels * 4;
            if (i == 2) {
                // One more row, so that there are as many as short transforms:
                // the second again before the first.
                made -= channels * 4;
                try h.s.copy(made + 2 * channels * 4, made, channels);
                n += 1;
            }
            const values = n * channels;
            try h.slide(&self.downs[i], tone, rows * short_rows + 1, n, .{ .before = (down_reaches[i] - down_steps[i]) / 2, .stride = down_steps[i] }, one);
            try self.source_blocks[i].run(h, one, n);
            try h.s.add(made, one, values);
            // The mean of three blocks beside each other.
            for (&self.blocks[i], 0..) |*b, k| {
                const to = if (k == 0) one else two;
                try h.s.copy(made, to, values);
                try b.run(h, to, n);
                if (k != 0) try h.s.add(one, two, values);
            }
            try h.bend(one, .none, 0, 1.0 / 3.0, values, .f32, one);
            now = one;
            try d.breathe();
        }
        try h.bendHere(now, .leaky, 0.01, n * (wide >> 3));
        try h.slide(&self.close, now, n, n, .{ .before = 3 }, two);
        try d.get(std.mem.sliceAsBytes(short), two);
        ears.shortSound(short, out);
    }
};

/// The voice's tone with eight overtones, or a hiss where it has none, as
/// one signal.
pub const Source = struct {
    w: [tones]f32 = @splat(0),
    bias: f32 = 0,
    /// Where each tone began, in radians.
    begins: [tones]f32 = @splat(0),
    /// How far the lowest has come, in turns.
    at: f64 = 0,
    seed: u64 = 0,
    hiss: bool = true,

    pub fn begin(s: *Source, seed: u64) void {
        s.seed = seed;
        s.at = 0;
        var random: std.Random.DefaultPrng = .init(seed ^ 0x746f6e65);
        for (s.begins[1..]) |*x| x.* = (random.random().float(f32) * 2 - 1) * std.math.pi;
        s.begins[0] = 0;
    }
    /// The same pitch for a whole row, the number of which chooses the hiss.
    pub fn row(s: *Source, hz: f32, number: usize, out: *[frame]f32) void {
        var hiss: [frame]f32 = @splat(0);
        const sung = hz > 10;
        // Each tone has its own noise; their sum is noise again, as loud as
        // the weights are long.
        var length: f32 = 0;
        for (s.w) |w| length += w * w;
        const loud = @sqrt(length) * @as(f32, if (sung) 0.003 else 0.1 / 3.0);
        if (s.hiss) gen.schedule.noise(s.seed +% 0x9e3779b97f4a7c15 *% (@as(u64, number) + 1), &hiss);
        const step = @as(f64, hz) / rate;
        for (out, hiss) |*x, n| {
            // (the turns of an overtone are whole where the lowest one's are)
            s.at = @mod(s.at + step, 1);
            var sum = s.bias + loud * n;
            if (sung) for (s.w, s.begins, 1..) |w, b, i| {
                const angle: f32 = @floatCast(std.math.tau * @mod(s.at * @as(f64, @floatFromInt(i)), 1));
                sum += 0.1 * w * @sin(angle + b);
            };
            x.* = std.math.tanh(sum);
        }
    }
};

/// The pitch in the middle of all rows that have one, 0: none has.
/// `room` is as long as `hz`.
pub fn middle(hz: []const f32, room: []f32) f32 {
    var n: usize = 0;
    for (hz) |x| if (x > 50) {
        room[n] = x;
        n += 1;
    };
    // (a hum here and there is no voice)
    if (n < 10) return 0;
    std.mem.sortUnstable(f32, room[0..n], {}, std.sort.asc(f32));
    return room[n / 2];
}

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

test "voices: a piece takes in all that its middle depends on" {
    // Rows of the picture that lie between a sample and what it hears: one
    // convolution and three stages, each with its step up and its widest
    // blocks, source blocks before them.
    var far: f64 = 3;
    var each: f64 = 1;
    for (steps, reaches, source_sizes, 0..) |step, reach, size, i| {
        far += @as(f64, @floatFromInt((reach + step - 1) / step)) / each;
        each *= @floatFromInt(step);
        var most_of: u64 = 0;
        for (spans) |s| most_of += (sizes[2] - 1) / 2 * (s + 1);
        // The last stage's source block adds nothing to what comes before.
        if (i == 0) for (spans) |s| {
            most_of += (size - 1) / 2 * (s + 1);
        };
        far += @as(f64, @floatFromInt(most_of)) / each;
    }
    // The tone reaches it by the first stage's source block instead of the
    // first convolution and step: counted twice here, so this is a bound.
    try testing.expect(far - 5 <= around);
}

test "voices: the tone has the asked pitch and goes on over rows" {
    var s: Source = .{ .hiss = false };
    s.w[0] = 1;
    s.begin(3);
    var x: [4 * frame]f32 = undefined;
    for (0..4) |i| s.row(100, i, x[i * frame ..][0..frame]);
    // tanh(0.1 sin(2 pi 100 (i + 1) / 24000))
    for (x, 1..) |v, i| {
        const angle = std.math.tau * 100 * @as(f64, @floatFromInt(i)) / rate;
        try testing.expectApproxEqAbs(@as(f32, @floatCast(std.math.tanh(0.1 * @sin(angle)))), v, 1e-5);
    }
}

test "voices: a spread out convolution is the product with its filter" {
    // y[t] = sum over rows r of x[r] * w[t - r * step], less `cut` at each end.
    const h = try hand.Bench.hand();
    const rows = 6;
    const step = 5;
    const size = 11;
    const back = (size + step - 1) / step;
    var x: [rows]f32 = undefined;
    var w: [size]f32 = undefined;
    gen.schedule.noise(4, &x);
    gen.schedule.noise(5, &w);
    var laid: [step * back]f32 = undefined;
    for (0..step) |u| for (0..back) |r| {
        const j = u + (back - 1 - r) * step;
        laid[u * back + r] = if (j < size) w[j] else 0;
    };
    const f: Filter = .{ .w = try hand.Bench.send(&laid), .in = 1, .out = step, .places = back };
    const to = try h.d.take((rows + 1) * step * 4);
    try h.slide(&f, try hand.Bench.send(&x), rows, rows + 1, .{ .before = back - 1 }, to);
    var got: [(rows + 1) * step]f32 = undefined;
    try hand.Bench.get(&got, to);
    for (got, 0..) |v, t| {
        var y: f32 = 0;
        for (0..rows) |r| if (t >= r * step and t - r * step < size) {
            y += x[r] * w[t - r * step];
        };
        try testing.expectApproxEqAbs(y, v, 1e-5);
    }
}

test "voices: the pitch in the middle" {
    var room: [40]f32 = undefined;
    var hz: [40]f32 = @splat(3);
    try testing.expectEqual(@as(f32, 0), middle(&hz, &room));
    for (hz[5..26], 100..) |*x, v| x.* = @floatFromInt(v);
    try testing.expectEqual(@as(f32, 110), middle(&hz, &room));
}
