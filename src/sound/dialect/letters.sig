//! Letters to the numbers that the network reads, how long a text will be,
//! and where a long one is cut.
//!
//! After F5-TTS (MIT License, Copyright (c) 2024 Yushen CHEN) and Habibi-TTS
//! (MIT License, Copyright (c) 2026 Yushen CHEN): utils_infer.py and utils.py;
//! written anew here. Other than there: Arabic marks end a sentence too, and
//! a sentence that is too long is cut at a blank and not left as it is.
const std = @import("std");
const weights = @import("image_gen").weights;

pub const most_known = 4096;
/// Letters of the voice's words and of a piece of the text together.
pub const most = 2048;

/// The model for all dialects is told the dialect by a sign before the text,
/// which it stands around: "⑧〈...〉". 0: it goes by the voice's recording.
pub fn signOf(dialect: u4) u21 {
    return if (dialect == 0) 0x24ea else @as(u21, 0x245f) + dialect;
}
const open_sign = 0x3008;
const close_sign = 0x3009;
/// These are for the model alone: in a text of the user they say nothing.
fn isSign(c: u21) bool {
    return switch (c) {
        0x2460...0x2473, 0x24ea, open_sign, close_sign => true,
        else => false,
    };
}

/// "vocab.txt": one letter to a line, or a sound of Chinese with several,
/// which no letter of a text is.
pub const Letters = struct {
    letter: [most_known]u21 = undefined,
    number: [most_known]u16 = undefined,
    n: usize = 0,
    /// Lines of the file.
    lines: usize = 0,

    pub fn read(l: *Letters, bytes: []const u8) weights.Error!void {
        l.n = 0;
        l.lines = 0;
        var each = std.mem.splitScalar(u8, bytes, '\n');
        while (each.next()) |raw| {
            // (behind the last break of a line there is nothing)
            if (each.peek() == null and raw.len == 0) break;
            if (l.lines == most_known - 1) return weights.wrong("more than {d} letters", .{most_known - 1});
            defer l.lines += 1;
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0) continue;
            const size = std.unicode.utf8ByteSequenceLength(line[0]) catch return weights.wrong("line {d} is no text", .{l.lines + 1});
            if (size != line.len) continue;
            l.letter[l.n] = std.unicode.utf8Decode(line) catch return weights.wrong("line {d} is no text", .{l.lines + 1});
            l.number[l.n] = @intCast(l.lines);
            l.n += 1;
        }
        if (l.lines == 0 or l.of(' ') != 0) return weights.wrong("the first letter is not the blank", .{});
    }
    /// Null: the network does not know it. Of two lines the last counts.
    pub fn of(l: *const Letters, letter: u21) ?u16 {
        var i = l.n;
        while (i != 0) {
            i -= 1;
            if (l.letter[i] == letter) return l.number[i];
        }
        return null;
    }
    /// Before and behind what is said in the dialect of `sign`. Null: the
    /// model does not know it.
    pub fn around(l: *const Letters, sign: u21) ?struct { before: [2]u16, behind: u16 } {
        return .{ .before = .{ l.of(sign) orelse return null, l.of(open_sign) orelse return null }, .behind = l.of(close_sign) orelse return null };
    }
    /// Behind what `out` holds already; returns how many there are then.
    /// What is not known gives way to its like, small marks over a letter
    /// are left out, and all else becomes a blank and is counted.
    pub fn write(l: *const Letters, text: []const u8, out: *[most]u16, have: usize, unknown: *usize) error{ TooLong, NotText }!usize {
        var n = have;
        var it = (std.unicode.Utf8View.init(text) catch return error.NotText).iterator();
        while (it.nextCodepoint()) |c| {
            const own: ?u16 = if (isSign(c)) null else (l.of(c) orelse l.of(like(c)));
            const number: u16 = own orelse blk: {
                if (small(c)) continue;
                unknown.* += 1;
                break :blk 0;
            };
            if (n == out.len) return error.TooLong;
            out[n] = number;
            n += 1;
        }
        return n;
    }
    /// The list of standard Arabic has no Arabic comma, question mark or
    /// digits; the others do.
    fn like(c: u21) u21 {
        return switch (c) {
            // (a line's end is a blank for the voice)
            '\n', '\r', '\t', 0xa0 => ' ',
            0x060c, 0x061b, ';' => ',',
            0x061f => '?',
            0x06d4 => '.',
            0x0660...0x0669 => '0' + (c - 0x0660),
            0x06f0...0x06f9 => '0' + (c - 0x06f0),
            0x201c, 0x201d, 0xab, 0xbb => '"',
            0x2018, 0x2019 => '\'',
            0x2013, 0x2014 => '-',
            else => c,
        };
    }
    /// Vowels and doubling written over a letter, the stretching line, and
    /// marks that nobody sees.
    fn small(c: u21) bool {
        return switch (c) {
            0x0640, 0x064b...0x065f, 0x0670, 0x06d6...0x06dc, 0x200b...0x200f, 0xfeff => true,
            else => false,
        };
    }
};

/// Rows that a text will take, from how fast the voice's recording speaks.
/// Very short ones get more than three times as much.
pub fn rowsFor(text: usize, voice_rows: usize, voice_text: usize, speed: f64) usize {
    const own = if (text < 10) speed * 0.3 else speed;
    const f = struct {
        fn f(x: usize) f64 {
            return @floatFromInt(x);
        }
    }.f;
    return @intFromFloat(@min(1e6, f(voice_rows) / f(@max(1, voice_text)) * f(text) / own));
}
/// Bytes of a piece: with the voice's recording it is `whole` seconds long.
pub fn pieceFor(voice_text: usize, voice_seconds: f64, whole: f64, speed: f64) usize {
    const bytes = @as(f64, @floatFromInt(voice_text)) / voice_seconds * (whole - voice_seconds) * speed;
    return @intFromFloat(std.math.clamp(bytes, 24, 1200));
}

/// Pieces of a text of at most so many bytes, cut behind a sentence if there
/// is one, else at a blank.
pub const Pieces = struct {
    text: []const u8,
    most: usize,
    at: usize = 0,

    pub fn next(p: *Pieces) ?[]const u8 {
        while (p.at < p.text.len and blank(p.text[p.at])) p.at += 1;
        const rest = p.text[p.at..];
        if (std.mem.trimEnd(u8, rest, " \t\r\n").len <= p.most) {
            p.at = p.text.len;
            const all = std.mem.trimEnd(u8, rest, " \t\r\n");
            return if (all.len == 0) null else all;
        }
        var sentence: usize = 0;
        var word: usize = 0;
        var i: usize = 0;
        while (i < rest.len and i <= p.most) : (i += 1) if (blank(rest[i])) {
            word = i;
            if (ends(rest[0..i])) sentence = i;
        };
        // (a sentence of a word or two is spoken worse than a cut one)
        var to = if (sentence * 3 >= p.most) sentence else word;
        if (to == 0) {
            // One word longer than that: between two letters.
            to = p.most;
            while (to > 1 and rest[to] & 0xc0 == 0x80) to -= 1;
        }
        p.at += to;
        return std.mem.trimEnd(u8, rest[0..to], " \t\r\n");
    }
    fn blank(c: u8) bool {
        return c == ' ' or c == '\t' or c == '\r' or c == '\n';
    }
    fn ends(x: []const u8) bool {
        for ([_][]const u8{ ".", "!", "?", ";", ":", ",", "؟", "،", "؛", "۔", "…" }) |mark| if (std.mem.endsWith(u8, x, mark)) return true;
        return false;
    }
};

test "dialects: letters by their lines, and unknown ones" {
    const t = std.testing;
    const S = struct {
        var l: Letters = .{};
        var out: [most]u16 = undefined;
    };
    try S.l.read(" \na\nzhong1\nب\na\n");
    try t.expectEqual(@as(usize, 5), S.l.lines);
    try t.expectEqual(@as(?u16, 4), S.l.of('a'));
    try t.expectEqual(@as(?u16, 3), S.l.of('ب'));
    var unknown: usize = 0;
    const n = try S.l.write("ab\nب", &S.out, 0, &unknown);
    try t.expectEqualSlices(u16, &.{ 4, 0, 0, 3 }, S.out[0..n]);
    try t.expectEqual(@as(usize, 1), unknown);
    // A question mark of Arabic is one of Latin; a vowel mark is left out.
    try S.l.read(" \n?\n7\n\u{628}\n");
    unknown = 0;
    const m = try S.l.write("\u{628}\u{64e}\u{61f}\u{667}", &S.out, 0, &unknown);
    try t.expectEqualSlices(u16, &.{ 3, 1, 2 }, S.out[0..m]);
    try t.expectEqual(@as(usize, 0), unknown);
    try t.expectError(error.NotText, S.l.write("\xff", &S.out, 0, &unknown));
    try t.expectError(error.WrongModel, S.l.read("a\n \n"));
}
test "dialects: the sign of a dialect" {
    const t = std.testing;
    const S = struct {
        var l: Letters = .{};
        var out: [most]u16 = undefined;
    };
    try t.expectEqual(@as(u21, '⓪'), signOf(0));
    try t.expectEqual(@as(u21, '①'), signOf(1));
    try t.expectEqual(@as(u21, '⑫'), signOf(12));
    try S.l.read(" \na\n⓪\n⑧\n〈\n〉\n");
    const got = S.l.around(signOf(8)).?;
    try t.expectEqualSlices(u16, &.{ 3, 4 }, &got.before);
    try t.expectEqual(@as(u16, 5), got.behind);
    try t.expect(S.l.around(signOf(9)) == null);
    // A user can not give one.
    var unknown: usize = 0;
    const n = try S.l.write("⑧a〉", &S.out, 0, &unknown);
    try t.expectEqualSlices(u16, &.{ 0, 1, 0 }, S.out[0..n]);
    try t.expectEqual(@as(usize, 2), unknown);
}
test "dialects: a text's length and its pieces" {
    const t = std.testing;
    // 375 rows for 100 bytes: 3.75 for each.
    try t.expectEqual(@as(usize, 150), rowsFor(40, 375, 100, 1));
    try t.expectEqual(@as(usize, 300), rowsFor(40, 375, 100, 0.5));
    try t.expectEqual(@as(usize, 100), rowsFor(8, 375, 100, 1));
    try t.expectEqual(@as(usize, 450), pieceFor(100, 4, 22, 1));
    var p: Pieces = .{ .text = " One, two. Three four five", .most = 12 };
    for ([_][]const u8{ "One, two.", "Three four", "five" }) |want| try t.expectEqualStrings(want, p.next().?);
    try t.expectEqual(@as(?[]const u8, null), p.next());
    p = .{ .text = "بببببب", .most = 5 };
    for ([_][]const u8{ "بب", "بب", "بب" }) |want| try t.expectEqualStrings(want, p.next().?);
}
