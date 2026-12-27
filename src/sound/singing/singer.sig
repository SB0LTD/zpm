//! A song sung by another voice: SoulX-Singer's voice changer (paper
//! 2602.07803; Apache-2.0, Soul-AILab): the files, the memory, and the way
//! through the networks.
//!
//!   the voice  -> its rows, its heights (pitch), what it sings (content)
//!   the song   -> heights, content -> painter, step by step -> sounder
//!
//! After soulxsinger_svc.py, written anew here. A song of more than half a
//! minute is cut where nobody sings, as its makers do it, and each piece
//! begins with the end of the one before, which is sung again and then cut
//! off. Other than there: a piece never grows beyond half a minute, of which
//! nothing would be heard, and where two pieces meet they are blended over a
//! hundredth of a second.
const std = @import("std");
const gen = @import("image_gen");
const hand = @import("../voices/hand.sig");
pub const files = @import("files.sig");
pub const rows = @import("rows.sig");
pub const pitch = @import("pitch.sig");
pub const content = @import("content.sig");
pub const painter = @import("painter.sig");
pub const sounder = @import("sounder.sig");
const Device = gen.device.Device;
const Card = gen.device.Card;
const Pool = @import("task_pool").Pool;

pub const Error = painter.Error || error{
    /// In the voice's recording nobody sings.
    VoiceSilent,
    /// In the song nobody sings.
    SongSilent,
};
pub const rate = sounder.rate;
/// Rows a second, and samples for each at 24 and 16 kHz.
pub const per_second = 50;
pub const frame_out = sounder.step;
pub const frame_in = content.frame;
pub const max_voice = painter.max_voice;
pub const max_seconds = 600;
pub const max_rows = max_seconds * per_second;
pub const max_steps = painter.max_steps;
/// Heights that the painter tells apart: 20 cents each from C1 on, 0 for
/// none.
const heights = 361;
const lowest = 32.7031956625;
const per_half_tone = 5;
/// Rows without a voice of which the fewest count as such.
const few = 10;

pub const Files = struct {
    /// "model-svc.pt" or "model-svc-mf.pt", and which of them.
    singer: []const u8,
    singer_name: []const u8,
    /// Of openai/whisper-base.
    words: []const u8,
    pitch: []const u8,
};
pub const words_name = "whisper-base.safetensors";
pub const pitch_name = "rmvpe.pt";
/// `load` counts values of the files, `listen` seconds of the song, `paint`
/// steps of all pieces, `sound` pieces.
pub const Phase = enum { load, listen, paint, sound };
pub const Watch = struct {
    context: *anyopaque,
    say: *const fn (*anyopaque, Phase, done: u64, total: u64) error{Cancelled}!void,
};
pub const Ask = struct {
    /// Half tones by which the song is moved.
    shift: i32 = 0,
    /// Move it first to where the voice sings.
    match: bool = true,
    steps: usize = 32,
    guidance: f32 = 1,
    seed: u64 = 0,
};
pub const Made = struct {
    /// Half tones by which the song was moved in all.
    shift: i32,
    /// The heights in the middle, in Hz.
    voice: f32,
    song: f32,
    pieces: usize,
};

/// Rows of a song: `start` to `end` are kept of what is sung from `from` on.
pub const Piece = struct { from: usize, start: usize, end: usize };

/// Large: keep it static. `read` and `begin` set all of it up.
pub const Singer = struct {
    singer_file: hand.File = undefined,
    words_file: hand.File = undefined,
    pitch_file: hand.File = undefined,
    pitch: pitch.Pitch = .{},
    content: content.Content = .{},
    painter: painter.Painter = .{},
    sounder: sounder.Sounder = .{},
    device: Device = undefined,
    hand: hand.Hand = undefined,
    name: []const u8 = "",
    /// Memory for all of it.
    whole: u64 = 0,
    /// Values of the files that are brought to the device.
    values: u64 = 0,

    const S = struct {
        var heights_in: [heights * content.wide]f32 = undefined;
        var filters: [rows.paint_filters]f32 = undefined;
        /// The voice, and behind it the piece at work.
        var heard: [(max_voice + painter.max_rows) * content.wide]f32 = undefined;
        var voice: [max_voice * rows.paint_bands]f32 = undefined;
        var x: [painter.max_rows * rows.paint_bands]f32 = undefined;
        var waves: [painter.max_rows * 2 * sounder.bins]f32 = undefined;
        var sound: [painter.max_rows * frame_out]f32 = undefined;
        var fine: [max_rows * 2 + 1]f32 = undefined;
        var hz: [max_rows]f32 = undefined;
        var sorted: [max_rows]f32 = undefined;
        var steps: [max_rows]u16 = undefined;
        var pieces: [max_pieces]Piece = undefined;
    };

    /// Before all else. The bytes stay where they are while it is used.
    pub fn read(self: *Singer, f: Files) Error!void {
        self.name = f.singer_name;
        gen.weights.file_name = self.name;
        try files.open(f.singer, &self.singer_file);
        gen.weights.file_name = pitch_name;
        try files.open(f.pitch, &self.pitch_file);
        gen.weights.file_name = words_name;
        try self.words_file.open(f.words);
        // (of the third only the reading half is taken, about 20 million)
        self.values = f.singer.len / 4 + f.pitch.len / 2 + 20_000_000;
    }
    /// Memory for the networks and for the longest piece.
    pub fn need(self: *Singer, pool: *Pool, on_card: bool) Error!u64 {
        var dry: Device = .{ .pool = pool, .base = 4096, .size = 1 << 50 };
        dry.operand = if (on_card) .f16 else .f32;
        const h: hand.Hand = .{ .d = &dry, .s = undefined };
        try self.bring(&h, null);
        // One stage works at a time.
        return dry.used + @max(hand.Loader.room, @max(pitch.Pitch.need(), @max(painter.Painter.need(on_card), sounder.Sounder.need(painter.max_rows))));
    }
    fn bring(self: *Singer, h: *const hand.Hand, tell: ?*Loading) Error!void {
        var l: hand.Loader = .{ .h = h, .file = &self.singer_file, .count = tell == null };
        if (tell) |t| {
            l.context = t;
            l.say = &Loading.say;
        }
        gen.weights.file_name = self.name;
        try self.painter.load(&l);
        try self.sounder.load(&l);
        gen.weights.file_name = words_name;
        l.file = &self.words_file;
        try self.content.load(&l);
        gen.weights.file_name = pitch_name;
        l.file = &self.pitch_file;
        try self.pitch.load(&l);
    }

    /// Takes the memory and brings the networks there. `memory`: for work
    /// without a card. After an error nothing stays.
    pub fn begin(self: *Singer, pool: *Pool, card: ?*Card, memory: []align(4096) u8, watch: ?Watch, stop: @FieldType(Device, "stop")) Error!void {
        self.whole = try self.need(pool, card != null);
        self.device = if (card) |c| try Device.onCard(pool, c, self.whole) else .onProcessor(pool, memory);
        errdefer self.device.close();
        self.device.stop = stop;
        try self.hand.open(&self.device);
        errdefer self.hand.close();
        var tell: Loading = .{ .watch = watch, .total = self.values };
        try self.bring(&self.hand, &tell);
        gen.weights.file_name = self.name;
        (try self.singer_file.tensor("f0_encoder.weight", &.{ heights, content.wide })).read(0, &S.heights_in);
        (try self.singer_file.tensor("mel.model.mel_basis", &.{ rows.paint_bands, rows.paint_filters / rows.paint_bands })).read(0, &S.filters);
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
    pub fn end(self: *Singer) void {
        self.hand.close();
        self.device.close();
    }
    /// Whether the file is the one for few steps.
    pub fn quick(self: *const Singer) bool {
        return self.painter.quick();
    }

    /// Rows for so many samples at 24 kHz.
    pub fn count(samples: usize) usize {
        return (samples + frame_out - 1) / frame_out;
    }
    /// Numbers of `room` for a song of so many samples at 16 kHz.
    pub fn roomFor(low: usize) usize {
        return pitch.Pitch.roomFor(@max(low, max_voice * frame_in));
    }

    /// `voice`: at most `max_voice` whole rows of the voice's recording, at 24
    /// and at 16 kHz. `song`: at 16 kHz. `out`: 24 kHz, whole rows,
    /// `count` of the song's samples there.
    pub fn sing(self: *Singer, a: *const Ask, voice: [2][]const f32, song: []const f32, room: []f32, watch: ?Watch, out: []f32) Error!Made {
        const h = &self.hand;
        const pool = self.device.pool;
        const led = voice[0].len / frame_out;
        std.debug.assert(led != 0 and led <= max_voice and voice[1].len == led * frame_in and out.len % frame_out == 0);
        const n = out.len / frame_out;
        std.debug.assert(n != 0 and n <= max_rows and a.steps != 0 and a.steps <= max_steps);

        // The voice.
        const own = S.voice[0 .. led * rows.paint_bands];
        rows.paints(pool, voice[0], &S.filters, own);
        const own_hz = S.hz[0..led];
        try self.pitchOf(voice[1], room, .{}, own_hz);
        const own_middle = middle(own_hz, &S.sorted);
        if (own_middle == 0) return error.VoiceSilent;
        coarse(own_hz, 0, S.steps[0..led]);
        try self.hear(voice[1], S.steps[0..led], S.heard[0 .. led * content.wide]);

        // The song.
        var listening: Listening = .{ .watch = watch };
        const hz = S.hz[0..n];
        try self.pitchOf(song, room, .{ .context = &listening, .say = &Listening.say }, hz);
        const song_middle = middle(hz, &S.sorted);
        if (song_middle == 0) return error.SongSilent;
        var shift = a.shift;
        if (a.match) shift += @intFromFloat(@round(12 * std.math.log2(own_middle / song_middle)));
        coarse(hz, shift, S.steps[0..n]);
        const pieces = cut(hz, &S.pieces);
        if (pieces.len == 0) return error.SongSilent;

        @memset(out, 0);
        for (pieces, 0..) |p, i| {
            const k = p.end - p.from;
            const low = song[@min(song.len, p.from * frame_in)..@min(song.len, p.end * frame_in)];
            try self.hear(low, S.steps[p.from..p.end], S.heard[led * content.wide ..][0 .. k * content.wide]);
            const x = S.x[0 .. k * rows.paint_bands];
            gen.schedule.noise(a.seed +% 0x9e3779b97f4a7c15 *% @as(u64, i), x);
            {
                const mark = self.device.used;
                defer self.device.used = mark;
                try self.painter.begin(h, S.heard[0 .. (led + k) * content.wide], a.steps);
                for (0..a.steps) |s| {
                    if (watch) |w| try w.say(w.context, .paint, i * a.steps + s, pieces.len * a.steps);
                    try self.painter.advance(h, own, x, s, a.guidance);
                }
            }
            if (watch) |w| try w.say(w.context, .sound, i, pieces.len);
            const sound = S.sound[0 .. k * frame_out];
            try self.speak(x, sound);
            place(sound, p, out);
        }
        if (watch) |w| try w.say(w.context, .sound, pieces.len, pieces.len);
        return .{ .shift = shift, .voice = own_middle, .song = song_middle, .pieces = pieces.len };
    }
    /// Painted rows to sound.
    pub fn speak(self: *Singer, x: []const f32, out: []f32) Error!void {
        const waves = S.waves[0 .. x.len / rows.paint_bands * 2 * sounder.bins];
        try self.sounder.hear(&self.hand, x, waves);
        for (waves) |v| if (!std.math.isFinite(v)) return error.NotSound;
        sounder.wavesToSound(waves, out);
    }

    const Listening = struct {
        watch: ?Watch,
        fn say(raw: *anyopaque, done: u64, total: u64) error{Cancelled}!void {
            const l: *Listening = @ptrCast(@alignCast(raw));
            if (l.watch) |w| try w.say(w.context, .listen, done, total);
        }
    };
    /// Heights in Hz for each of `out`'s rows: every second of those that
    /// are found, 0 behind the last.
    pub fn pitchOf(self: *Singer, x: []const f32, room: []f32, tell: pitch.Tell, out: []f32) Error!void {
        const some = x[0..@min(x.len, max_rows * frame_in)];
        if (some.len == 0) return @memset(out, 0);
        const fine = S.fine[0..pitch.Pitch.count(some.len)];
        try self.pitch.hear(&self.hand, some, room, tell, fine);
        for (out, 0..) |*o, i| o.* = if (2 * i < fine.len) fine[2 * i] else 0;
    }
    /// What the painter is told about each row: what is sung, and how high.
    pub fn hear(self: *Singer, x: []const f32, steps: []const u16, out: []f32) Error!void {
        try self.content.hear(&self.hand, x, out);
        for (steps, 0..) |s, i| {
            for (out[i * content.wide ..][0..content.wide], S.heights_in[@as(usize, s) * content.wide ..][0..content.wide]) |*o, v| o.* += v;
        }
    }
};

/// Heights in Hz to steps of 20 cents, moved by half tones.
pub fn coarse(hz: []const f32, shift: i32, out: []u16) void {
    for (hz, out) |v, *o| {
        if (!(v > 0)) {
            o.* = 0;
            continue;
        }
        const cents = 1200 * std.math.log2(@max(@as(f64, v), lowest) / lowest);
        const step = std.math.clamp(@round(cents / 20 + 1), 1, heights - 1) + @as(f64, @floatFromInt(shift * per_half_tone));
        o.* = @intFromFloat(std.math.clamp(step, 1, heights - 1));
    }
}
/// The height in the middle of all rows that have one, 0: hardly any has.
/// `room` is at least as long as `hz`.
pub fn middle(hz: []const f32, room: []f32) f32 {
    var n: usize = 0;
    for (hz) |v| if (v > 0) {
        room[n] = v;
        n += 1;
    };
    if (n < few) return 0;
    std.mem.sortUnstable(f32, room[0..n], {}, std.sort.asc(f32));
    return room[(n - 1) / 2];
}

const longest = painter.max_rows;
const shortest = longest / 2;
/// Places where a song may be cut: a pause of `few` rows and one with a voice
/// for each, one where none comes for the longest time, and both ends.
const max_places = max_rows / (few + 1) + max_rows / longest + 3;
pub const max_pieces = max_places;

/// Pieces of a song in which somebody sings.
pub fn cut(hz: []const f32, out: *[max_pieces]Piece) []Piece {
    const n = hz.len;
    std.debug.assert(n != 0 and n <= max_rows);
    if (n < longest) {
        out[0] = .{ .from = 0, .start = 0, .end = n };
        return out[0..1];
    }
    var places: [max_places]usize = undefined;
    places[0] = 0;
    var many: usize = 1;
    const add = struct {
        fn put(all: *[max_places]usize, k: *usize, to: usize) void {
            while (to - all[k.* - 1] > longest) : (k.* += 1) all[k.*] = all[k.* - 1] + longest;
            if (to > all[k.* - 1]) {
                all[k.*] = to;
                k.* += 1;
            }
        }
    }.put;
    var i: usize = 0;
    while (i < n) : (i += 1) if (!(hz[i] > 0)) {
        const from = i;
        while (i < n and !(hz[i] > 0)) i += 1;
        // Near the end of the pause.
        if (i - from >= few) add(&places, &many, @max(i - few / 2, (from + i) / 2));
    };
    add(&places, &many, n);

    var count: usize = 0;
    var first: usize = 0;
    while (first + 1 < many) {
        var last = first + 1;
        while (last + 1 < many and places[last] - places[first] < shortest and places[last + 1] - places[first] <= longest) last += 1;
        const back = if (first != 0 and places[last] - places[first - 1] <= longest) first - 1 else first;
        const p: Piece = .{ .from = places[back], .start = places[first], .end = places[last] };
        var sung: usize = 0;
        for (hz[p.from..p.end]) |v| sung += @intFromBool(v > 0);
        if (sung >= few and sung * 20 > p.end - p.from) {
            out[count] = p;
            count += 1;
        }
        first = last;
    }
    return out[0..count];
}

/// Puts what is kept of a piece where it belongs.
fn place(sound: []const f32, p: Piece, out: []f32) void {
    const lap = rate / 100;
    const start = p.start * frame_out;
    const before = (p.start - p.from) * frame_out;
    @memcpy(out[start..p.end * frame_out], sound[before..]);
    if (before < lap) return;
    for (out[start - lap .. start], sound[before - lap .. before], 0..) |*o, v, i| {
        const share = (@as(f32, @floatFromInt(i)) + 0.5) / lap;
        o.* += share * (v - o.*);
    }
}

test "singing: heights to steps of 20 cents" {
    const t = std.testing;
    var out: [6]u16 = undefined;
    // A4 lies 45 half tones above C1.
    coarse(&.{ 0, 32.7031956625, 440, 20, 5000, 261.6256 }, 0, &out);
    try t.expectEqualSlices(u16, &.{ 0, 1, 226, 1, 360, 181 }, &out);
    coarse(&.{ 0, 32.7031956625, 440, 20, 5000, 261.6256 }, -12, &out);
    try t.expectEqualSlices(u16, &.{ 0, 1, 166, 1, 300, 121 }, &out);
}
test "singing: the middle height" {
    const t = std.testing;
    var room: [20]f32 = undefined;
    try t.expectEqual(@as(f32, 0), middle(&@as([9]f32, @splat(100)), &room));
    try t.expectEqual(@as(f32, 5), middle(&.{ 0, 1, 10, 2, 9, 3, 8, 4, 7, 5, 6, 0 }, &room));
}
test "singing: a song is cut in its pauses" {
    const t = std.testing;
    const S = struct {
        var hz: [max_rows]f32 = undefined;
        var out: [max_pieces]Piece = undefined;
    };
    @memset(&S.hz, 200);
    try t.expectEqualDeep(Piece{ .from = 0, .start = 0, .end = 1499 }, cut(S.hz[0..1499], &S.out)[0]);
    // Pauses of 20 rows end at 820 and 1420, one of 5 rows is none.
    @memset(S.hz[800..820], 0);
    @memset(S.hz[1000..1005], 0);
    @memset(S.hz[1400..1420], 0);
    const two = cut(S.hz[0..2000], &S.out);
    try t.expectEqual(@as(usize, 2), two.len);
    try t.expectEqualDeep(Piece{ .from = 0, .start = 0, .end = 815 }, two[0]);
    // The rest is 1185 rows and may begin with none of the 815 before it.
    try t.expectEqualDeep(Piece{ .from = 815, .start = 815, .end = 2000 }, two[1]);
    // Without a pause, every half minute.
    @memset(&S.hz, 200);
    const all = cut(&S.hz, &S.out);
    try t.expectEqual(@as(usize, max_rows / longest), all.len);
    for (all, 0..) |p, i| try t.expectEqualDeep(Piece{ .from = i * longest, .start = i * longest, .end = (i + 1) * longest }, p);
    // As many pauses as there can be, and a song in which nobody sings.
    for (&S.hz, 0..) |*v, i| v.* = if (i % (few + 1) == 0) 200 else 0;
    var at: usize = 0;
    for (cut(&S.hz, &S.out)) |p| {
        try t.expect(p.from <= p.start and p.start < p.end and p.end - p.from <= longest and p.start == at);
        at = p.end;
    }
    try t.expectEqual(@as(usize, max_rows), at);
    @memset(&S.hz, 0);
    try t.expectEqual(@as(usize, 0), cut(&S.hz, &S.out).len);
}
test "singing: two pieces are blended where they meet" {
    const t = std.testing;
    const S = struct {
        var out: [4 * frame_out]f32 = undefined;
        var one: [2 * frame_out]f32 = undefined;
        var two: [3 * frame_out]f32 = undefined;
    };
    @memset(&S.out, 0);
    @memset(&S.one, 1);
    @memset(&S.two, 2);
    place(&S.one, .{ .from = 0, .start = 0, .end = 2 }, &S.out);
    place(&S.two, .{ .from = 1, .start = 2, .end = 4 }, &S.out);
    try t.expectEqual(@as(f32, 1), S.out[2 * frame_out - rate / 100 - 1]);
    try t.expectApproxEqAbs(@as(f32, 1.5), S.out[2 * frame_out - rate / 200], 3e-3);
    try t.expectEqual(@as(f32, 2), S.out[2 * frame_out]);
    try t.expectEqual(@as(f32, 2), S.out[4 * frame_out - 1]);
}
