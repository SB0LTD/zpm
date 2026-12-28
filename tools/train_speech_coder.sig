//! What turns the recordings and texts of a run on speech into numbers: the
//! listener, the voice's likeness and the letters of Chatterbox, from
//! `src/sound`, exactly as they work when it speaks. It lies here and not in
//! `src/train`, so that programs which train texts and pictures alone need
//! none of it.
//!
//! The networks come into memory with the first recording that is not on the
//! disk yet, and `close` gives all of it back before the training.
const std = @import("std");
const sound = @import("sound_gen");
const train = @import("train");
const Pool = @import("task_pool").Pool;
const files = train.files;
const gen = sound.gen;
const speech = sound.speech;
const converter = sound.converter;

const low_rate = sound.sound_in.RATE;
/// Of a recording, with its silence.
const max_seconds = 60;
/// Left to the desktop.
const spare = 300 << 20;
/// Changes when the same recording gives other numbers than before.
const way = 1;

comptime {
    // Both sides speak of the same network.
    const own = train.speech_model;
    std.debug.assert(own.voice_rows == @typeInfo(@FieldType(speech.teller.Voice, "rows")).array.len / speech.teller.wide);
    std.debug.assert(own.sounds == speech.teller.sounds and own.stop == speech.teller.stop);
    std.debug.assert(own.most_letters == speech.teller.max_text and own.most_numbers == speech.teller.max_said);
    std.debug.assert(converter.frame_in * own.per_second == low_rate);
}

const Static = struct {
    var maker: converter.Converter = undefined;
    var teller: speech.teller.Teller = undefined;
    var impression: speech.impression.Impression = undefined;
    var letters: speech.letters.Letters = undefined;
    var card: gen.device.Card = undefined;
    var room: [max_seconds * low_rate]f32 = undefined;
    var ids: [speech.teller.max_text]u16 = undefined;
    var said: [speech.teller.max_said]u16 = undefined;
    var voice: speech.teller.Voice = undefined;
    // Of a sample.
    var painted: converter.Voice = undefined;
    var high: [converter.max_voice * converter.frame_out]f32 = undefined;
    var rows: [most_said * converter.flow.rows_each * converter.ears.pitches]f32 = undefined;
    var hz: [most_said * converter.flow.rows_each]f32 = undefined;
    var sound_out: [most_said * converter.frame_out]f32 = undefined;
};
const most_said = train.speech_sample.most_numbers;
const Part = enum { listener, impression, teller, letters, chinese };

pub const Coder = struct {
    /// Of the sound that `speak` gives.
    pub const rate = converter.rate;
    /// Of a voice's rows.
    width: usize = speech.teller.wide,
    mark: u64 = 0,
    many: bool = false,
    pool: *Pool = undefined,
    on_processor: bool = false,
    maps: [5]files.Map = @splat(.{}),
    /// The listener is in memory.
    awake: bool = false,
    with_card: bool = false,
    memory: ?[]align(4096) u8 = null,

    /// After error.WrongModel `gen.weights` has the file and what is wrong
    /// with it.
    pub fn open(c: *Coder, pool: *Pool, f: *const train.speech_run.Files, on_processor: bool) !void {
        c.* = .{ .pool = pool, .on_processor = on_processor, .many = f.chinese.len > 0 };
        errdefer c.close();
        var h: std.hash.Wyhash = .init(way);
        for (&c.maps, [_][]const u8{ f.listener, f.impression, f.teller, f.letters, f.chinese }, 0..) |*m, path, i| {
            if (path.len == 0) continue;
            m.* = try .open(path);
            // (the letters are read anew by every run)
            if (i <= @backingInt(Part.teller)) h.update(std.mem.asBytes(&markOf(m.bytes)));
        }
        c.mark = h.final();
        gen.weights.file_name = std.fs.path.basename(f.letters);
        Static.letters.open(c.of(.letters)) catch |e| return broken(e);
        if (c.many) {
            gen.weights.file_name = std.fs.path.basename(f.chinese);
            Static.letters.openChinese(c.of(.chinese)) catch |e| return broken(e);
        }
        // Only its first bytes are looked at: this takes no time.
        Static.teller = .{};
        try Static.teller.read(c.of(.teller), c.many);
    }
    fn broken(e: anyerror) gen.weights.Error {
        return gen.weights.wrong("{t}", .{e});
    }
    fn of(c: *const Coder, part: Part) []const u8 {
        return c.maps[@backingInt(part)].bytes;
    }
    pub fn close(c: *Coder) void {
        c.sleep();
        for (&c.maps) |*m| m.close();
    }
    fn sleep(c: *Coder) void {
        if (c.awake) Static.maker.end();
        c.awake = false;
        if (c.with_card) Static.card.close();
        c.with_card = false;
        if (c.memory) |m| gen.System.give(m);
        c.memory = null;
    }
    /// Size, both ends and places between them: enough to tell files of
    /// models apart without reading gigabytes.
    fn markOf(bytes: []const u8) u64 {
        var h: std.hash.Wyhash = .init(bytes.len);
        const piece = 64 << 10;
        for (0..32) |i| {
            const from = (bytes.len -| piece) / 31 * i;
            h.update(bytes[from..@min(bytes.len, from + piece)]);
        }
        h.update(bytes[bytes.len -| piece..]);
        return h.final();
    }

    fn wake(c: *Coder) !void {
        if (c.awake) return;
        errdefer c.sleep();
        try Static.impression.open(c.of(.impression));
        const maker = &Static.maker;
        maker.* = .{};
        try maker.read(c.of(.listener));
        if (!c.on_processor) {
            if (Static.card.open()) |_| {
                c.with_card = true;
            } else |e| switch (e) {
                // The training says so itself when it comes to that.
                error.NoDriver, error.NoCard, error.TooOld => {},
                else => |x| return x,
            }
        }
        const need = try maker.need(c.pool, c.with_card);
        if (c.with_card) {
            if ((try Static.card.memory()).free < need + spare) return error.OutOfMemory;
        } else c.memory = try gen.System.take(std.mem.alignForward(usize, @intCast(need), 4096));
        try maker.begin(c.pool, if (c.with_card) &Static.card else null, c.memory orelse &.{}, null, .{});
        c.awake = true;
    }

    /// The numbers of a text, with the marks around them.
    pub fn letters(c: *Coder, text: []const u8, language: []const u8, out: []u16) ![]const u16 {
        // The English model's letters say nothing of a language.
        const code = if (language.len > 0) language else "en";
        if (if (c.many) !speech.letters.known(code) else !std.mem.eql(u8, code, "en")) return error.NoLanguage;
        const got = Static.letters.encode(text, if (c.many) code else "", out) catch |e| return switch (e) {
            error.TooLong => error.LongText,
            error.NotText => error.NotText,
            else => broken(e),
        };
        const marks: usize = if (c.many) 3 else 2;
        return if (got.len == marks) error.NoText else got;
    }

    /// The numbers of a recording without the silence at its ends, and what
    /// the network goes by when it speaks with this voice.
    pub fn hear(c: *Coder, path: []const u8, numbers: []u16, voice: []f32) ![]const u16 {
        var map = try files.Map.open(path);
        defer map.close();
        const all = try recording(map.bytes, low_rate, &Static.room);
        if (all.len == 0) return error.Silent;
        if (all.len < low_rate) return error.TooShort;
        const n = converter.Converter.framesOf(all.len);
        if (n > @min(numbers.len, Static.said.len)) return error.TooLong;
        try c.wake();
        const Whole = struct {
            x: []const f32,
            pub fn read(w: *@This(), start: usize, out: []f32) void {
                @memcpy(out, w.x[start..][0..out.len]);
            }
        };
        var whole: Whole = .{ .x = all };
        // As speech.learn: the first six seconds are listened to alone.
        const first = try Static.maker.listen(&whole, @min(all.len, speech.teller.max_prompt * converter.frame_in), null, &Static.said);
        var who: [speech.impression.values]f32 = undefined;
        Static.impression.of(c.pool, all, &who);
        try Static.teller.know(c.pool, &who, first, &Static.voice);
        @memcpy(voice, &Static.voice.rows);
        return Static.maker.listen(&whole, all.len, null, numbers);
    }
    /// A recording without the silence at its ends, at another rate.
    pub fn recording(bytes: []const u8, to: u32, out: []f32) ![]const f32 {
        const source = sound.sound_in.Source.open(bytes) catch |e| return switch (e) {
            error.Empty => error.Silent,
            error.Unsupported => error.OtherSound,
            else => error.NotASound,
        };
        const Reader = struct {
            source: sound.sound_in.Source,
            pub fn at(r: *const @This(), i: i64) f32 {
                if (i < 0 or i >= r.source.frames) return 0;
                const n = r.source.info.frameBytes();
                return r.source.info.mono(r.source.data[@as(usize, @intCast(i)) * n ..][0..n]);
            }
        };
        if (source.rate < 4000 or source.rate > 384_000) return error.OtherSound;
        if (source.frames > (max_seconds - 1) * @as(usize, source.rate)) return error.TooLong;
        const reader: Reader = .{ .source = source };
        const part = sound.delivery.raisedLength(@min(source.frames, out.len / to * source.rate), source.rate, to);
        std.debug.assert(part <= out.len);
        return sound.delivery.trim(sound.delivery.atRate(&reader, @min(source.frames, out.len / to * source.rate), source.rate, to, out), to / 20);
    }

    /// What the numbers sound like in the voice of a recording.
    pub fn speak(c: *Coder, numbers: []const u16, path: []const u8, seed: u64) ![]const f32 {
        std.debug.assert(numbers.len <= most_said);
        c.wake() catch |e| {
            if (e != error.OutOfMemory or c.on_processor) return e;
            // The network that learns has the card.
            c.on_processor = true;
            try c.wake();
        };
        const maker = &Static.maker;
        {
            var map = try files.Map.open(path);
            defer map.close();
            // Both begin where the higher one begins to be heard.
            const high = try recording(map.bytes, rate, &Static.high);
            const n: usize = @min(high.len / converter.frame_out, converter.max_voice);
            if (n < converter.min_voice) return error.TooShort;
            const Reader = struct {
                x: []const f32,
                pub fn at(r: *const @This(), i: i64) f32 {
                    return if (i < 0 or i >= r.x.len) 0 else r.x[@intCast(i)];
                }
            };
            const some = high[0 .. n * converter.frame_out];
            const low = sound.delivery.atRate(&Reader{ .x = some }, some.len, rate, low_rate, &Static.room);
            try maker.learn(some, low[0 .. n * converter.frame_in], &Static.painted);
        }
        const rows = Static.rows[0 .. numbers.len * converter.flow.rows_each * converter.ears.pitches];
        const hz = Static.hz[0 .. numbers.len * converter.flow.rows_each];
        try maker.paint(&Static.painted, numbers, &.{ .seed = seed }, null, rows);
        try maker.pitch(rows, hz);
        const out = Static.sound_out[0 .. numbers.len * converter.frame_out];
        try maker.speak(rows, hz, seed, null, out);
        return out;
    }
};
