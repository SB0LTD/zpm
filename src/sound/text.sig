//! Text before it is spoken: pieces that are spoken in one go, how a voice is
//! described to the model, and which words of a recording are to change.
const std = @import("std");
const pieces = @import("speech_pieces");

/// Bytes spoken in one go: long enough for a sentence's melody to lead into
/// the next one, short enough that a slip costs little to make again.
const joined = 280;

pub const Piece = pieces.Piece;

/// The text's sentences, short ones together, never over the end of a
/// paragraph.
pub const Cutter = struct {
    inner: pieces.Cutter,

    pub fn of(text: []const u8) Cutter {
        return .{ .inner = .{ .text = text } };
    }
    pub fn next(self: *Cutter) ?Piece {
        var all = self.one() orelse return null;
        while (all.pause_ms < paragraph_pause) {
            var ahead = self.*;
            const more = ahead.one() orelse break;
            const len = @intFromPtr(more.text.ptr) + more.text.len - @intFromPtr(all.text.ptr);
            const between = all.text.ptr[all.text.len .. len - more.text.len];
            if (std.mem.indexOfScalar(u8, between, '\n') != null) {
                all.pause_ms = paragraph_pause;
                break;
            }
            if (len > joined) break;
            all = .{ .text = all.text.ptr[0..len], .pause_ms = more.pause_ms };
            self.* = ahead;
        }
        return all;
    }
    const paragraph_pause = 450;
    fn one(self: *Cutter) ?Piece {
        while (self.inner.next({}, short)) |p| if (pieces.spoken(p.text)) return p;
        return null;
    }
    fn short(_: void, text: []const u8) bool {
        return text.len <= joined;
    }
};

/// "(style)text" as one line, which is how the model was taught to take a
/// description. Brackets inside a style would end it early and are left out.
/// Null: too long for `out`.
pub fn line(style: []const u8, text: []const u8, out: []u8) ?[]const u8 {
    var w: Line = .{ .out = out };
    if (std.mem.trim(u8, style, " \r\n\t").len != 0) {
        w.raw("(") orelse return null;
        w.words(style, true) orelse return null;
        w.raw(")") orelse return null;
    }
    w.words(text, false) orelse return null;
    return out[0..w.n];
}
const Line = struct {
    out: []u8,
    n: usize = 0,

    fn raw(w: *Line, s: []const u8) ?void {
        if (s.len > w.out.len - w.n) return null;
        @memcpy(w.out[w.n..][0..s.len], s);
        w.n += s.len;
    }
    /// Blanks and ends of lines become one blank each.
    fn words(w: *Line, s: []const u8, no_brackets: bool) ?void {
        var it = std.mem.tokenizeAny(u8, s, " \t\r\n");
        var first = true;
        while (it.next()) |word| {
            if (!first) w.raw(" ") orelse return null;
            first = false;
            var i: usize = 0;
            while (i < word.len) {
                const k = @min(word.len - i, std.unicode.utf8ByteSequenceLength(word[i]) catch 1);
                const letter = word[i..][0..k];
                i += k;
                if (no_brackets and (letter[0] == '(' or letter[0] == ')' or std.mem.eql(u8, letter, "（") or std.mem.eql(u8, letter, "）"))) continue;
                w.raw(letter) orelse return null;
            }
        }
    }
};

/// Where two texts differ, by whole words: both begin with `before` and end
/// with `after`, the words between are `was` in one and `now` in the other.
pub const Change = struct { before: []const u8, was: []const u8, now: []const u8, after: []const u8 };
pub fn change(old: []const u8, new: []const u8) Change {
    const a = std.mem.trim(u8, old, " \t\r\n");
    const b = std.mem.trim(u8, new, " \t\r\n");
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        const x = wordAt(a, i);
        const y = wordAt(b, j);
        if (x.len == 0 or !std.mem.eql(u8, x, y)) break;
        i = end(a, x);
        j = end(b, y);
    }
    var k = a.len;
    var l = b.len;
    while (true) {
        const x = wordBefore(a, i, k);
        const y = wordBefore(b, j, l);
        if (x.len == 0 or !std.mem.eql(u8, x, y)) break;
        k = @intFromPtr(x.ptr) - @intFromPtr(a.ptr);
        l = @intFromPtr(y.ptr) - @intFromPtr(b.ptr);
    }
    const blanks = " \t\r\n";
    return .{ .before = std.mem.trim(u8, a[0..i], blanks), .was = std.mem.trim(u8, a[i..k], blanks), .now = std.mem.trim(u8, b[j..l], blanks), .after = std.mem.trim(u8, a[k..], blanks) };
}
fn blank(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}
fn wordAt(s: []const u8, from: usize) []const u8 {
    var i = from;
    while (i < s.len and blank(s[i])) i += 1;
    const start = i;
    while (i < s.len and !blank(s[i])) i += 1;
    return s[start..i];
}
/// The last word of s[from..to].
fn wordBefore(s: []const u8, from: usize, to: usize) []const u8 {
    var i = to;
    while (i > from and blank(s[i - 1])) i -= 1;
    const last = i;
    while (i > from and !blank(s[i - 1])) i -= 1;
    return s[i..last];
}
fn end(s: []const u8, word: []const u8) usize {
    return @intFromPtr(word.ptr) - @intFromPtr(s.ptr) + word.len;
}

test "text: sentences go together, paragraphs do not" {
    const t = std.testing;
    var c: Cutter = .of("This is the first sentence, which is not short. This is the second one, as long.\nA title\n\n---\nThe end.");
    const first = c.next().?;
    try t.expectEqualStrings("This is the first sentence, which is not short. This is the second one, as long.", first.text);
    try t.expectEqualStrings("A title", c.next().?.text);
    try t.expectEqualStrings("The end.", c.next().?.text);
    try t.expect(c.next() == null);
    c = .of("This sentence has forty letters or more. " ** 12);
    var n: usize = 0;
    while (c.next()) |p| {
        try t.expect(p.text.len <= joined);
        n += std.mem.count(u8, p.text, "sentence");
    }
    try t.expectEqual(@as(usize, 12), n);
}

test "text: a line for the model" {
    const t = std.testing;
    var out: [100]u8 = undefined;
    try t.expectEqualStrings("(warm, slow voice)Hello there, you.", line(" warm, (slow)\nvoice ", "Hello  there,\n you. ", &out).?);
    try t.expectEqualStrings("(Hello)", line("  ", "(Hello)", &out).?);
    try t.expect(line("", "x" ** 101, &out) == null);
}

test "text: what changed" {
    const t = std.testing;
    const x = change("I like the red car very much.", "I like the old blue car very much. ");
    try t.expectEqualStrings("I like the", x.before);
    try t.expectEqualStrings("red", x.was);
    try t.expectEqualStrings("old blue", x.now);
    try t.expectEqualStrings("car very much.", x.after);
    const same = change("a b", "a b");
    try t.expect(same.was.len == 0 and same.now.len == 0 and same.after.len == 0);
    // A word said twice is not counted twice.
    const twice = change("no no", "no");
    try t.expectEqualStrings("no", twice.before);
    try t.expectEqualStrings("no", twice.was);
    try t.expectEqualStrings("", twice.now);
}
