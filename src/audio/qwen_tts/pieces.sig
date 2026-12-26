//! Cuts a text into pieces short enough for one breath of the model: at the
//! ends of sentences, else at a comma, else between words.
const std = @import("std");

pub const Piece = struct {
    text: []const u8,
    /// Silence after it.
    pause_ms: u32,
};

/// Bytes a piece has at most; a caller with a finer measure gives `fits`.
pub const max_bytes = 400;
/// Shorter sentences go together with the next one.
const short = 40;

pub const Cutter = struct {
    text: []const u8,
    at: usize = 0,

    /// `fits(context, piece)`: is it short enough? Null at the end.
    pub fn next(self: *Cutter, context: anytype, comptime fits: fn (@TypeOf(context), []const u8) bool) ?Piece {
        while (self.at < self.text.len and blank(self.text[self.at])) self.at += 1;
        const rest = self.text[self.at..];
        if (rest.len == 0) return null;
        var best: usize = 0;
        var weight: Break = .none;
        var end: usize = 0;
        while (end < rest.len) {
            const kind, const after = breakAt(rest, end);
            end = after;
            if (kind == .none and end != rest.len) continue;
            const piece = trim(rest[0..end]);
            if (piece.len > max_bytes or !fits(context, piece)) break;
            // A later break is better unless it is a weaker one.
            if (@backingInt(kind) >= @backingInt(weight) or end == rest.len) {
                best = end;
                weight = if (end == rest.len) .paragraph else kind;
            }
            if (weight == .paragraph or (kind == .sentence and piece.len >= short)) break;
        }
        if (best == 0) {
            // One word without an end: by letters.
            end = 0;
            while (end < rest.len) {
                const step = std.unicode.utf8ByteSequenceLength(rest[end]) catch 1;
                if (end + step > @min(rest.len, max_bytes) or (end != 0 and !fits(context, rest[0 .. end + step]))) break;
                end += step;
            }
            best = @max(end, 1);
        }
        self.at += best;
        return .{ .text = trim(rest[0..best]), .pause_ms = switch (weight) {
            .paragraph => 450,
            .sentence => 200,
            .clause => 80,
            else => 0,
        } };
    }
};

/// Is there a letter or a digit in it?
pub fn spoken(text: []const u8) bool {
    for (text) |c| if (std.ascii.isAlphanumeric(c)) return true;
    var it = (std.unicode.Utf8View.init(text) catch return false).iterator();
    while (it.nextCodepoint()) |c| if (c >= 0xc0 and !(c >= 0x2000 and c < 0x3040)) return true;
    return false;
}

const Break = enum(u8) { none, word, clause, sentence, paragraph };

/// The kind of break at `i`, and where the text goes on.
fn breakAt(text: []const u8, i: usize) struct { Break, usize } {
    const step = @min(text.len - i, std.unicode.utf8ByteSequenceLength(text[i]) catch 1);
    const c = text[i..][0..step];
    const after = i + step;
    if (c[0] == '\n') return .{ .paragraph, after };
    if (c[0] == ' ' or c[0] == '\t') return .{ .word, after };
    // Full width marks need no space.
    for ([_][]const u8{ "。", "！", "？" }) |m| if (std.mem.eql(u8, c, m)) return .{ .sentence, after };
    for ([_][]const u8{ "，", "、", "；", "：" }) |m| if (std.mem.eql(u8, c, m)) return .{ .clause, after };
    const ends = c[0] == '.' or c[0] == '!' or c[0] == '?' or std.mem.eql(u8, c, "…");
    const pauses = c[0] == ',' or c[0] == ';' or c[0] == ':';
    if (!ends and !pauses) return .{ .none, after };
    // Closing quotes and brackets belong to it.
    var k = after;
    while (k < text.len) {
        const q = std.unicode.utf8ByteSequenceLength(text[k]) catch 1;
        const m = text[k..@min(text.len, k + q)];
        for ([_][]const u8{ "\"", "'", ")", "]", "”", "’", "»", "“", ".", "!", "?" }) |x| {
            if (std.mem.eql(u8, m, x)) break;
        } else break;
        k += q;
    }
    if (k == text.len) return .{ .sentence, k };
    if (!blank(text[k])) return .{ .none, after };
    return .{ if (ends) .sentence else .clause, k };
}

fn blank(c: u8) bool {
    return c == ' ' or c == '\n' or c == '\t' or c == '\r';
}
fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \n\t\r");
}

test "sentences, commas, words, letters" {
    const t = std.testing;
    const F = struct {
        fn under60(_: void, s: []const u8) bool {
            return s.len <= 60;
        }
        fn expect(text: []const u8, want: []const []const u8) !void {
            var c: Cutter = .{ .text = text };
            for (want) |w| try t.expectEqualStrings(w, c.next({}, under60).?.text);
            try t.expect(c.next({}, under60) == null);
        }
    };
    try F.expect("One. Two is here, and it is long enough to stand alone. Three costs 3.50 euros!", &.{ "One. Two is here, and it is long enough to stand alone.", "Three costs 3.50 euros!" });
    try F.expect("He said \"go.\" Then a very long sentence, which has a comma or two, goes on and on until nobody listens", &.{ "He said \"go.\"", "Then a very long sentence, which has a comma or two,", "goes on and on until nobody listens" });
    try F.expect("Title\n\nText", &.{ "Title", "Text" });
    try F.expect("你好。" ** 9, &.{ "你好。" ** 5, "你好。" ** 4 });
    try F.expect("x" ** 130, &.{ "x" ** 60, "x" ** 60, "x" ** 10 });
    try F.expect(" \n ", &.{});
    try t.expect(spoken("été") and spoken("你") and spoken("7") and !spoken("— … ***"));
}
