//! A scene of a few seconds made up from words: sounds, music, a place, and
//! somebody who speaks in it. Dasheng-AudioGen (Apache-2.0, Xiaomi's
//! mispeech; paper 2605.27838): the files, the memory, and the way through
//! the networks.
//!
//!   words -> reader -> painter.adapt -> painter, step by step -> sounder
//!
//! The model was taught with recordings of ten seconds, described in
//! English, at 16 kHz and with one channel.
const std = @import("std");
const gen = @import("image_gen");
const hand = @import("../voices/hand.sig");
pub const files = @import("files.sig");
pub const reader = @import("reader.sig");
pub const painter = @import("painter.sig");
pub const sounder = @import("sounder.sig");
const Device = gen.device.Device;
const Card = gen.device.Card;
const Pool = @import("task_pool").Pool;

pub const Error = painter.Error;
pub const rate = sounder.rate;
pub const max_seconds = painter.max_rows / painter.per_second;
pub const max_samples = painter.max_rows * sounder.frame;
/// Bytes of all words together.
pub const max_text = 8 << 10;

pub const Files = struct { painter: []const u8, reader: []const u8, sounder: []const u8, pieces: []const u8 };
/// `load` counts values of the files, `paint` steps.
pub const Phase = enum { load, read, paint, sound };
pub const Watch = struct {
    context: *anyopaque,
    say: *const fn (*anyopaque, Phase, done: u64, total: u64) error{Cancelled}!void,
};

/// What is heard, in the order in which the model was taught to read it. All
/// but the first may be empty.
pub const Words = struct {
    /// All of it in a sentence.
    caption: []const u8 = "",
    /// Who speaks, and how.
    speaker: []const u8 = "",
    /// What is said, word for word.
    said: []const u8 = "",
    sounds: []const u8 = "",
    music: []const u8 = "",
    place: []const u8 = "",
};
pub const Ask = struct {
    words: Words,
    /// 0: as long as the model finds right.
    seconds: f32 = 0,
    steps: usize = 25,
    guidance: f32 = 5,
    seed: u64 = 0,
};
pub const Made = struct {
    sound: []f32,
    /// What the model found right.
    seconds: f32,
    /// The end of the words was not read.
    cut: bool,
    /// Places where the words have letters the model does not know, as those
    /// of Hebrew or Chinese.
    unknown: usize,
};

/// The words with the model's marks between them; null if they are too long.
pub fn compose(w: *const Words, out: []u8) ?[]const u8 {
    var n: usize = 0;
    inline for (.{ "caption", "speaker", "said", "sounds", "music", "place" }, .{ "caption", "speech", "asr", "sfx", "music", "env" }) |field, mark| {
        const x = std.mem.trim(u8, @field(w, field), " \t\r\n");
        if (x.len != 0) {
            const part = std.fmt.bufPrint(out[n..], "{s}<|" ++ mark ++ "|> {s}", .{ if (n == 0) "" else " ", x }) catch return null;
            n += part.len;
        }
    }
    return out[0..n];
}

/// Large: keep it static.
pub const Maker = struct {
    painter_file: files.File = .{},
    sounder_file: files.File = .{},
    reader: reader.Reader = .{},
    painter: painter.Painter = .{},
    sounder: sounder.Sounder = .{},
    device: Device = undefined,
    hand: hand.Hand = undefined,
    /// Memory for all of it.
    whole: u64 = 0,
    bytes: u64 = 0,

    const S = struct {
        var text: [max_text]u8 = undefined;
        var ids: [reader.max_tokens]u32 = undefined;
        var rows: [reader.max_tokens * reader.wide]f32 = undefined;
        var x: [painter.max_rows * painter.latent]f32 = undefined;
        var way: [2 * painter.max_rows * painter.latent]f32 = undefined;
        var waves: [painter.max_rows * 2 * 2 * sounder.bins]f32 = undefined;
    };

    /// Before all else. The bytes stay where they are while it is used.
    pub fn read(self: *Maker, f: Files) Error!void {
        gen.weights.file_name = "dit_Q8_0.gguf";
        try self.painter_file.open(f.painter);
        gen.weights.file_name = "vocoder.gguf";
        try self.sounder_file.open(f.sounder);
        try self.reader.open(f.reader, f.pieces);
        self.bytes = f.painter.len + f.sounder.len;
    }
    /// Memory for the networks and for the largest scene.
    pub fn need(self: *Maker, pool: *Pool, on_card: bool) Error!u64 {
        var dry: Device = .{ .pool = pool, .base = 4096, .size = 1 << 50 };
        dry.operand = if (on_card) .f16 else .f32;
        const h: hand.Hand = .{ .d = &dry, .s = undefined };
        try self.bring(&h, on_card, null);
        // One stage works at a time.
        return dry.used + @max(files.Loader.room, @max(reader.work, @max(painter.Painter.need(on_card), sounder.Sounder.need(painter.max_rows))));
    }
    fn bring(self: *Maker, h: *const hand.Hand, on_card: bool, tell: ?*Loading) Error!void {
        var l: files.Loader = .{ .h = h, .file = &self.painter_file, .on_card = on_card, .count = tell == null };
        if (tell) |t| {
            l.context = t;
            l.say = &Loading.say;
        }
        gen.weights.file_name = "dit_Q8_0.gguf";
        try self.painter.load(&l);
        gen.weights.file_name = "vocoder.gguf";
        l.file = &self.sounder_file;
        try self.sounder.load(&l);
    }

    /// Takes the memory and brings the networks there. `memory`: for work
    /// without a card. After an error nothing stays.
    pub fn begin(self: *Maker, pool: *Pool, card: ?*Card, memory: []align(4096) u8, watch: ?Watch, stop: @FieldType(Device, "stop")) Error!void {
        self.whole = try self.need(pool, card != null);
        self.device = if (card) |c| try Device.onCard(pool, c, self.whole) else .onProcessor(pool, memory);
        errdefer self.device.close();
        self.device.stop = stop;
        try self.hand.open(&self.device);
        errdefer self.hand.close();
        // (about one byte for each value)
        var tell: Loading = .{ .watch = watch, .total = self.bytes };
        try self.bring(&self.hand, card != null, &tell);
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
    pub fn end(self: *Maker) void {
        self.hand.close();
        self.device.close();
    }

    /// `out`: room for max_samples.
    pub fn make(self: *Maker, a: *const Ask, watch: ?Watch, out: []f32) (Error || error{TooLong})!Made {
        const d = &self.device;
        const mark = d.used;
        defer d.used = mark;
        const text = compose(&a.words, &S.text) orelse return error.TooLong;
        const split = self.reader.split(text, &S.ids);
        if (watch) |w| try w.say(w.context, .read, 0, 1);
        // (the "<" of each mark is one)
        const unknown = std.mem.countScalar(u32, split.ids, reader.unknown) -| std.mem.count(u8, text, "<|");
        const rows = S.rows[0 .. split.ids.len * reader.wide];
        try self.reader.read(d, split.ids, rows);
        const found = try self.painter.adapt(&self.hand, rows);
        const n = rowsFor(if (a.seconds > 0) a.seconds else found);
        const x = S.x[0 .. n * painter.latent];
        gen.schedule.noise(a.seed, x);
        {
            const inside = d.used;
            defer d.used = inside;
            try self.painter.begin(&self.hand, rows, a.steps);
            for (0..a.steps) |i| {
                if (watch) |w| try w.say(w.context, .paint, i, a.steps);
                try self.painter.advance(&self.hand, x, i, a.guidance, S.way[0 .. 2 * x.len]);
            }
            if (watch) |w| try w.say(w.context, .paint, a.steps, a.steps);
        }
        if (watch) |w| try w.say(w.context, .sound, 0, 1);
        const sound = out[0 .. n * sounder.frame];
        try self.speak(x, sound);
        return .{ .sound = sound, .seconds = found, .cut = split.cut, .unknown = unknown };
    }
    pub fn speak(self: *Maker, x: []const f32, out: []f32) Error!void {
        const waves = S.waves[0 .. x.len / painter.latent * 2 * 2 * sounder.bins];
        try self.sounder.hear(&self.hand, x, waves);
        for (waves) |z| if (!std.math.isFinite(z)) return error.NotSound;
        sounder.wavesToSound(waves, out);
    }
};
fn rowsFor(seconds: f32) usize {
    return @intFromFloat(std.math.clamp(@round(seconds * painter.per_second), painter.per_second, painter.max_rows));
}

test "scenes: words with their marks, in the model's order" {
    const t = std.testing;
    var buf: [200]u8 = undefined;
    try t.expectEqualStrings("<|caption|> A dog barks. <|asr|> Come here! <|sfx|> barking <|env|> a yard", compose(&.{ .caption = " A dog barks.\n", .place = "a yard", .said = "Come here!", .sounds = "barking", .music = "  " }, &buf).?);
    try t.expectEqualStrings("<|caption|> Rain.", compose(&.{ .caption = "Rain." }, &buf).?);
    try t.expect(compose(&.{ .caption = &@as([200]u8, @splat('x')) }, &buf) == null);
}
test "scenes: how many rows for how long" {
    const t = std.testing;
    try t.expectEqual(@as(usize, 250), rowsFor(10));
    try t.expectEqual(@as(usize, 25), rowsFor(0.2));
    try t.expectEqual(@as(usize, painter.max_rows), rowsFor(60));
}
