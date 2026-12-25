//! Numbers as English words, the way num2words says them, without "and".
const std = @import("std");

pub const Words = struct {
    list: [96][]const u8 = undefined,
    count: usize = 0,

    pub fn add(self: *Words, word: []const u8) void {
        if (self.count == self.list.len) return;
        self.list[self.count] = word;
        self.count += 1;
    }
    pub fn items(self: *const Words) []const []const u8 {
        return self.list[0..self.count];
    }
};

const small = [_][]const u8{ "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen" };
const tens = [_][]const u8{ "", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety" };
const small_ordinal = [_][]const u8{ "zeroth", "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth", "eleventh", "twelfth", "thirteenth", "fourteenth", "fifteenth", "sixteenth", "seventeenth", "eighteenth", "nineteenth" };
const tens_ordinal = [_][]const u8{ "", "", "twentieth", "thirtieth", "fortieth", "fiftieth", "sixtieth", "seventieth", "eightieth", "ninetieth" };
const scales = [_]struct { u64, []const u8, []const u8 }{
    .{ 1_000_000_000_000_000_000, "quintillion", "quintillionth" },
    .{ 1_000_000_000_000_000, "quadrillion", "quadrillionth" },
    .{ 1_000_000_000_000, "trillion", "trillionth" },
    .{ 1_000_000_000, "billion", "billionth" },
    .{ 1_000_000, "million", "millionth" },
    .{ 1_000, "thousand", "thousandth" },
    .{ 100, "hundred", "hundredth" },
};

pub fn cardinal(value: u64, words: *Words) void {
    say(value, false, words);
}

pub fn ordinal(value: u64, words: *Words) void {
    say(value, true, words);
}

fn say(value: u64, order: bool, words: *Words) void {
    var left = value;
    for (scales) |scale| {
        if (left < scale[0]) continue;
        say(left / scale[0], false, words);
        left %= scale[0];
        words.add(if (order and left == 0) scale[2] else scale[1]);
        if (left == 0) return;
    }
    if (left < 20) return words.add(if (order) small_ordinal[@intCast(left)] else small[@intCast(left)]);
    const unit = left % 10;
    words.add(if (order and unit == 0) tens_ordinal[@intCast(left / 10)] else tens[@intCast(left / 10)]);
    if (unit != 0) words.add(if (order) small_ordinal[@intCast(unit)] else small[@intCast(unit)]);
}

/// 1999 is "nineteen ninety nine", 1905 "nineteen oh five", 2005 "two
/// thousand five".
pub fn year(value: u64, words: *Words) void {
    const high = value / 100;
    const low = value % 100;
    if (high == 0 or high >= 100 or (high % 10 == 0 and low < 10)) return cardinal(value, words);
    cardinal(high, words);
    if (low == 0) return words.add("hundred");
    if (low < 10) words.add("oh");
    cardinal(low, words);
}

/// "3.14" is "three point one four"; zeros at the end are dropped.
pub fn decimal(text: []const u8, words: *Words) void {
    const point = std.mem.findScalar(u8, text, '.') orelse text.len;
    if (point > 0) whole(text[0..point], words);
    const rest = std.mem.trimEnd(u8, text[@min(text.len, point + 1)..], "0");
    if (rest.len == 0 and point > 0) {
        words.add("point");
        return words.add("zero");
    }
    words.add("point");
    digits(rest, words);
}

/// Digits of any length; too long for a name, they are read one by one.
pub fn whole(text: []const u8, words: *Words) void {
    if (std.fmt.parseInt(u64, text, 10)) |value| cardinal(value, words) else |_| digits(text, words);
}

pub fn digits(text: []const u8, words: *Words) void {
    for (text) |c| if (c >= '0' and c <= '9') words.add(small[c - '0']);
}

test "numbers as words" {
    const Case = struct { *const fn (u64, *Words) void, u64, []const u8 };
    for ([_]Case{
        .{ cardinal, 0, "zero" },
        .{ cardinal, 15, "fifteen" },
        .{ cardinal, 80, "eighty" },
        .{ cardinal, 342, "three hundred forty two" },
        .{ cardinal, 1_000_001, "one million one" },
        .{ cardinal, 18_446_744_073_709_551_615, "eighteen quintillion four hundred forty six quadrillion seven hundred forty four trillion seventy three billion seven hundred nine million five hundred fifty one thousand six hundred fifteen" },
        .{ ordinal, 1, "first" },
        .{ ordinal, 20, "twentieth" },
        .{ ordinal, 43, "forty third" },
        .{ ordinal, 100, "one hundredth" },
        .{ ordinal, 2012, "two thousand twelfth" },
        .{ year, 1999, "nineteen ninety nine" },
        .{ year, 1900, "nineteen hundred" },
        .{ year, 1905, "nineteen oh five" },
        .{ year, 2005, "two thousand five" },
        .{ year, 2026, "twenty twenty six" },
    }) |case| {
        var words: Words = .{};
        case[0](case[1], &words);
        try expectWords(case[2], words.items());
    }
    var words: Words = .{};
    decimal("3.140", &words);
    decimal("0.5", &words);
    decimal("2.0", &words);
    try expectWords("three point one four zero point five two point zero", words.items());
}

fn expectWords(want: []const u8, got: []const []const u8) !void {
    var parts = std.mem.splitScalar(u8, want, ' ');
    for (got) |word| try std.testing.expectEqualStrings(parts.next() orelse return error.TooManyWords, word);
    try std.testing.expect(parts.next() == null);
}
