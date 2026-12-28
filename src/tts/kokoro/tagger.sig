//! Word classes (Penn Treebank tags) from context: NLTK's averaged perceptron
//! tagger, with its published English weights read from the language pack.
const std = @import("std");
const pack = @import("pack.sig");
const table = @import("table.sig");

/// A class by the pack's number. `hyphen` is a joining hyphen, which the
/// tagger never sees; `none` is a word that was not in the text.
pub const Class = enum(u8) {
    hyphen = 254,
    none = 255,
    _,

    pub inline fn of(comptime name: []const u8) Class {
        return comptime for (pack.CLASSES, 0..) |class, i| {
            if (std.mem.eql(u8, class, name)) break @fromBackingInt(@intCast(i));
        } else unreachable;
    }
    pub fn text(self: Class) []const u8 {
        const i = @backingInt(self);
        return if (i < pack.CLASSES.len) pack.CLASSES[i] else "";
    }
    /// NN, NNS, NNP, NNPS for "NN", and so on.
    pub fn starts(self: Class, prefix: []const u8) bool {
        return std.mem.startsWith(u8, self.text(), prefix);
    }
};

/// Fills `out` with a class per word of one sentence. A class already set
/// (not `.none`) is kept and only serves as context.
pub fn tag(weights: table.Table, words: []const []const u8, out: []Class) void {
    var before: []const u8 = "-START-";
    var before2: []const u8 = "-START2-";
    for (0..words.len) |i| {
        if (out[i] == .none) out[i] = classify(weights, words, i, before, before2);
        before2 = before;
        before = out[i].text();
    }
}

fn classify(weights: table.Table, words: []const []const u8, i: usize, before: []const u8, before2: []const u8) Class {
    const word = words[i];
    var key: Key = .{};
    if (weights.find(key.join(&.{ pack.ONE_CLASS, word }))) |only| if (only.len == 1) return @fromBackingInt(@intCast(only[0]));
    var scores: [pack.CLASSES.len]i32 = @splat(0);
    var shapes: [5][table.MAX_KEY]u8 = undefined;
    var around: [5][]const u8 = undefined;
    for (&around, &shapes, 0..) |*shape, *buffer, k| {
        shape.* = if (i + k < 2)
            (if (i + k == 1) "-START2-" else "-START-")
        else if (i + k - 2 >= words.len)
            (if (i + k - 2 == words.len) "-END-" else "-END2-")
        else
            normal(words[i + k - 2], buffer);
    }
    const now = around[2];
    const features = [_][]const []const u8{
        &.{"bias"},
        &.{ "i suffix ", ending(word) },
        &.{ "i pref1 ", word[0..@min(1, word.len)] },
        &.{ "i-1 tag ", before },
        &.{ "i-2 tag ", before2 },
        &.{ "i tag+i-2 tag ", before, " ", before2 },
        &.{ "i word ", now },
        &.{ "i-1 tag+i word ", before, " ", now },
        &.{ "i-1 word ", around[1] },
        &.{ "i-1 suffix ", ending(around[1]) },
        &.{ "i-2 word ", around[0] },
        &.{ "i+1 word ", around[3] },
        &.{ "i+1 suffix ", ending(around[3]) },
        &.{ "i+2 word ", around[4] },
    };
    for (features) |parts| {
        const values = weights.find(key.join(parts)) orelse continue;
        var at: usize = 0;
        while (at + 2 <= values.len) : (at += 2) {
            const both = std.mem.readInt(u16, values[at..][0..2], .little);
            const class = both & 63;
            if (class < scores.len) scores[class] += @as(i10, @bitCast(@as(u10, @intCast(both >> 6))));
        }
    }
    var best: usize = 0;
    for (scores, 0..) |score, class| {
        // The reference breaks ties by the class's name.
        if (score > scores[best] or (score == scores[best] and std.mem.order(u8, pack.CLASSES[class], pack.CLASSES[best]) == .gt)) best = class;
    }
    return @fromBackingInt(@intCast(best));
}

const Key = struct {
    buffer: [table.MAX_KEY + 1]u8 = undefined,

    /// Too long to be in the table: the result is cut, and still too long.
    fn join(self: *Key, parts: []const []const u8) []const u8 {
        var used: usize = 0;
        for (parts) |part| {
            const n = @min(part.len, self.buffer.len - used);
            @memcpy(self.buffer[used..][0..n], part[0..n]);
            used += n;
        }
        return self.buffer[0..used];
    }
};

fn ending(word: []const u8) []const u8 {
    return word[word.len - @min(3, word.len) ..];
}

fn normal(word: []const u8, buffer: []u8) []const u8 {
    if (word.len == 0) return word;
    if (word[0] != '-' and std.mem.findScalar(u8, word, '-') != null) return "!HYPHEN";
    if (std.ascii.isDigit(word[0])) {
        const year = word.len == 4 and for (word) |c| {
            if (!std.ascii.isDigit(c)) break false;
        } else true;
        return if (year) "!YEAR" else "!DIGITS";
    }
    return loweredInto(buffer, word[0..@min(word.len, buffer.len)]);
}

fn loweredInto(to: []u8, text: []const u8) []u8 {
    for (to[0..text.len], text) |*c, x| c.* = std.ascii.toLower(x);
    return to[0..text.len];
}
