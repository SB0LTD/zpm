//! A text said in the voice of a recording, by F5-TTS as Habibi-TTS taught
//! it an Arabic dialect (papers 2410.06885 and 2601.13802): the files, the
//! memory, and the way through the networks.
//!
//!   the recording -> its rows; its words and the text -> letters
//!   -> painter, step by step -> the new rows -> sounder
//!
//! After utils_infer.py of both (MIT License, Copyright (c) 2024 and 2026
//! Yushen CHEN); written anew here. The painter goes on from the recording,
//! so it needs the words that are said there, and how long the new part is:
//! that comes from how fast the recording speaks, and from the speed that is
//! asked for. The voice itself speaks faster or slower; nothing is stretched.
const std = @import("std");
const gen = @import("image_gen");
const hand = @import("../voices/hand.sig");
const pth = @import("../singing/files.sig");
pub const letters = @import("letters.sig");
pub const painter = @import("painter.sig");
pub const sounder = @import("sounder.sig");
const Device = gen.device.Device;
const Card = gen.device.Card;
const Pool = @import("task_pool").Pool;

pub const Error = painter.Error || error{
    /// The recording's words and a piece of the text have too many letters.
    TooLong,
    NotText,
};
pub const rate = sounder.rate;
pub const max_steps = painter.max_steps;
/// Seconds of the recording, and with a piece of the text behind it.
pub const max_voice = 12;
pub const whole_seconds = 22;
/// Samples of the longest piece.
pub const max_samples = painter.max_rows * sounder.step;
/// The loudness that a quiet recording is raised to.
const loud = 0.1;

pub const Files = struct {
    painter: []const u8,
    painter_name: []const u8,
    letters: []const u8,
    letters_name: []const u8,
    sounder: []const u8,
    /// The model for all dialects: it is told which one by a sign.
    all: bool = false,
};
pub const sounder_name = "vocos.bin";
/// `load` counts values of the files, `paint` steps of a piece.
pub const Phase = enum { load, paint };
pub const Watch = struct {
    context: *anyopaque,
    say: *const fn (*anyopaque, Phase, done: u64, total: u64) error{Cancelled}!void,
};
pub const Ask = struct {
    steps: usize = 32,
    guidance: f32 = 2,
    speed: f64 = 1,
    seed: u64 = 0,
    /// From `letters.signOf`; only the model for all dialects reads it.
    sign: u21 = letters.signOf(0),
};

/// Large: keep it static. `read` and `begin` set all of it up.
pub const Dialects = struct {
    painter_file: hand.File = undefined,
    sounder_file: hand.File = undefined,
    letters: letters.Letters = .{},
    painter: painter.Painter = .{},
    sounder: sounder.Sounder = .{},
    device: Device = undefined,
    hand: hand.Hand = undefined,
    name: []const u8 = "",
    /// Told by a sign which dialect it is.
    all: bool = false,
    /// Memory for all of it.
    whole: u64 = 0,
    /// Values of the files.
    values: u64 = 0,
    /// Rows of the recording: `led` of them lie before what is new, one more
    /// is given.
    led: usize = 0,
    given: usize = 0,

    const S = struct {
        var voice: [(max_voice + 1) * rate]f32 = undefined;
        var rows: [painter.max_rows * painter.bands]f32 = undefined;
        var x: [painter.max_rows * painter.bands]f32 = undefined;
        var waves: [painter.max_rows * 2 * sounder.bins]f32 = undefined;
        var said: [letters.most]u16 = undefined;
    };

    /// Before all else. The bytes stay where they are while it is used.
    pub fn read(self: *Dialects, f: Files) Error!void {
        gen.weights.file_name = f.letters_name;
        try self.letters.read(f.letters);
        self.all = f.all;
        if (f.all) for (0..13) |i| {
            if (self.letters.around(letters.signOf(@intCast(i))) == null) return gen.weights.wrong("the sign of dialect {d} is missing", .{i});
        };
        gen.weights.file_name = sounder_name;
        try pth.open(f.sounder, &self.sounder_file);
        self.name = f.painter_name;
        gen.weights.file_name = self.name;
        try self.painter_file.open(f.painter);
        self.values = (f.painter.len + f.sounder.len) / 4;
    }
    /// Memory for the networks and for the longest piece.
    pub fn need(self: *Dialects, pool: *Pool, on_card: bool) Error!u64 {
        var dry: Device = .{ .pool = pool, .base = 4096, .size = 1 << 50 };
        dry.operand = if (on_card) .f16 else .f32;
        const h: hand.Hand = .{ .d = &dry, .s = undefined };
        try self.bring(&h, null);
        return dry.used + @max(hand.Loader.room, @max(painter.Painter.need(on_card), sounder.Sounder.need(painter.max_rows)));
    }
    fn bring(self: *Dialects, h: *const hand.Hand, tell: ?*Loading) Error!void {
        var l: hand.Loader = .{ .h = h, .file = &self.painter_file, .count = tell == null };
        if (tell) |t| {
            l.context = t;
            l.say = &Loading.say;
        }
        gen.weights.file_name = self.name;
        try self.painter.load(&l, self.letters.lines);
        gen.weights.file_name = sounder_name;
        l.file = &self.sounder_file;
        try self.sounder.load(&l);
    }
    const Loading = struct {
        watch: ?Watch,
        total: u64,
        fn say(raw: *anyopaque, values: u64) error{Cancelled}!void {
            const t: *Loading = @ptrCast(@alignCast(raw));
            if (t.watch) |w| try w.say(w.context, .load, @min(values, t.total), t.total);
        }
    };
    /// Takes the memory and brings the networks there. `memory`: for work
    /// without a card. After an error nothing stays.
    pub fn begin(self: *Dialects, pool: *Pool, card: ?*Card, memory: []align(4096) u8, watch: ?Watch, stop: @FieldType(Device, "stop")) Error!void {
        self.whole = try self.need(pool, card != null);
        self.device = if (card) |c| try Device.onCard(pool, c, self.whole) else .onProcessor(pool, memory);
        errdefer self.device.close();
        self.device.stop = stop;
        try self.hand.open(&self.device);
        errdefer self.hand.close();
        var tell: Loading = .{ .watch = watch, .total = self.values };
        try self.bring(&self.hand, &tell);
        try self.device.breathe();
    }
    /// Before the card is closed.
    pub fn end(self: *Dialects) void {
        self.hand.close();
        self.device.close();
    }

    /// The voice of all that is said from now on: at 24 kHz, at most
    /// `max_voice` seconds and a little.
    pub fn listen(self: *Dialects, sound: []const f32) void {
        std.debug.assert(sound.len >= sounder.step and sound.len <= S.voice.len);
        var sum: f64 = 0;
        for (sound) |v| sum += @as(f64, v) * v;
        const is = @sqrt(sum / @as(f64, @floatFromInt(sound.len)));
        const by: f32 = if (is > 0 and is < loud) @floatCast(loud / is) else 1;
        for (S.voice[0..sound.len], sound) |*o, v| o.* = v * by;
        self.led = sound.len / sounder.step;
        self.given = sounder.rowsFor(sound.len);
        sounder.listen(self.device.pool, S.voice[0..sound.len], S.rows[0 .. self.given * painter.bands]);
    }
    /// The words of the recording as the painter reads them: with a full
    /// stop and a blank behind them, if they do not end so already.
    pub fn wordsOf(text: []const u8, out: []u8) error{TooLong}![]const u8 {
        const t = std.mem.trim(u8, text, " \t\r\n");
        const stop = std.mem.endsWith(u8, t, ".") or std.mem.endsWith(u8, t, "。");
        return std.fmt.bufPrint(out, "{s}{s} ", .{ t, if (stop) "" else "." }) catch error.TooLong;
    }
    /// The recording's words and the text as the network reads them; returns
    /// how many numbers there are.
    pub fn write(self: *const Dialects, words: []const u8, text: []const u8, sign: u21, unknown: *usize, out: *[letters.most]u16) error{ TooLong, NotText, WrongModel }!usize {
        var none: usize = 0;
        if (!self.all) return self.letters.write(text, out, try self.letters.write(words, out, 0, &none), unknown);
        const signs = self.letters.around(sign) orelse return error.WrongModel;
        out[0..2].* = signs.before;
        const n = try self.letters.write(text, out, try self.letters.write(words, out, 2, &none), unknown);
        if (n == out.len) return error.TooLong;
        out[n] = signs.behind;
        return n + 1;
    }
    /// One piece of a text, behind the recording's words. `unknown` counts
    /// letters that the network does not know.
    pub fn say(self: *Dialects, words: []const u8, text: []const u8, a: *const Ask, unknown: *usize, watch: ?Watch, out: []f32) Error![]f32 {
        std.debug.assert(self.led != 0 and a.steps != 0 and a.steps <= max_steps and out.len >= max_samples);
        const h = &self.hand;
        const n = try self.write(words, text, a.sign, unknown, &S.said);
        const more = letters.rowsFor(text.len, self.led, words.len, a.speed);
        // (at least one new row, and a row for each letter)
        const rows: usize = @min(painter.max_rows, @max(self.led + more, @max(n, self.given) + 1));
        const x = S.x[0 .. rows * painter.bands];
        gen.schedule.noise(a.seed, x);
        {
            const mark = self.device.used;
            defer self.device.used = mark;
            try self.painter.begin(h, S.rows[0 .. self.given * painter.bands], rows, S.said[0..n], a.steps);
            for (0..a.steps) |s| {
                if (watch) |w| try w.say(w.context, .paint, s, a.steps);
                try self.painter.advance(h, x, s, a.guidance);
            }
        }
        // The recording's last row stands at the seam as it was.
        @memcpy(x[0 .. self.given * painter.bands], S.rows[0 .. self.given * painter.bands]);
        const new = x[self.led * painter.bands ..];
        const waves = S.waves[0 .. (rows - self.led) * 2 * sounder.bins];
        try self.sounder.hear(h, new, waves);
        for (waves) |v| if (!std.math.isFinite(v)) return error.NotSound;
        const sound = out[0..sounder.soundFor(rows - self.led)];
        sounder.wavesToSound(waves, sound);
        return sound;
    }
};

test "dialects: the recording's words end with a full stop" {
    const t = std.testing;
    var b: [40]u8 = undefined;
    try t.expectEqualStrings("One two. ", try Dialects.wordsOf(" One two\n", &b));
    try t.expectEqualStrings("One. ", try Dialects.wordsOf("One.", &b));
    try t.expectError(error.TooLong, Dialects.wordsOf("One two", b[0..4]));
}
test "dialects: the model for all of them reads the sign around the text" {
    const t = std.testing;
    const S = struct {
        var d: Dialects = undefined;
        var out: [letters.most]u16 = undefined;
    };
    try S.d.letters.read(" \na\nb\n⑧\n〈\n〉\n");
    var unknown: usize = 0;
    S.d.all = false;
    try t.expectEqualSlices(u16, &.{ 1, 0, 2 }, S.out[0..try S.d.write("a ", "b", letters.signOf(8), &unknown, &S.out)]);
    S.d.all = true;
    try t.expectEqualSlices(u16, &.{ 3, 4, 1, 0, 2, 5 }, S.out[0..try S.d.write("a ", "b", letters.signOf(8), &unknown, &S.out)]);
    try t.expectError(error.WrongModel, S.d.write("a ", "b", letters.signOf(9), &unknown, &S.out));
    try t.expectEqual(@as(usize, 0), unknown);
}
