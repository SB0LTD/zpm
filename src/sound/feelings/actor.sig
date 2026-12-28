//! A text said by a voice with a feeling: ZONOS3-Mini (weights Apache-2.0,
//! Zyphra) with ZAC-1's decoder (Apache-2.0, Zyphra), on the processor.
//!
//!   the voice   impression: a recording -> 192 numbers, which feelings.sig
//!               moves
//!   a piece     letters -> thinker and chooser, row by row -> sounder
//!
//! What stands before the words, how the codes of a row lie one row apart
//! from book to book, and where a text ends are as in src/zonos3/tts/ of
//! https://github.com/Zyphra/ZONOS3-Mini (MIT License, Copyright (c) 2026
//! Zyphra, Inc.: prompt.py, stream.py, reference/synth.py).
const std = @import("std");
const gen = @import("image_gen");
const Pool = @import("task_pool").Pool;
pub const numbers = @import("numbers.sig");
pub const letters = @import("letters.sig");
pub const thinker = @import("thinker.sig");
pub const chooser = @import("chooser.sig");
pub const sounder = @import("sounder.sig");
pub const impression = @import("impression.sig");
pub const feelings = @import("feelings.sig");
const books = thinker.books;
const weights = gen.weights;

pub const Error = weights.Error || gen.device.Error || error{ TooLong, NotText, Cancelled };
pub const rate = sounder.rate;
pub const Voice = feelings.Voice;
/// Bytes of a piece at most (text.sig's cutter makes shorter ones).
pub const max_piece = 400;
/// Samples of a piece at most.
pub const max_samples = sounder.max_frames * sounder.frame;
/// Rows a second.
pub const pace = 15;

/// Rows of silence between the words and the sound, as it was taught.
const quiet = 3;
const quiet_row = [books]u16{ 1918, 746, 3544, 234, 1267, 2914, 3944, 2849, 326, 1337 };
const max_rows = sounder.max_frames + books;

pub const Files = struct {
    /// model.safetensors
    thinker: []const u8,
    /// tokenizer.json
    letters: []const u8,
    /// zac-1-decoder-keep2_plain.safetensors
    sounder: []const u8,
};
pub const room_bytes = @max(impression.room_bytes, sounder.room_bytes);

pub const Phase = enum { tell, speak };
pub const Watch = struct {
    context: *anyopaque,
    say: *const fn (*anyopaque, Phase, done: u64, total: u64) error{Cancelled}!void,
};
pub const Ask = struct {
    wish: chooser.Wish = .{},
    seed: u64 = 0,
};

/// Keep it static: about 40 MB.
pub const Actor = struct {
    pool: *Pool,
    file: thinker.File,
    sound_file: sounder.File,
    letters: letters.Letters,
    thinker: thinker.Thinker,
    impression: impression.Impression,
    sounder: sounder.Sounder,
    fits: [books * thinker.book]f32,
    rows: [max_rows][books]u16,
    codes: [sounder.max_frames][books]u16,

    /// The files' bytes stay where they are while it is used.
    pub fn open(self: *Actor, f: Files, pool: *Pool, memory: []align(4096) u8) Error!void {
        self.pool = pool;
        weights.file_name = "tokenizer.json";
        self.letters.open(f.letters) catch return error.WrongModel;
        weights.file_name = "zac-1-decoder-keep2_plain.safetensors";
        self.sound_file = .{};
        try self.sound_file.open(f.sounder);
        try self.sounder.open(&self.sound_file, pool, memory);
        weights.file_name = "model.safetensors";
        self.file = .{};
        try self.file.open(f.thinker);
        try self.thinker.open(&self.file, pool);
        try self.impression.open(&self.file, pool, memory);
    }

    /// A recording's voice, of samples at `impression.rate`.
    pub fn learn(self: *Actor, x: []const f32, v: *Voice) Error!void {
        return self.impression.listen(x, v);
    }

    /// All that is read before the first row of sound. `ids` begin and end
    /// with their marks.
    pub fn lead(self: *Actor, v: *const Voice, ids: []const u32) void {
        const t = &self.thinker;
        t.clear();
        t.voice(v);
        t.condition(thinker.open_loudness);
        t.condition(thinker.open_reach);
        t.condition(thinker.open_pace);
        for (ids) |id| t.told(id);
        for (self.rows[0..quiet], 0..) |*row, r| {
            quietRow(r, row);
            t.read(thinker.no_word, row);
        }
    }

    pub const Said = struct {
        sound: []f32,
        /// It found no end of its own.
        endless: bool,
    };
    /// One piece of a text. `out` holds `max_samples`.
    pub fn say(self: *Actor, v: *const Voice, text: []const u8, a: *const Ask, watch: ?Watch, stop: ?gen.device.Stop, out: []f32) Error!Said {
        if (text.len > max_piece) return error.TooLong;
        var room: [letters.max_text]u32 = undefined;
        const ids = try self.letters.encode(text, &room);
        // Slow speech has 6.5 bytes a second.
        const most: usize = @min(sounder.max_frames - quiet, 90 + 3 * text.len);
        // The voice, three conditions and the rows of silence stand there too.
        if (ids.len + 4 + quiet + most + books > thinker.max_rows) return error.TooLong;
        self.lead(v, ids);
        var dice: chooser.Dice = .of(a.seed);
        var n: usize = quiet;
        var last: ?usize = null;
        var after: usize = 0;
        while (n < quiet + most) {
            if (stop) |x| if (x.now()) return error.Cancelled;
            if (watch) |w| try w.say(w.context, .tell, @min(n - quiet, text.len * 15 / 13), text.len * 15 / 13);
            self.thinker.next(&self.fits);
            const row = &self.rows[n];
            for (row, 0..) |*code, b| code.* = chooser.draw(self.fits[b * thinker.book ..][0..thinker.book], b, self.rows[quiet..n], &a.wish, &dice);
            n += 1;
            if (endOf(row, n - 1)) |at| last = @min(last orelse at, at);
            if (last != null) {
                after += 1;
                // The last book's codes of the last row have come.
                if (after > books) break;
            }
            self.thinker.read(thinker.no_word, row);
        }
        const frames = straighten(self.rows[0..n], last, &self.codes);
        if (watch) |w| try w.say(w.context, .speak, 0, 1);
        if (frames.len == 0) return .{ .sound = out[0..0], .endless = last == null };
        const sound = try self.sounder.play(frames, stop, out);
        sounder.soften(sound);
        return .{ .sound = sound, .endless = last == null };
    }
};

/// Row r of silence, each book one row later than the one before it.
fn quietRow(r: usize, out: *[books]u16) void {
    for (out, quiet_row, 0..) |*code, q, b| code.* = if (b > r) thinker.nothing else q;
}
/// The frame of sound that row r says is the first after the end.
fn endOf(row: *const [books]u16, r: usize) ?usize {
    var b: usize = books;
    while (b > 0) {
        b -= 1;
        if (row[b] == thinker.over) return r -| b;
    }
    return null;
}
/// Rows as they were said to frames with all books of the same moment.
fn straighten(rows: []const [books]u16, last: ?usize, out: *[sounder.max_frames][books]u16) [][books]u16 {
    const n: usize = @min(rows.len -| (books - 1), last orelse rows.len, out.len);
    for (out[0..n], 0..) |*frame, f| for (frame, 0..) |*code, b| {
        code.* = rows[f + b][b];
        // (an end can not stand before `last`; a wrong code would read
        // beyond the table)
        if (code.* >= thinker.codes) code.* = 0;
    };
    return out[0..n];
}

test "feelings actor: books lie one row apart" {
    const t = std.testing;
    const S = struct {
        var out: [sounder.max_frames][books]u16 = undefined;
    };
    var rows: [quiet + 14][books]u16 = undefined;
    for (rows[0..quiet], 0..) |*row, r| quietRow(r, row);
    try t.expectEqual([books]u16{ 1918, 746, thinker.nothing, thinker.nothing, thinker.nothing, thinker.nothing, thinker.nothing, thinker.nothing, thinker.nothing, thinker.nothing }, rows[1]);
    // Frame f, book b has the code 100 f + b.
    for (rows[quiet..], quiet..) |*row, r| for (row, 0..) |*code, b| {
        code.* = if (r < b) thinker.nothing else @intCast(100 * (r - b) + b);
    };
    const all = straighten(&rows, null, &S.out);
    try t.expectEqual(@as(usize, rows.len - 9), all.len);
    for (all[quiet..], quiet..) |frame, f| for (frame, 0..) |code, b| try t.expectEqual(@as(u16, @intCast(100 * f + b)), code);
    try t.expectEqual([_]u16{ 1918, 746, 3544 }, all[0][0..3].*);
    // The end in books 2 and 4 of row 9: frame 5 is the first that is none.
    rows[9][2] = thinker.over;
    rows[9][4] = thinker.over;
    try t.expectEqual(@as(?usize, 5), endOf(&rows[9], 9));
    try t.expectEqual(@as(?usize, null), endOf(&rows[8], 8));
    try t.expectEqual(@as(usize, 5), straighten(&rows, 5, &S.out).len);
}
