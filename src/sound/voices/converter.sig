//! A recording in another voice: the files, the memory, and the way through
//! the networks.
//!
//!   the voice     ears -> its rows, its numbers (listener), who it is
//!                 (likeness): what the painter goes on from
//!   the recording ears -> listener -> reader -> painter -> throat
//!
//! The words are not known here; the listener's numbers say what is heard,
//! in any language. After Chatterbox's vc.py and s3gen.py (MIT License,
//! Copyright (c) 2025 Resemble AI). Its own program takes a recording of any
//! length in one go; here a long one is painted in pieces, each of which
//! goes on from the last two seconds of the one before.
//!
//! Instead of a recording's voice it can take one that nobody has: nobody.sig.
const std = @import("std");
const gen = @import("image_gen");
const sound_in = @import("sound_in");
const hand = @import("hand.sig");
pub const ears = @import("ears.sig");
pub const listener = @import("listener.sig");
pub const likeness = @import("likeness.sig");
pub const flow = @import("flow.sig");
pub const throat = @import("throat.sig");
pub const nobody = @import("nobody.sig");
pub const Hand = hand.Hand;
const Device = gen.device.Device;
const Card = gen.device.Card;
const Pool = @import("task_pool").Pool;
const pitches = ears.pitches;

pub const Error = hand.Error;
pub const rate = throat.rate;
/// Samples of sound for each of the listener's numbers, at 24 and 16 kHz.
pub const frame_out = flow.rows_each * throat.frame;
pub const frame_in = listener.rows_each * ears.listener_hop;
/// Of the voice's recording at most ten seconds are used, as its makers do.
pub const max_voice = 10 * listener.per_second;
pub const min_voice = listener.per_second;
pub const max_seconds = 1800;
pub const max_frames = max_seconds * listener.per_second;

/// Numbers of the last piece that are read again before the next.
const again = 50;
/// The listener's windows, and what is dropped where two meet: 26 seconds
/// further each time, two seconds from each side.
const window_step = 2600;
const window_drop = 50;
/// What lies around a window for its first and last row.
const margin = 200;

/// Memory for the numbers on the way. The most is taken by the reader's
/// attention over 1536 rows: 8 heads of scores in f32, 75 MB, the same once
/// more for the products (half of it on the card), and about 40 MB beside; on
/// the processor by the painter, whose attention there keeps all scores.
/// voices_check prints how much was in use.
const work_card = 192 << 20;
const work_processor = 320 << 20;

pub const Phase = enum { load, tell, listen, paint, speak };
pub const Watch = struct {
    context: *anyopaque,
    say: *const fn (*anyopaque, Phase, done: u64, total: u64) error{Cancelled}!void,
};

/// Whose voice the result has. Without a recording (`n` 0) the painter goes by
/// the colour alone, as it did in half of its lessons (CosyVoice's flow.py
/// leaves the rows of the voice out every second time).
pub const Voice = struct {
    /// Rows of its recording, two for each number.
    rows: [max_voice * flow.rows_each * pitches]f32 = undefined,
    numbers: [max_voice]u16 = undefined,
    n: usize = 0,
    colour: [pitches]f32 = undefined,
    likeness: [likeness.values]f32 = undefined,
};

pub const Ask = struct {
    guidance: f32 = 0.7,
    /// See `flow.Painter.Ask`.
    similarity: f32 = 1,
    clarity: f32 = 1,
    /// How long the result is, in lengths of the recording: least_length to
    /// most_length.
    length: f64 = 1,
    steps: usize = 10,
    seed: u64 = 0,
};

pub const least_length = 0.5;
pub const most_length = 2;
/// Rows of so many numbers.
pub fn rowsOf(numbers: usize, length: f64) usize {
    return @intFromFloat(@round(@as(f64, @floatFromInt(numbers * flow.rows_each)) * length));
}

pub const Converter = struct {
    file: hand.File = undefined,
    bytes: []const u8 = &.{},
    device: Device = undefined,
    hand: Hand = undefined,
    /// Memory for all of it.
    whole: u64 = 0,
    /// Of it, for a network that works on the same device (speech.sig).
    more: u64 = 0,
    /// The size of that network's file, for the bar while loading.
    more_bytes: u64 = 0,
    listener: listener.Listener = .{},
    likeness: likeness.Likeness = .{},
    colour: flow.Voice = .{},
    reader: flow.Reader = .{},
    painter: flow.Painter = .{},
    throat: throat.Throat = .{},
    filters: [ears.listener_pitches * 201]f32 = undefined,

    /// Before all else. The bytes stay where they are while it is used.
    pub fn read(self: *Converter, bytes: []const u8) Error!void {
        gen.weights.file_name = "s3gen.safetensors";
        self.bytes = bytes;
        try self.file.open(bytes);
        (try self.file.tensor("tokenizer._mel_filters", &.{ ears.listener_pitches, 201 })).read(0, &self.filters);
    }
    pub fn need(self: *Converter, pool: *Pool, on_card: bool) Error!u64 {
        var dry: Device = .{ .pool = pool, .base = 4096, .size = 1 << 50 };
        dry.operand = if (on_card) .f16 else .f32;
        const h: Hand = .{ .d = &dry, .s = undefined };
        var l: hand.Loader = .{ .h = &h, .file = &self.file, .count = true };
        try self.bring(&l);
        return dry.used + self.more + @as(u64, if (on_card) work_card else work_processor);
    }
    fn bring(self: *Converter, l: *hand.Loader) Error!void {
        try self.listener.load(l);
        try self.likeness.load(l);
        try self.colour.load(l);
        try self.reader.load(l);
        try self.painter.load(l);
        try self.throat.load(l);
    }

    /// Takes the memory and brings the networks there. `memory`: for work
    /// without a card. After an error nothing stays.
    pub fn begin(self: *Converter, pool: *Pool, card: ?*Card, memory: []align(4096) u8, watch: ?Watch, stop: @FieldType(Device, "stop")) Error!void {
        self.whole = try self.need(pool, card != null);
        self.device = if (card) |c| try Device.onCard(pool, c, self.whole) else .onProcessor(pool, memory);
        errdefer self.device.close();
        self.device.stop = stop;
        try self.hand.open(&self.device);
        errdefer self.hand.close();
        var tell: Loading = .{ .watch = watch, .total = (self.bytes.len + self.more_bytes) / 4 };
        var l: hand.Loader = .{ .h = &self.hand, .file = &self.file, .context = &tell, .say = &Loading.say };
        try self.bring(&l);
        try self.device.breathe();
    }
    const Loading = struct {
        watch: ?Watch,
        total: u64,
        fn say(raw: *anyopaque, values: u64) error{Cancelled}!void {
            const t: *Loading = @ptrCast(@alignCast(raw));
            if (t.watch) |w| try w.say(w.context, .load, @min(values, t.total), t.total);
        }
    };
    /// Before the card is closed.
    pub fn end(self: *Converter) void {
        self.hand.close();
        self.device.close();
    }

    /// `high` and `low` are the same recording at 24 and 16 kHz: `n` frames
    /// of 40 ms, between min_voice and max_voice.
    pub fn learn(self: *Converter, high: []const f32, low: []const f32, v: *Voice) Error!void {
        const n = high.len / frame_out;
        std.debug.assert(n >= min_voice and n <= max_voice and high.len == n * frame_out and low.len == n * frame_in);
        v.n = n;
        ears.painterRows(self.device.pool, high, v.rows[0 .. n * flow.rows_each * pitches]);
        try self.who(low, &v.likeness);
        self.colour.of(&v.likeness, &v.colour);
        const Whole = struct {
            x: []const f32,
            pub fn read(w: *@This(), start: usize, out: []f32) void {
                @memcpy(out, w.x[start..][0..out.len]);
            }
        };
        var whole: Whole = .{ .x = low };
        const got = try self.listen(&whole, low.len, null, &v.numbers);
        std.debug.assert(got.len == n);
    }

    /// Who speaks: up to ten seconds at 16 kHz, at least a fifth of one.
    pub fn who(self: *Converter, low: []const f32, out: *[likeness.values]f32) Error!void {
        const S = struct {
            var rows: [likeness.most_rows * pitches]f32 = undefined;
        };
        const rows = S.rows[0 .. ears.likenessCount(low.len) * pitches];
        ears.likenessRows(self.device.pool, low, rows);
        try self.likeness.know(&self.hand, rows, out);
    }
    /// A voice that nobody has, far from `from`. Draws are counted from
    /// `first`; returns the one that was taken.
    pub fn makeUp(self: *const Converter, seed: u64, from: *const [likeness.values]f32, first: usize, v: *Voice) usize {
        v.n = 0;
        const taken = nobody.away(seed, from, first, &v.likeness);
        self.colour.of(&v.likeness, &v.colour);
        return taken;
    }

    /// Numbers a recording of so many samples at 16 kHz gives.
    pub fn framesOf(samples: usize) usize {
        return listener.Listener.count(samples / ears.listener_hop);
    }
    /// `source.read(start, out)` gives samples at 16 kHz of 0..samples.
    pub fn listen(self: *Converter, source: anytype, samples: usize, watch: ?Watch, out: []u16) Error![]u16 {
        const S = struct {
            var near: [listener.most_rows * ears.listener_hop + 2 * margin]f32 = undefined;
            var rows: [listener.most_rows * ears.listener_pitches]f32 = undefined;
            var raw: [listener.most * 8]f32 = undefined;
            var some: [listener.most]u16 = undefined;
        };
        const Near = struct {
            x: []const f32,
            first: usize,
            pub fn at(w: @This(), i: usize) f32 {
                return w.x[i - w.first];
            }
        };
        const all = samples / ears.listener_hop;
        const n = framesOf(samples);
        std.debug.assert(all != 0 and n <= out.len);
        // The loudest place of all of it first: every row is set against it.
        var loudest: f32 = -10;
        for (0..2) |round| {
            var window: usize = 0;
            while (true) : (window += 1) {
                const from = window * window_step;
                const to = @min(all, from + listener.most_rows);
                const last = to == all;
                const first = (from * ears.listener_hop) -| margin;
                const end_ = @min(samples, to * ears.listener_hop + margin);
                const near = S.near[0 .. end_ - first];
                source.read(first, near);
                const rows = S.rows[0 .. (to - from) * ears.listener_pitches];
                ears.listenerRows(self.device.pool, Near{ .x = near, .first = first }, samples, from * ears.listener_hop, &self.filters, rows);
                if (round == 0) {
                    for (rows) |x| loudest = @max(loudest, x);
                    // (asks whether to stop)
                    try self.device.breathe();
                } else {
                    ears.listenerScale(rows, loudest);
                    const got = try self.listener.hear(&self.hand, rows, &S.raw, &S.some);
                    const cut: usize = if (window == 0) 0 else window_drop;
                    const kept = if (last) got.len else window_step / listener.rows_each + window_drop;
                    @memcpy(out[from / listener.rows_each + cut ..][0 .. kept - cut], got[cut..kept]);
                    if (watch) |w| try w.say(w.context, .listen, to, all);
                }
                if (last) break;
            }
        }
        return out[0..n];
    }

    /// Rows of the voice saying what the numbers say: two for each, or as many
    /// as `rowsOf` says for another length.
    pub fn paint(self: *Converter, v: *const Voice, numbers: []const u16, a: *const Ask, watch: ?Watch, out: []f32) Error!void {
        const per = flow.rows_each * pitches;
        const S = struct {
            var read: [flow.most]u16 = undefined;
            var rough: [flow.most_rows * pitches]f32 = undefined;
            var wide: [flow.most_rows * pitches]f32 = undefined;
            var there: [flow.most_rows * pitches]f32 = undefined;
            var x: [flow.most_rows * pitches]f32 = undefined;
        };
        std.debug.assert(out.len == rowsOf(numbers.len, a.length) * pitches);
        var plain: [pitches]f32 = undefined;
        self.colour.middle(&nobody.mean(), &plain);
        const d = &self.device;
        var tell: Painting = .{ .watch = watch, .steps = a.steps, .total = pieces(v.n, numbers.len, a.length) * a.steps };
        @memcpy(S.read[0..v.n], v.numbers[0..v.n]);
        @memcpy(S.there[0 .. v.n * per], v.rows[0 .. v.n * per]);
        var done: usize = 0;
        var number: usize = 0;
        while (done < numbers.len) : (number += 1) {
            const p = pieceAt(v.n, done, numbers.len, a.length);
            const before = v.n + p.old;
            const n = before + p.new;
            // The same places in the result, whose rows may lie closer
            // together or further apart than those of the numbers.
            const own = v.n * flow.rows_each;
            const start = rowsOf(done - p.old, a.length);
            const now = rowsOf(done, a.length);
            const end_ = rowsOf(done + p.new, a.length);
            const there = own + now - start;
            const rows = own + end_ - start;
            @memcpy(S.read[v.n..][0 .. p.old + p.new + p.ahead], numbers[done - p.old ..][0 .. p.old + p.new + p.ahead]);
            @memcpy(S.there[own * pitches .. there * pitches], out[start * pitches .. now * pitches]);
            const mark = d.used;
            defer d.used = mark;
            {
                const inside = d.used;
                defer d.used = inside;
                const rough = try d.take(n * per * 4);
                try self.reader.read(&self.hand, S.read[0 .. n + p.ahead], p.ahead, rough);
                try d.get(std.mem.sliceAsBytes(S.rough[0 .. n * per]), rough);
            }
            var basis: []const f32 = S.rough[0 .. n * per];
            if (a.length != 1) {
                @memcpy(S.wide[0 .. own * pitches], basis[0 .. own * pitches]);
                stretch(basis[own * pitches ..], (done - p.old) * flow.rows_each, a.length, start, S.wide[own * pitches .. rows * pitches]);
                basis = S.wide[0 .. rows * pitches];
            }
            const x = S.x[0 .. rows * pitches];
            gen.schedule.noise(a.seed +% number *% 0x9e3779b97f4a7c15, x);
            tell.before = number * a.steps;
            try self.painter.paint(&self.hand, &.{
                .rough = basis,
                .voice = &v.colour,
                .there = S.there[0 .. there * pitches],
                .guidance = a.guidance,
                .similarity = a.similarity,
                .clarity = a.clarity,
                .plain = &plain,
                .steps = a.steps,
                .context = &tell,
                .say = &Painting.say,
            }, x);
            @memcpy(out[now * pitches .. end_ * pitches], x[there * pitches ..]);
            done += p.new;
        }
    }
    const Painting = struct {
        watch: ?Watch,
        steps: usize,
        total: usize,
        before: usize = 0,
        fn say(raw: *anyopaque, step: usize) error{Cancelled}!void {
            const t: *Painting = @ptrCast(@alignCast(raw));
            if (t.watch) |w| try w.say(w.context, .paint, t.before + step, t.total);
        }
    };

    /// Pitch in Hz for each row.
    pub fn pitch(self: *Converter, rows: []const f32, out: []f32) Error!void {
        return self.throat.pitch(&self.hand, rows, out);
    }
    /// 480 samples for each row.
    pub fn speak(self: *Converter, rows: []const f32, hz: []const f32, seed: u64, watch: ?Watch, out: []f32) Error!void {
        var tell: Speaking = .{ .watch = watch };
        try self.throat.speak(&self.hand, rows, hz, seed, .{ .context = &tell, .say = &Speaking.say }, out);
        // The voice's own recording can be heard for a moment at the start:
        // 20 ms of silence, then it comes in over 20 more.
        const part = rate / 50;
        @memset(out[0..@min(part, out.len)], 0);
        if (out.len > 2 * part) for (out[part .. 2 * part], 0..) |*x, i| {
            x.* *= (1 - @cos(@as(f32, @floatFromInt(i)) / (part - 1) * std.math.pi)) / 2;
        };
    }
    const Speaking = struct {
        watch: ?Watch,
        fn say(raw: *anyopaque, done: usize, total: usize) error{Cancelled}!void {
            const t: *Speaking = @ptrCast(@alignCast(raw));
            if (t.watch) |w| try w.say(w.context, .speak, done, total);
        }
    };
};

const Piece = struct { old: usize, new: usize, ahead: usize };
/// What is painted next when `done` of `all` numbers are.
fn pieceAt(voice: usize, done: usize, all: usize, length: f64) Piece {
    const old: usize = @min(again, done);
    const left = all - done;
    // Room for numbers that are read, and for rows that are painted.
    const read = flow.most - voice - old;
    const free: f64 = @floatFromInt(flow.most_rows - voice * flow.rows_each);
    var painted = @as(usize, @intFromFloat(@floor(free / (flow.rows_each * length)))) - old;
    while (voice * flow.rows_each + rowsOf(done + painted, length) - rowsOf(done - old, length) > flow.most_rows) painted -= 1;
    if (left <= @min(read, painted)) return .{ .old = old, .new = left, .ahead = 0 };
    const new = @min(read - flow.ahead, painted);
    return .{ .old = old, .new = new, .ahead = @min(flow.ahead, left - new) };
}
fn pieces(voice: usize, all: usize, length: f64) usize {
    var n: usize = 0;
    var done: usize = 0;
    while (done < all) : (n += 1) done += pieceAt(voice, done, all, length).new;
    return n;
}
/// Rows closer together or further apart: out begins with row `start` of the
/// result, in with row `first` of the source. Between two rows a straight
/// line. The painter makes the sound of it anew, so the pitch stays.
fn stretch(in: []const f32, first: usize, length: f64, start: usize, out: []f32) void {
    const last: f64 = @floatFromInt(in.len / pitches - 1);
    for (0..out.len / pitches) |r| {
        const place = (@as(f64, @floatFromInt(start + r)) + 0.5) / length - 0.5 - @as(f64, @floatFromInt(first));
        const near = std.math.clamp(place, 0, last);
        const low: usize = @intFromFloat(@floor(near));
        const high: usize = @min(low + 1, in.len / pitches - 1);
        const k: f32 = @floatCast(near - @floor(near));
        for (out[r * pitches ..][0..pitches], in[low * pitches ..][0..pitches], in[high * pitches ..][0..pitches]) |*y, a, b| y.* = a + k * (b - a);
    }
}

test "voices: pieces take all of a recording, each with a look ahead but the last" {
    const t = std.testing;
    for ([_]usize{ 1, 400, 518, 519, 520, 1000, max_frames }) |all| for ([_]usize{ 0, min_voice, max_voice }) |voice| for ([_]f64{ 1, least_length, 0.77, 1.35, most_length }) |length| {
        var done: usize = 0;
        while (done < all) {
            const p = pieceAt(voice, done, all, length);
            try t.expect(p.new > 0 and voice + p.old + p.new + p.ahead <= flow.most);
            try t.expect(voice * flow.rows_each + rowsOf(done + p.new, length) - rowsOf(done - p.old, length) <= flow.most_rows);
            try t.expect(done + p.new + p.ahead <= all and (done + p.new == all) == (p.ahead == 0));
            done += p.new;
        }
        try t.expectEqual(all, done);
    };
    try t.expectEqual(@as(usize, 1), pieces(250, 518, 1));
    try t.expectEqual(@as(usize, 2), pieces(250, 519, 1));
}

test "voices: another length keeps the order and the ends, and meets where pieces do" {
    const t = std.testing;
    const S = struct {
        var in: [40 * pitches]f32 = undefined;
        var whole: [80 * pitches]f32 = undefined;
        var part: [80 * pitches]f32 = undefined;
    };
    // Each row holds its own number.
    for (0..40) |r| @memset(S.in[r * pitches ..][0..pitches], @floatFromInt(r));
    stretch(&S.in, 0, 1, 0, S.whole[0..S.in.len]);
    try t.expectEqualSlices(f32, &S.in, S.whole[0..S.in.len]);
    for ([_]f64{ 0.5, 1.3, 2 }) |length| {
        const n = rowsOf(20, length);
        const whole = S.whole[0 .. n * pitches];
        stretch(&S.in, 0, length, 0, whole);
        for (0..n) |r| {
            const want = std.math.clamp((@as(f64, @floatFromInt(r)) + 0.5) / length - 0.5, 0, 39);
            try t.expectApproxEqAbs(@as(f32, @floatCast(want)), whole[r * pitches + 7], 1e-4);
        }
        // From number 10 on alone: the same but for its first rows, which
        // would look at what lies before.
        const start = rowsOf(10, length);
        const part = S.part[0 .. (n - start) * pitches];
        stretch(S.in[20 * pitches ..], 20, length, start, part);
        for (part[2 * pitches ..], whole[(start + 2) * pitches ..]) |a, b| try t.expectApproxEqAbs(b, a, 1e-4);
    }
}

test "voices: the listener's windows meet without a gap" {
    const t = std.testing;
    for ([_]usize{ 1, 2999, 3000, 3001, 5600, 5601, 180_000 }) |all| {
        const n = listener.Listener.count(all);
        var next: usize = 0;
        var window: usize = 0;
        while (true) : (window += 1) {
            const from = window * window_step;
            const to = @min(all, from + listener.most_rows);
            const got = listener.Listener.count(to - from);
            const cut: usize = if (window == 0) 0 else window_drop;
            const kept = if (to == all) got else window_step / listener.rows_each + window_drop;
            try t.expect(kept <= got and cut < kept);
            try t.expectEqual(next, from / listener.rows_each + cut);
            next = from / listener.rows_each + kept;
            if (to == all) break;
        }
        try t.expectEqual(n, next);
    }
}
