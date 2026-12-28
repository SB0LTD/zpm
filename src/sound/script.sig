//! A text for several speakers: a line that begins with a numbered speaker,
//! "Speaker 2: Hello", "[2] Hello" or "2: Hello", starts a turn; lines without
//! a number go on with it. Text before the first number is speaker 1. The app
//! shows a text this way and the engine reads it this way.
//! Layer 0: pure computation.
const std = @import("std");

pub const max_speakers = 4;

pub const Turn = struct {
    /// From 1.
    speaker: u32,
    text: []const u8,
};

pub const Turns = struct {
    text: []const u8,
    at: usize = 0,
    speaker: u32 = 1,

    pub fn next(self: *Turns) ?Turn {
        while (self.at < self.text.len) {
            const first = self.line(self.at);
            var from = self.at;
            if (head(first)) |h| {
                self.speaker = h.speaker;
                from += h.len;
            }
            self.at += first.len;
            // Until the next line with a number.
            while (self.at < self.text.len) {
                const more = self.line(self.at);
                if (head(more) != null) break;
                self.at += more.len;
            }
            const said = std.mem.trim(u8, self.text[from..self.at], " \t\r\n");
            if (said.len != 0) return .{ .speaker = self.speaker, .text = said };
        }
        return null;
    }
    fn line(self: *const Turns, from: usize) []const u8 {
        const end = std.mem.indexOfScalarPos(u8, self.text, from, '\n') orelse (self.text.len - 1);
        return self.text[from .. end + 1];
    }
};

const Head = struct { speaker: u32, len: usize };
fn head(line: []const u8) ?Head {
    var i = skip(line, 0);
    const bracket = i < line.len and line[i] == '[';
    if (bracket) i = skip(line, i + 1);
    var named = false;
    for ([_][]const u8{ "speaker", "voice" }) |word| if (std.ascii.startsWithIgnoreCase(line[i..], word)) {
        i = skip(line, i + word.len);
        named = true;
        break;
    };
    if (i == line.len or line[i] < '1' or line[i] > '9') return null;
    const number = line[i] - '0';
    i += 1;
    // "10:" is no speaker, and neither is "1:30 in the morning".
    if (number > max_speakers) return null;
    i = skip(line, i);
    if (bracket) {
        if (i == line.len or line[i] != ']') return null;
        i = skip(line, i + 1);
        if (i < line.len and line[i] == ':') i += 1;
        return .{ .speaker = number, .len = i };
    }
    if (i == line.len or line[i] != ':') return null;
    i += 1;
    if (!named and i < line.len and std.ascii.isDigit(line[i])) return null;
    return .{ .speaker = number, .len = i };
}
fn skip(line: []const u8, from: usize) usize {
    var i = from;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    return i;
}

/// The highest number in the text; 1 for plain text.
pub fn speakers(text: []const u8) u32 {
    var most: u32 = 1;
    var it: Turns = .{ .text = text };
    while (it.next()) |x| most = @max(most, x.speaker);
    return most;
}

test "script: turns, lines that go on, and what only looks like one" {
    const t = std.testing;
    var it: Turns = .{ .text = "Before.\nSpeaker 1: Hello.\nHow are you?\n\n[2] Fine.\n speaker 1 : 1:30 is late.\n1:30 it was.\n3: And I?\n10: no\nSpeaker 4:\n" };
    const want = [_]Turn{
        .{ .speaker = 1, .text = "Before." },
        .{ .speaker = 1, .text = "Hello.\nHow are you?" },
        .{ .speaker = 2, .text = "Fine." },
        .{ .speaker = 1, .text = "1:30 is late.\n1:30 it was." },
        .{ .speaker = 3, .text = "And I?\n10: no" },
    };
    for (want) |x| {
        const got = it.next().?;
        try t.expectEqual(x.speaker, got.speaker);
        try t.expectEqualStrings(x.text, got.text);
    }
    try t.expect(it.next() == null);
    try t.expectEqual(@as(u32, 1), speakers("Plain text: with a colon."));
    try t.expectEqual(@as(u32, 2), speakers("[1]: a\n[2]: b"));
    var none: Turns = .{ .text = "" };
    try t.expect(none.next() == null);
}
