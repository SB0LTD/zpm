//! A recording in the voice of a file made with RVC: the files, the memory,
//! and the way through the networks.
//!
//!   recording -> what is said (said) -> mixed with rows of the voice (index)
//!             -> how high (../singing/pitch.sig)
//!   both -> way -> throat -> sound at the voice's own rate -> as loud as
//!   the recording was
//!
//! After RVC's infer/vc/pipeline.py (MIT License, Copyright (c) 2023
//! liujing04, 源文雨, Ftps), written anew here. Other than there: a recording
//! is made in pieces of at most 28 seconds with a second around each, cut
//! where it is quietest and blended over a hundredth of a second; the tone
//! goes on from piece to piece; the pitch is found with RMVPE, as in all of
//! RVC's releases, while its newest program takes another network.
const std = @import("std");
const gen = @import("image_gen");
const hand = @import("../voices/hand.sig");
const torch = @import("../singing/files.sig");
const pitch = @import("../singing/pitch.sig");
pub const files = @import("files.sig");
pub const said = @import("said.sig");
pub const way = @import("way.sig");
pub const throat = @import("throat.sig");
pub const index = @import("index.sig");
const Device = gen.device.Device;
const Card = gen.device.Card;
const Pool = @import("task_pool").Pool;

pub const Error = hand.Error || error{
    /// What came out is no sound.
    NotSound,
};
/// Of what goes in.
pub const rate = 16_000;
/// Rows a second, and samples of one.
pub const per_second = 100;
pub const frame = rate / per_second;
pub const max_seconds = 600;
pub const max_rows = max_seconds * per_second;
pub const max_rate = throat.max_hop * per_second;
/// Rows of a piece, and around it on each side.
const longest = way.max_rows - 2 * around;
const shortest = 1800;
const around = per_second;
const max_pieces = max_rows / shortest + 2;

pub const said_name = "content-vec-best.bin";
pub const pitch_name = "rmvpe.pt";
pub const Files = struct { said: []const u8, pitch: []const u8 };
/// `load` counts values of the files, `listen` seconds, `change` pieces.
pub const Phase = enum { load, listen, change };
pub const Watch = struct {
    context: *anyopaque,
    say: *const fn (*anyopaque, Phase, done: u64, total: u64) error{Cancelled}!void,
};
pub const Ask = struct {
    /// Half tones up.
    shift: f32 = 0,
    /// How much of what is said is taken from the voice's index.
    blend: f32 = 0,
    /// How much of that a row without a tone gets: 0.5 leaves it alone.
    protect: f32 = 0.33,
    /// 0: as loud as the recording at each moment, 1: as it comes out.
    envelope: f32 = 0.25,
    seed: u64 = 0,
};
pub const Piece = struct { start: usize, end: usize };

/// Large: keep it static. `read` and `begin` set all of it up.
pub const Changer = struct {
    said_file: hand.File = undefined,
    pitch_file: hand.File = undefined,
    voice_file: hand.File = undefined,
    said_names: files.Names = undefined,
    voice_names: files.Names = undefined,
    said: said.Said = .{},
    pitch: pitch.Pitch = .{},
    way: way.Way = .{},
    throat: throat.Throat = .{},
    device: Device = undefined,
    hand: hand.Hand = undefined,
    /// Of the voice that is loaded; null: none is.
    form: ?files.Form = null,
    whole: u64 = 0,
    values: u64 = 0,
    /// What stays on the device without a voice.
    base: u64 = 0,

    const S = struct {
        var fine: [max_rows + 1]f32 = undefined;
        var hz: [max_rows]f32 = undefined;
        var turns: [max_rows]f64 = undefined;
        var pieces: [max_pieces]Piece = undefined;
        var x: [way.max_rows * frame]f32 = undefined;
        var tones: [way.max_rows]throat.Tone = undefined;
        var plain: [said.max_rows * said.wide]f32 = undefined;
        var mixed: [said.max_rows * said.wide]f32 = undefined;
        var rows: [way.max_rows * said.wide]f32 = undefined;
        var steps: [way.max_rows]u8 = undefined;
        var mean: [way.max_rows * way.wide]f32 = undefined;
        var spread: [way.max_rows * way.wide]f32 = undefined;
        var sound: [(longest + 1) * throat.max_hop]f32 = undefined;
    };

    /// Before all else. The bytes stay where they are while it is used.
    pub fn read(self: *Changer, f: Files) Error!void {
        self.form = null;
        gen.weights.file_name = said_name;
        try files.open(f.said, &self.said_names, &self.said_file);
        gen.weights.file_name = pitch_name;
        try torch.open(f.pitch, &self.pitch_file);
        self.values = f.said.len / 4 + f.pitch.len / 2;
    }
    /// Memory for the networks, for the largest voice and for a piece.
    pub fn need(self: *Changer, pool: *Pool, on_card: bool) Error!u64 {
        var dry: Device = .{ .pool = pool, .base = 4096, .size = 1 << 50 };
        dry.operand = if (on_card) .f16 else .f32;
        const h: hand.Hand = .{ .d = &dry, .s = undefined };
        try self.bring(&h, null);
        const base = dry.used;
        var top: u64 = base;
        for (files.known) |k| {
            dry.used = base;
            var form: files.Form = .{ .said = said.wide, .pitched = true, .stages = k.steps.len, .steps = @splat(1), .reaches = @splat(4), .speakers = 1 };
            @memcpy(form.steps[0..k.steps.len], k.steps);
            // (the first two filters are the long ones, at most 24 places)
            form.reaches[0] = 24;
            form.reaches[1] = 20;
            var l: hand.Loader = .{ .h = &h, .file = &self.said_file, .count = true };
            try self.way.load(&l, &form);
            try self.throat.load(&l, &form);
            top = @max(top, dry.used);
        }
        // One stage works at a time.
        var work: u64 = hand.Loader.room;
        for ([_]u64{ pitch.Pitch.need(), said.Said.need(), way.Way.need(), throat.Throat.need() }) |x| work = @max(work, x);
        return top + work;
    }
    fn bring(self: *Changer, h: *const hand.Hand, tell: ?*Loading) Error!void {
        var l: hand.Loader = .{ .h = h, .file = &self.said_file, .count = tell == null };
        if (tell) |t| {
            l.context = t;
            l.say = &Loading.say;
        }
        gen.weights.file_name = said_name;
        try self.said.load(&l);
        gen.weights.file_name = pitch_name;
        l.file = &self.pitch_file;
        try self.pitch.load(&l);
    }

    /// Takes the memory and brings the networks there. `memory`: for work
    /// without a card. After an error nothing stays.
    pub fn begin(self: *Changer, pool: *Pool, card: ?*Card, memory: []align(4096) u8, watch: ?Watch, stop: @FieldType(Device, "stop")) Error!void {
        self.whole = try self.need(pool, card != null);
        self.device = if (card) |c| try Device.onCard(pool, c, self.whole) else .onProcessor(pool, memory);
        errdefer self.device.close();
        self.device.stop = stop;
        try self.hand.open(&self.device);
        errdefer self.hand.close();
        var tell: Loading = .{ .watch = watch, .total = self.values };
        try self.bring(&self.hand, &tell);
        try self.device.breathe();
        self.base = self.device.used;
        self.form = null;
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
    pub fn end(self: *Changer) void {
        self.form = null;
        self.hand.close();
        self.device.close();
    }

    /// The voice that speaks from now on, instead of the one before. The
    /// bytes stay where they are while it is used. After an error there is
    /// none.
    pub fn voice(self: *Changer, bytes: []const u8) Error!void {
        self.form = null;
        self.device.used = self.base;
        try files.open(bytes, &self.voice_names, &self.voice_file);
        const form = try files.formOf(&self.voice_file, torch.rate());
        var l: hand.Loader = .{ .h = &self.hand, .file = &self.voice_file };
        errdefer self.device.used = self.base;
        try self.way.load(&l, &form);
        try self.throat.load(&l, &form);
        try self.device.breathe();
        self.form = form;
    }
    /// One of the speakers of the voice's file.
    pub fn speaker(self: *Changer, which: u64) Error!void {
        const form = self.form.?;
        std.debug.assert(which < form.speakers);
        var who: [way.own]f32 = undefined;
        (try self.voice_file.tensor("emb_g.weight", &.{ form.speakers, way.own })).read(which * way.own, &who);
        try self.way.speaker(&self.hand, &self.voice_file, &who);
        try self.throat.speaker(&self.hand, &self.voice_file, &who);
    }

    /// Rows for so many samples at 16 kHz.
    pub fn count(samples: usize) usize {
        return (samples + frame - 1) / frame;
    }
    /// Numbers of `room` for so many.
    pub fn roomFor(samples: usize) usize {
        return pitch.Pitch.roomFor(samples);
    }
    /// x at 16 kHz, which is changed; `out`: hop samples for each of its
    /// rows. `rows_like`: the voice's index, whose width is the voice's.
    /// Returns the pieces it was made in.
    pub fn change(self: *Changer, a: *const Ask, x: []f32, room: []f32, rows_like: ?*const index.Index, watch: ?Watch, out: []f32) Error!usize {
        const form = self.form.?;
        const hop: usize = @intCast(form.hop());
        const n = count(x.len);
        std.debug.assert(x.len > 100 and n <= max_rows and out.len == n * hop);
        level(x, 0.95);
        clear(x);
        const hz = S.hz[0..n];
        if (form.pitched) {
            var listening: Listening = .{ .watch = watch };
            const fine = S.fine[0..pitch.Pitch.count(x.len)];
            try self.pitch.hear(&self.hand, x, room, .{ .context = &listening, .say = &Listening.say }, fine);
            const by = std.math.pow(f32, 2, a.shift / 12);
            for (hz, 0..) |*v, i| v.* = if (i < fine.len) fine[i] * by else 0;
        } else @memset(hz, 0);
        // How far the tone has come at each row, so that pieces agree.
        var turns: f64 = 0;
        for (hz, S.turns[0..n]) |v, *t| {
            t.* = turns;
            turns = @mod(turns + @as(f64, v) / per_second, 1);
        }
        const pieces = cut(x, n, &S.pieces);
        for (pieces, 0..) |p, i| {
            if (watch) |w| try w.say(w.context, .change, i, pieces.len);
            try self.one(a, x, n, p, rows_like, out);
        }
        for (out) |v| if (!std.math.isFinite(v)) return error.NotSound;
        if (a.envelope < 1) louden(x, out, hop, a.envelope);
        level(out, 0.99);
        if (watch) |w| try w.say(w.context, .change, pieces.len, pieces.len);
        return pieces.len;
    }
    const Listening = struct {
        watch: ?Watch,
        fn say(raw: *anyopaque, done: u64, total: u64) error{Cancelled}!void {
            const l: *Listening = @ptrCast(@alignCast(raw));
            if (l.watch) |w| try w.say(w.context, .listen, done, total);
        }
    };

    fn one(self: *Changer, a: *const Ask, x: []const f32, n: usize, p: Piece, rows_like: ?*const index.Index, out: []f32) Error!void {
        const form = self.form.?;
        const h = &self.hand;
        const pool = self.device.pool;
        const hop: usize = @intCast(form.hop());
        const wide: usize = @intCast(form.said);
        // Behind both ends the recording goes on as in a mirror.
        const from = @as(i64, @intCast(p.start)) - around;
        const all = p.end - p.start + 2 * around;
        const heard = S.x[0 .. all * frame];
        for (heard, 0..) |*y, i| y.* = x[mirror(from * frame + @as(i64, @intCast(i)), x.len)];

        const seen = said.count(heard.len);
        const plain = S.plain[0 .. seen * wide];
        try self.said.hear(h, heard, form.said, plain);
        const mixed = S.mixed[0..plain.len];
        @memcpy(mixed, plain);
        const blended = rows_like != null and a.blend > 0;
        if (blended) rows_like.?.blend(pool, mixed, a.blend);

        const rows = @min(all, 2 * seen);
        for (S.tones[0..rows], S.steps[0..rows], 0..) |*t, *s, i| {
            const at = from + @as(i64, @intCast(i));
            const k = mirror(at, n);
            t.* = .{ .hz = S.hz[k], .turns = if (at >= 0 and at < n) S.turns[k] else 0 };
            s.* = coarse(t.hz);
        }
        // Each row of what is said counts for two here. Where nothing is
        // sung, breaths and consonants keep more of the recording.
        const guard = form.pitched and blended and a.protect < 0.5;
        const told = S.rows[0 .. rows * wide];
        for (0..rows) |i| {
            const to = told[i * wide ..][0..wide];
            @memcpy(to, mixed[i / 2 * wide ..][0..wide]);
            if (guard and !(S.tones[i].hz > 0)) for (to, plain[i / 2 * wide ..][0..wide]) |*y, v| {
                y.* = a.protect * y.* + (1 - a.protect) * v;
            };
        }
        const mean = S.mean[0 .. rows * way.wide];
        const spread = S.spread[0..mean.len];
        try self.way.read(h, told, S.steps[0..rows], mean, spread);
        for (0..rows) |i| {
            var noise: [way.wide]f32 = undefined;
            // (a row has the same noise in every piece)
            const own = from + @as(i64, @intCast(i)) + 1;
            gen.schedule.noise(~a.seed ^ (0x9e3779b97f4a7c15 *% @as(u64, @bitCast(own))), &noise);
            for (mean[i * way.wide ..][0..way.wide], spread[i * way.wide ..][0..way.wide], noise) |*m, s, v| m.* += @exp(s) * v * 0.66666;
        }
        try self.way.back(h, mean);

        // One row more at the front, to blend it with the piece before.
        const lap: usize = @intFromBool(p.start != 0);
        const first = around - lap;
        const end_row = around + p.end - p.start;
        const sound = S.sound[0 .. (end_row - first) * hop];
        try self.throat.speak(h, mean, S.tones[0..rows], a.seed, from + @as(i64, @intCast(first)), first, end_row, sound);
        if (lap != 0) {
            for (out[(p.start - 1) * hop ..][0..hop], sound[0..hop], 0..) |*o, v, i| {
                const share = (@as(f32, @floatFromInt(i)) + 0.5) / @as(f32, @floatFromInt(hop));
                o.* += share * (v - o.*);
            }
        }
        @memcpy(out[p.start * hop .. p.end * hop], sound[lap * hop ..]);
    }
};

/// The place inside a recording of `n` that a place outside stands for.
fn mirror(i: i64, n: usize) usize {
    if (n == 1) return 0;
    const last: i64 = @intCast(n - 1);
    const k = @mod(i, 2 * last);
    return @intCast(if (k > last) 2 * last - k else k);
}
/// Hz to one of 255 heights, 1 for none.
pub fn coarse(hz: f32) u8 {
    const mel = struct {
        fn of(x: f64) f64 {
            return 1127 * @log(1 + x / 700);
        }
    }.of;
    const step = (mel(hz) - mel(50)) * 254 / (mel(1100) - mel(50)) + 1;
    return @intFromFloat(@round(std.math.clamp(step, 1, 255)));
}
/// Quieter as a whole, if its loudest place is louder than `most`.
fn level(x: []f32, most: f32) void {
    var top: f32 = 0;
    for (x) |v| top = @max(top, @abs(v));
    if (top > most) for (x) |*v| {
        v.* *= most / top;
    };
}

/// Pieces of a recording of n rows, cut where it is quietest.
pub fn cut(x: []const f32, n: usize, out: *[max_pieces]Piece) []Piece {
    var start: usize = 0;
    var k: usize = 0;
    while (true) : (k += 1) {
        if (n - start <= longest) {
            out[k] = .{ .start = start, .end = n };
            return out[0 .. k + 1];
        }
        var best = start + longest;
        var least = std.math.inf(f64);
        for (start + shortest..start + longest + 1) |row| {
            var sum: f64 = 0;
            for (x[@min(x.len, (row - 1) * frame)..@min(x.len, (row + 1) * frame)]) |v| sum += @abs(v);
            if (sum < least) {
                least = sum;
                best = row;
            }
        }
        out[k] = .{ .start = start, .end = best };
        start = best;
    }
}

/// Takes away what is below the voice: a filter of Butterworth's of the
/// fifth order from 48 Hz on, once forwards and once backwards, so that
/// nothing is late. Both numbers as scipy.signal.butter gives them; at both
/// ends 18 samples are added, turned around their end, as filtfilt does.
pub fn clear(x: []f32) void {
    const order = 5;
    const b = [order + 1]f64{ 0.9699606451838447, -4.849803225919223, 9.699606451838447, -9.699606451838447, 4.849803225919223, -0.9699606451838447 };
    const a = [order + 1]f64{ 1, -4.939001819168364, 9.757863526739541, -9.63954484941346, 4.76150679735621, -0.9408236532054607 };
    const more = 3 * (order + 1);
    const Filter = struct {
        state: [order]f64,
        /// As if the first number had been there for ever.
        fn from(first: f64) @This() {
            var f: @This() = undefined;
            var sum: f64 = 0;
            var i: usize = order;
            while (i != 0) {
                i -= 1;
                sum += b[i + 1];
                f.state[i] = sum * first;
            }
            return f;
        }
        fn next(f: *@This(), v: f64) f64 {
            const y = b[0] * v + f.state[0];
            for (0..order) |i| f.state[i] = b[i + 1] * v - a[i + 1] * y + (if (i + 1 < order) f.state[i + 1] else 0);
            return y;
        }
    };
    const n = x.len;
    std.debug.assert(n > more);
    var before: [more]f64 = undefined;
    var after: [more]f64 = undefined;
    for (&before, 0..) |*v, i| v.* = 2 * @as(f64, x[0]) - x[more - i];
    for (&after, 0..) |*v, i| v.* = 2 * @as(f64, x[n - 1]) - x[n - 2 - i];
    var f: Filter = .from(before[0]);
    for (before) |v| _ = f.next(v);
    for (x) |*v| v.* = @floatCast(f.next(v.*));
    for (&after) |*v| v.* = f.next(v.*);
    f = .from(after[more - 1]);
    var i: usize = more;
    while (i != 0) {
        i -= 1;
        _ = f.next(after[i]);
    }
    i = n;
    while (i != 0) {
        i -= 1;
        x[i] = @floatCast(f.next(x[i]));
    }
}

/// Gives `out` the loudness of `x` at each moment, all of it for `keep` 0
/// and none for 1. Loudness is measured over a second, every half one.
pub fn louden(x: []const f32, out: []f32, hop: usize, keep: f32) void {
    const S = struct {
        var both: [2][2 * max_seconds + 2]f32 = undefined;
    };
    const a = measure(x, rate / 2, &S.both[0]);
    const b = measure(out, hop * per_second / 2, &S.both[1]);
    for (out, 0..) |*v, i| {
        const want = between(a, i, out.len);
        const is = @max(between(b, i, out.len), 1e-6);
        v.* *= std.math.pow(f32, want, 1 - keep) * std.math.pow(f32, is, keep - 1);
    }
}
fn measure(x: []const f32, half: usize, out: []f32) []f32 {
    const n = 1 + x.len / half;
    for (out[0..n], 0..) |*y, i| {
        // (nothing is before the start and behind the end)
        var sum: f64 = 0;
        for (x[@min(x.len, (i * half) -| half)..@min(x.len, (i + 1) * half)]) |v| sum += @as(f64, v) * v;
        y.* = @floatCast(@sqrt(sum / @as(f64, @floatFromInt(2 * half))));
    }
    return out[0..n];
}
/// Read as if its numbers lay in the middles of equal parts of `n`.
fn between(x: []const f32, i: usize, n: usize) f32 {
    const at = (@as(f64, @floatFromInt(i)) + 0.5) * @as(f64, @floatFromInt(x.len)) / @as(f64, @floatFromInt(n)) - 0.5;
    if (at <= 0) return x[0];
    const k: usize = @intFromFloat(at);
    if (k + 1 >= x.len) return x[x.len - 1];
    const share: f32 = @floatCast(at - @as(f64, @floatFromInt(k)));
    return x[k] * (1 - share) + x[k + 1] * share;
}

const testing = std.testing;

test "rvc: heights" {
    // mel(440) = 549.64, mel(50) = 77.75, mel(1100) = 1064.41
    try testing.expectEqual(@as(u8, 1), coarse(0));
    try testing.expectEqual(@as(u8, 1), coarse(50));
    try testing.expectEqual(@as(u8, 122), coarse(440));
    try testing.expectEqual(@as(u8, 255), coarse(1100));
    try testing.expectEqual(@as(u8, 255), coarse(4000));
}
test "rvc: a mirror at both ends" {
    for ([_]i64{ -3, -1, 0, 3, 4, 6, 7 }, [_]usize{ 3, 1, 0, 3, 2, 0, 1 }) |i, want| try testing.expectEqual(want, mirror(i, 4));
    try testing.expectEqual(@as(usize, 0), mirror(-5, 1));
}
test "rvc: a hum goes and a voice stays where it is" {
    const S = struct {
        var x: [16_000]f32 = undefined;
        var low: [16_000]f32 = undefined;
    };
    for (&S.x, &S.low, 0..) |*x, *l, i| {
        const t = @as(f64, @floatFromInt(i)) / rate;
        x.* = @floatCast(@sin(std.math.tau * 400 * t));
        l.* = @floatCast(0.5 + @sin(std.math.tau * 10 * t));
    }
    clear(&S.x);
    clear(&S.low);
    for (4000..12_000) |i| {
        const t = @as(f64, @floatFromInt(i)) / rate;
        try testing.expectApproxEqAbs(@as(f32, @floatCast(@sin(std.math.tau * 400 * t))), S.x[i], 1e-3);
        try testing.expect(@abs(S.low[i]) < 2e-3);
    }
}
test "rvc: a long recording is cut where it is quiet" {
    const S = struct {
        var x: [6900 * frame]f32 = undefined;
        var out: [max_pieces]Piece = undefined;
    };
    @memset(&S.x, 0.5);
    @memset(S.x[2300 * frame ..][0 .. 40 * frame], 0);
    const pieces = cut(&S.x, 6900, &S.out);
    try testing.expectEqual(@as(usize, 3), pieces.len);
    try testing.expectEqualDeep(Piece{ .start = 0, .end = 2301 }, pieces[0]);
    // Without a pause, as early as it may be.
    try testing.expectEqualDeep(Piece{ .start = 2301, .end = 4101 }, pieces[1]);
    try testing.expectEqualDeep(Piece{ .start = 4101, .end = 6900 }, pieces[2]);
    try testing.expectEqual(@as(usize, 1), cut(S.x[0..frame], 1, &S.out).len);
}
test "rvc: as loud as the recording was" {
    const S = struct {
        var x: [3 * rate]f32 = undefined;
        var out: [3 * 48_000]f32 = undefined;
    };
    for (&S.x, 0..) |*v, i| v.* = if (i % 2 == 0) 0.2 else -0.2;
    for (&S.out, 0..) |*v, i| v.* = if (i % 2 == 0) 0.1 else -0.1;
    louden(&S.x, &S.out, 480, 0);
    try testing.expectApproxEqAbs(@as(f32, 0.2), @abs(S.out[72_000]), 1e-4);
    louden(&S.x, &S.out, 480, 1);
    try testing.expectApproxEqAbs(@as(f32, 0.2), @abs(S.out[72_000]), 1e-4);
}
