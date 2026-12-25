//! Written text to speakable text: times, dates, money, units, titles,
//! addresses and markup become words; numbers stay digits, the lexicon reads
//! them. Then sentences, one after the other.
const std = @import("std");
const numbers = @import("numbers.sig");
const lexicon = @import("lexicon.sig");
const Mark = @import("g2p.sig").Mark;

/// More marks, gone once `rewrite` is done.
const DEGREE = 0x86;
const TIMES = 0x87;

pub const Out = struct {
    bytes: []u8,
    len: usize = 0,
    /// Something did not fit and was left out.
    full: bool = false,

    fn put(self: *Out, text: []const u8) void {
        const n = @min(text.len, self.bytes.len - self.len);
        if (n < text.len) self.full = true;
        @memcpy(self.bytes[self.len..][0..n], text[0..n]);
        self.len += n;
    }
    fn space(self: *Out) void {
        if (self.len > 0 and self.bytes[self.len - 1] != ' ' and self.bytes[self.len - 1] != '\n') self.put(" ");
    }
    /// A word, spaced from the one before.
    fn word(self: *Out, text: []const u8) void {
        self.space();
        self.put(text);
    }
    fn print(self: *Out, comptime format: []const u8, values: anytype) void {
        var buffer: [96]u8 = undefined;
        self.put(std.fmt.bufPrint(&buffer, format, values) catch "");
    }
    pub fn items(self: *const Out) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// UTF-8 to ASCII and the marks: accents off, emoji and markup out.
pub fn fold(text: []const u8, out: *Out) void {
    var at: usize = 0;
    var line_start = true;
    while (at < text.len) {
        const c = text[at];
        if (c < 0x80) {
            const rest = text[at..];
            if (line_start) {
                // Headings, quotes and bullets.
                const heading = rest.len - std.mem.trimStart(u8, rest, "#>").len;
                if (heading > 0 and heading < rest.len and rest[heading] == ' ') {
                    at += heading;
                    continue;
                }
                if (rest.len > 1 and (c == '-' or c == '*' or c == '+') and rest[1] == ' ') {
                    at += 2;
                    continue;
                }
            }
            line_start = c == '\n' or (line_start and c == ' ');
            at += 1;
            switch (c) {
                '\n' => out.put("\n"),
                0...9, 11...31, 127 => out.space(),
                '`' => {},
                // Alone it multiplies, at a word it is emphasis.
                '*' => if (rest.len > 1 and rest[1] == ' ' and out.len > 0 and out.bytes[out.len - 1] == ' ') out.put("*"),
                '_', '\\' => out.space(),
                '|' => out.put(", "),
                '[' => {
                    // [text](address): the text only.
                    const close = std.mem.findScalar(u8, rest, ']') orelse 0;
                    if (close > 1 and close + 1 < rest.len and rest[close + 1] == '(') if (std.mem.findScalarPos(u8, rest, close, ')')) |end| {
                        for (rest[1..close]) |x| if (x < 0x80 and x != '*' and x != '`') out.put(&.{x});
                        at += end;
                        continue;
                    };
                    out.put("[");
                },
                '"' => {
                    const opens = at == 1 or std.ascii.isWhitespace(text[at - 2]) or text[at - 2] == '(';
                    out.put(if (opens) &.{Mark.open_quote} else &.{Mark.close_quote});
                },
                else => out.put(&.{c}),
            }
            continue;
        }
        line_start = false;
        const size = std.unicode.utf8ByteSequenceLength(c) catch 1;
        const point: u21 = if (size > text.len - at) 0 else std.unicode.utf8Decode(text[at..][0..size]) catch 0;
        at += if (point == 0) 1 else size;
        switch (point) {
            0x2018, 0x2019, 0x201b, 0x2032, 0x02bc => out.put("'"),
            0x201c, 0x201e, 0xab => out.put(&.{Mark.open_quote}),
            0x201d, 0xbb, 0x2033 => out.put(&.{Mark.close_quote}),
            0x2010, 0x2011, 0x2212 => out.put("-"),
            0x2012...0x2015 => out.put(&.{Mark.dash}),
            0x2026 => out.put(&.{Mark.ellipsis}),
            0xa3 => out.put(&.{Mark.pound}),
            0x20ac => out.put(&.{Mark.euro}),
            0xb0, 0xba => out.put(&.{DEGREE}),
            0xd7 => out.put(&.{TIMES}),
            0xf7 => out.put(" divided by "),
            0xb1 => out.put(" plus or minus "),
            0x2248 => out.put(" about "),
            0x2264 => out.put(" at most "),
            0x2265 => out.put(" at least "),
            0x2192 => out.put(" to "),
            0xb2 => out.put(" squared"),
            0xb3 => out.put(" cubed"),
            0xb5, 0x3bc => out.put("u"),
            0xbd => out.put(" 1/2"),
            0xbc => out.put(" 1/4"),
            0xbe => out.put(" 3/4"),
            0xa5 => out.put(" yen "),
            0x2103 => out.put(&.{ DEGREE, 'C' }),
            0x2109 => out.put(&.{ DEGREE, 'F' }),
            0x2022, 0x25cf, 0x25aa, 0x2028, 0x2029 => out.put("\n"),
            0xa0, 0x2000...0x200a, 0x202f, 0x3000 => out.space(),
            0xc0...0xd6, 0xd8...0xf6, 0xf8...0x17f => out.put(plainLetters(point)),
            else => {},
        }
    }
}

/// Latin letters without their accents, from U+00C0 and from U+0100.
fn plainLetters(point: u21) []const u8 {
    const first = "AAAAAAACEEEEIIIIDNOOOOO OUUUUYTsaaaaaaaceeeeiiiidnooooo ouuuuyty";
    const second = "AaAaAaCcCcCcCcDdDdEeEeEeEeEeGgGgGgGgHhHhIiIiIiIiIiIiJjKkkLlLlLlLlLlNnNnNnnNnOoOoOoOoRrRrRrSsSsSsSsTtTtTtUuUuUuUuUuUuWwYyYZzZzZzs";
    comptime std.debug.assert(first.len == 64 and second.len == 128);
    return switch (point) {
        0xc6 => "AE",
        0xe6 => "ae",
        0xdf => "ss",
        0xde => "Th",
        0xfe => "th",
        else => if (point < 0x100) first[point - 0xc0 ..][0..1] else second[point - 0x100 ..][0..1],
    };
}

const Pair = struct { []const u8, []const u8 };

/// Titles and other short forms whose dot never ends the sentence.
const titles = [_]Pair{
    .{ "Dr", "Doctor" },      .{ "Mr", "Mister" },          .{ "Mrs", "Mrs" },        .{ "Ms", "Ms" },
    .{ "Prof", "Professor" }, .{ "Gen", "General" },        .{ "Sgt", "Sergeant" },   .{ "Capt", "Captain" },
    .{ "Lt", "Lieutenant" },  .{ "Col", "Colonel" },        .{ "Rev", "Reverend" },   .{ "Gov", "Governor" },
    .{ "Sen", "Senator" },    .{ "Rep", "Representative" }, .{ "Pres", "President" }, .{ "Hon", "Honorable" },
    .{ "Mt", "Mount" },       .{ "Ft", "Fort" },            .{ "vs", "versus" },      .{ "approx", "approximately" },
    .{ "Fig", "Figure" },     .{ "fig", "figure" },         .{ "Vol", "Volume" },     .{ "vol", "volume" },
};
/// Short forms that may close a sentence too.
const closers = [_]Pair{
    .{ "Jr", "Junior" },        .{ "Sr", "Senior" },       .{ "Ave", "Avenue" },       .{ "Blvd", "Boulevard" },
    .{ "Rd", "Road" },          .{ "Ln", "Lane" },         .{ "Hwy", "Highway" },      .{ "Ltd", "Limited" },
    .{ "Corp", "Corporation" }, .{ "Co", "Company" },      .{ "Inc", "Incorporated" }, .{ "etc", "etcetera" },
    .{ "dept", "department" },  .{ "Dept", "Department" }, .{ "govt", "government" },  .{ "St", "Street" },
};
/// Whole words, dots included.
const phrases = [_]Pair{
    .{ "e.g", "for example" }, .{ "i.e", "that is" }, .{ "a.k.a", "also known as" },    .{ "aka", "also known as" },
    .{ "w/", "with" },         .{ "w/o", "without" }, .{ "24/7", "twenty four seven" }, .{ "&", "and" },
    .{ "=", "equals" },        .{ "+", "plus" },      .{ "*", "times" },                .{ "/", "slash" },
    .{ "PhD", "Ph.D." },       .{ "->", "to" },       .{ "=>", "to" },                  .{ "C++", "C plus plus" },
    .{ "C#", "C sharp" },
};
const months = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
const days = [_][]const u8{ "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" };

/// After a number: written form, one, many.
const units = [_]struct { []const u8, []const u8, []const u8 }{
    .{ "km", "kilometer", "kilometers" },
    .{ "m", "meter", "meters" },
    .{ "cm", "centimeter", "centimeters" },
    .{ "mm", "millimeter", "millimeters" },
    .{ "nm", "nanometer", "nanometers" },
    .{ "um", "micrometer", "micrometers" },
    .{ "kg", "kilogram", "kilograms" },
    .{ "g", "gram", "grams" },
    .{ "mg", "milligram", "milligrams" },
    .{ "lb", "pound", "pounds" },
    .{ "lbs", "pound", "pounds" },
    .{ "oz", "ounce", "ounces" },
    .{ "mi", "mile", "miles" },
    .{ "ft", "foot", "feet" },
    .{ "yd", "yard", "yards" },
    .{ "mph", "mile per hour", "miles per hour" },
    .{ "kph", "kilometer per hour", "kilometers per hour" },
    .{ "km/h", "kilometer per hour", "kilometers per hour" },
    .{ "m/s", "meter per second", "meters per second" },
    .{ "L", "liter", "liters" },
    .{ "ml", "milliliter", "milliliters" },
    .{ "mL", "milliliter", "milliliters" },
    .{ "KB", "kilobyte", "kilobytes" },
    .{ "kB", "kilobyte", "kilobytes" },
    .{ "MB", "megabyte", "megabytes" },
    .{ "GB", "gigabyte", "gigabytes" },
    .{ "TB", "terabyte", "terabytes" },
    .{ "KB/s", "kilobyte per second", "kilobytes per second" },
    .{ "MB/s", "megabyte per second", "megabytes per second" },
    .{ "GB/s", "gigabyte per second", "gigabytes per second" },
    .{ "kbps", "kilobit per second", "kilobits per second" },
    .{ "Mbps", "megabit per second", "megabits per second" },
    .{ "Gbps", "gigabit per second", "gigabits per second" },
    .{ "Hz", "hertz", "hertz" },
    .{ "kHz", "kilohertz", "kilohertz" },
    .{ "MHz", "megahertz", "megahertz" },
    .{ "GHz", "gigahertz", "gigahertz" },
    .{ "ms", "millisecond", "milliseconds" },
    .{ "s", "second", "seconds" },
    .{ "sec", "second", "seconds" },
    .{ "secs", "second", "seconds" },
    .{ "min", "minute", "minutes" },
    .{ "mins", "minute", "minutes" },
    .{ "h", "hour", "hours" },
    .{ "hr", "hour", "hours" },
    .{ "hrs", "hour", "hours" },
    .{ "yr", "year", "years" },
    .{ "yrs", "year", "years" },
    .{ "W", "watt", "watts" },
    .{ "kW", "kilowatt", "kilowatts" },
    .{ "MW", "megawatt", "megawatts" },
    .{ "Wh", "watt hour", "watt hours" },
    .{ "kWh", "kilowatt hour", "kilowatt hours" },
    .{ "V", "volt", "volts" },
    .{ "A", "amp", "amps" },
    .{ "mA", "milliamp", "milliamps" },
    .{ "mAh", "milliamp hour", "milliamp hours" },
    .{ "dB", "decibel", "decibels" },
    .{ "fps", "frame per second", "frames per second" },
    .{ "rpm", "R P M", "R P M" },
    .{ "px", "pixel", "pixels" },
    .{ "MP", "megapixel", "megapixels" },
    .{ "cal", "calorie", "calories" },
    .{ "kcal", "kilocalorie", "kilocalories" },
    .{ "ha", "hectare", "hectares" },
    .{ "\x86", "degree", "degrees" },
    .{ "\x86C", "degree Celsius", "degrees Celsius" },
    .{ "\x86F", "degree Fahrenheit", "degrees Fahrenheit" },
};
const amounts = [_]Pair{ .{ "k", "thousand" }, .{ "K", "thousand" }, .{ "M", "million" }, .{ "B", "billion" }, .{ "bn", "billion" }, .{ "T", "trillion" } };
const numerals = [_]Pair{ .{ "II", "two" }, .{ "III", "three" }, .{ "IV", "four" }, .{ "VI", "six" }, .{ "VII", "seven" }, .{ "VIII", "eight" }, .{ "IX", "nine" }, .{ "XI", "eleven" }, .{ "XII", "twelve" } };
const numbered = [_][]const u8{ "War", "Chapter", "Part", "Act", "Volume", "Phase", "Type", "Section", "Book", "Level", "Class", "Stage" };

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn pairOf(list: []const Pair, word: []const u8) ?[]const u8 {
    for (list) |pair| if (eql(pair[0], word)) return pair[1];
    return null;
}
/// 1 to 12 from a month's name, its first three letters or "Sept".
fn monthOf(word: []const u8) ?usize {
    for (months, 1..) |name, i| if (eql(name, word) or eql(name[0..3], word) or (i == 9 and eql("Sept", word))) return i;
    return null;
}
fn value(text: []const u8, most: usize) ?u64 {
    if (!lexicon.isDigits(text) or text.len > most) return null;
    return std.fmt.parseInt(u64, text, 10) catch null;
}
/// How many bytes from the start are a number: digits first and last, commas
/// and at most one dot between.
fn numberIn(text: []const u8) usize {
    var end: usize = 0;
    var dots: usize = 0;
    for (text, 0..) |c, i| {
        if (std.ascii.isDigit(c)) end = i + 1 else if (c == '.') dots += 1 else if (c != ',') break;
        if (i == 0 and end == 0) return 0;
    }
    return if (std.mem.countScalar(u8, text[0..end], '.') < 2) end else 0;
}
fn ordinalEnding(day: u64) []const u8 {
    if (day % 100 >= 11 and day % 100 <= 13) return "th";
    return switch (day % 10) {
        1 => "st",
        2 => "nd",
        3 => "rd",
        else => "th",
    };
}

/// A word with the marks around it apart.
const Chunk = struct {
    lead: []const u8,
    core: []const u8,
    tail: []const u8,

    fn of(text: []const u8) Chunk {
        var start: usize = 0;
        while (start < text.len and (std.mem.findScalar(u8, "([{\"'", text[start]) != null or text[start] == Mark.open_quote)) start += 1;
        var end = text.len;
        while (end > start and (std.mem.findScalar(u8, ".,;:!?)]}\"'", text[end - 1]) != null or text[end - 1] == Mark.close_quote or text[end - 1] == Mark.ellipsis)) end -= 1;
        return .{ .lead = text[0..start], .core = text[start..end], .tail = text[end..] };
    }
};

/// Folded text to speakable text, line by line.
pub fn rewrite(text: []const u8, out: *Out) void {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var rewriter: Rewriter = .{ .chunks = std.mem.tokenizeScalar(u8, line, ' '), .out = out };
        rewriter.all();
        out.put("\n");
    }
}

const Rewriter = struct {
    chunks: std.mem.TokenIterator(u8, .scalar),
    out: *Out,
    /// The core before this one.
    last: []const u8 = "",

    fn all(self: *Rewriter) void {
        while (self.chunks.next()) |text| {
            const chunk: Chunk = .of(text);
            self.out.space();
            if (chunk.core.len == 0) {
                self.out.put(text);
                continue;
            }
            self.out.put(chunk.lead);
            var tail = chunk.tail;
            self.core(chunk, &tail);
            self.last = chunk.core;
            self.out.put(tail);
        }
    }

    fn peek(self: *Rewriter) Chunk {
        return .of(self.chunks.peek() orelse "");
    }
    /// Takes the next chunk along, its tail in place of this one's.
    fn take(self: *Rewriter, tail: *[]const u8) void {
        tail.* = self.peek().tail;
        _ = self.chunks.next();
    }

    fn core(self: *Rewriter, chunk: Chunk, tail: *[]const u8) void {
        const word = chunk.core;
        const out = self.out;
        const next = self.peek();
        const joined = tail.len == 0;
        const dot = std.mem.startsWith(u8, tail.*, ".");
        const more = next.core.len > 0;
        // A short form's dot also ends the sentence when a capital follows.
        const ends = !more or (std.ascii.isUpper(next.core[0]) and next.lead.len == 0);

        if (pairOf(&phrases, word)) |phrase| {
            out.put(phrase);
            if (dot and more) tail.* = tail.*[1..];
            return;
        }
        if (dot or (joined and std.ascii.isUpper(word[0]))) if (pairOf(&titles, word)) |title| {
            out.put(title);
            if (dot and more) tail.* = tail.*[1..];
            return;
        };
        if (eql(word, "St") and (dot or joined) and more and std.ascii.isUpper(next.core[0]) and !(self.last.len > 0 and std.ascii.isUpper(self.last[0]))) {
            out.put("Saint");
            if (dot) tail.* = tail.*[1..];
            return;
        }
        if (dot or eql(word, "Jr") or eql(word, "Sr")) if (pairOf(&closers, word)) |long| {
            out.put(long);
            if (dot and !ends) tail.* = tail.*[1..];
            return;
        };
        if (eql(word, "No") and dot and more and std.ascii.isDigit(next.core[0])) {
            out.put("number");
            tail.* = tail.*[1..];
            return;
        }
        if (dot and more and word.len >= 3 and word.len < 6) for (days) |day| if (std.mem.startsWith(u8, day, word)) {
            out.put(day);
            tail.* = tail.*[1..];
            return;
        };
        if (pairOf(&numerals, word)) |numeral| for (numbered) |name| if (eql(name, self.last)) return out.put(numeral);
        if (self.date(word, tail, next)) return;
        if (self.time(word, tail, next)) return;
        if (self.money(word)) return;
        if (self.number(word, tail, next)) return;
        if (address(word, out)) return;
        self.plain(word);
    }

    /// "Dec 25", "25 December", 2025-12-25, 12/25/2025.
    fn date(self: *Rewriter, word: []const u8, tail: *[]const u8, next: Chunk) bool {
        const out = self.out;
        if (monthOf(word)) |month| {
            const dot = eql(tail.*, ".");
            if (tail.len != 0 and !dot) return false;
            const number_next = if (next.lead.len > 0) null else dayOrYear(next.core);
            if (number_next) |n| {
                out.put(months[month - 1]);
                if (n > 31) out.print(" {d}", .{n}) else out.print(" {d}{s}", .{ n, ordinalEnding(n) });
                self.take(tail);
                return true;
            }
            if (!dot or word.len > 4 or eql(word, "May")) return false;
            out.put(months[month - 1]);
            if (next.core.len > 0) tail.* = "";
            return true;
        }
        if (value(word, 2)) |day| if (day >= 1 and day <= 31 and tail.len == 0 and next.lead.len == 0) if (monthOf(next.core)) |month| {
            // "May" is more often the verb.
            if (eql(next.core, "May")) return false;
            out.print("{d}{s} of {s}", .{ day, ordinalEnding(day), months[month - 1] });
            const short = next.core.len < 5;
            self.take(tail);
            if (short and eql(tail.*, ".") and self.chunks.peek() != null) tail.* = "";
            return true;
        };
        const separator: u8 = if (std.mem.countScalar(u8, word, '-') == 2) '-' else if (std.mem.countScalar(u8, word, '/') == 2) '/' else return false;
        var parts = std.mem.splitScalar(u8, word, separator);
        var texts: [3][]const u8 = undefined;
        var n: [3]u64 = undefined;
        for (&n, &texts) |*to, *text| {
            text.* = parts.next().?;
            to.* = value(text.*, 4) orelse return false;
        }
        const year, const month, const day = if (texts[0].len == 4)
            .{ n[0], n[1], n[2] }
        else if (separator == '/' and (texts[2].len == 4 or texts[2].len == 2))
            // The American order, unless it cannot be.
            (if (n[0] > 12) .{ n[2], n[1], n[0] } else .{ n[2], n[0], n[1] })
        else
            return false;
        if (month < 1 or month > 12 or day < 1 or day > 31) return false;
        out.print("{s} {d}{s}, {d}", .{ months[@intCast(month - 1)], day, ordinalEnding(day), if (year < 100) year + 2000 else year });
        return true;
    }

    /// "25", "25th" or a year.
    fn dayOrYear(text: []const u8) ?u64 {
        if (value(text, 4)) |v| return if ((text.len <= 2 and v >= 1 and v <= 31) or (text.len == 4 and v > 31)) v else null;
        if (text.len < 3) return null;
        const v = value(text[0 .. text.len - 2], 2) orelse return null;
        return if (v >= 1 and v <= 31 and eql(text[text.len - 2 ..], ordinalEnding(v))) v else null;
    }

    /// 3:45 PM, 10:00, 14:05, 5pm, 1:02:03.
    fn time(self: *Rewriter, word: []const u8, tail: *[]const u8, next: Chunk) bool {
        const out = self.out;
        const clock = word[0..digitsAndColons(word)];
        const own_half = halfOf(word[clock.len..]);
        if (clock.len < word.len and own_half == null) return false;
        const half = own_half orelse if (tail.len == 0 and next.lead.len == 0) halfOf(next.core) else null;
        const colons = std.mem.countScalar(u8, clock, ':');
        var parts = std.mem.splitScalar(u8, clock, ':');
        const hour = value(parts.next().?, 2) orelse return false;
        if (colons == 2) {
            const minute = value(parts.next().?, 2) orelse return false;
            const second = value(parts.next().?, 2) orelse return false;
            if (hour > 0) out.print("{d} hour{s} ", .{ hour, if (hour == 1) "" else "s" });
            out.print("{d} minute{s} {d} second{s}", .{ minute, if (minute == 1) "" else "s", second, if (second == 1) "" else "s" });
            return true;
        }
        if (colons > 2 or hour > 24 or (colons == 0 and (half == null or hour == 0 or hour > 12))) return false;
        var minute: u64 = 0;
        if (colons == 1) {
            const minutes = parts.next().?;
            if (minutes.len != 2) return false;
            minute = value(minutes, 2) orelse return false;
            if (minute > 59) return false;
        }
        out.print("{d}", .{hour});
        if (minute > 0) {
            out.print("{s} {d}", .{ if (minute < 10) " oh" else "", minute });
        } else if (half == null) {
            out.put(if (hour >= 1 and hour <= 12) " o'clock" else " hundred hours");
        }
        if (half) |h| {
            out.put(if (h == 'a') " a.m." else " p.m.");
            if (own_half == null) self.take(tail);
            // One dot is enough; `Sentences` sees whether it ends one.
            if (std.mem.startsWith(u8, tail.*, ".")) tail.* = tail.*[1..];
        }
        return true;
    }
    fn digitsAndColons(word: []const u8) usize {
        for (word, 0..) |c, i| if (!std.ascii.isDigit(c) and c != ':') return i;
        return word.len;
    }
    fn halfOf(text: []const u8) ?u8 {
        inline for (.{ "am", "a.m", "pm", "p.m" }) |form| if (std.ascii.eqlIgnoreCase(form, text)) return form[0];
        return null;
    }

    /// $4.2M: the amount's letter becomes a word, the lexicon does the rest.
    fn money(self: *Rewriter, word: []const u8) bool {
        const negative = word[0] == '-' and word.len > 1;
        const from = word[@intFromBool(negative)..];
        if (from[0] != '$' and from[0] != Mark.pound and from[0] != Mark.euro) return false;
        const digits = numberIn(from[1..]);
        if (digits == 0) return false;
        const rest = from[1 + digits ..];
        const amount = pairOf(&amounts, rest);
        if (rest.len > 0 and amount == null) return false;
        if (negative) self.out.put("minus ");
        self.out.put(from[0 .. 1 + digits]);
        if (amount) |a| self.out.word(a);
        return true;
    }

    fn number(self: *Rewriter, word: []const u8, tail: *[]const u8, next: Chunk) bool {
        const out = self.out;
        var from = word;
        if (from[0] == '~' and from.len > 1 and std.ascii.isDigit(from[1])) {
            out.put("about ");
            _ = self.number(from[1..], tail, next) or done: {
                out.put(from[1..]);
                break :done true;
            };
            return true;
        }
        if (from[0] == '#' and from.len > 1) {
            out.put(if (std.ascii.isDigit(from[1])) "number " else "hashtag ");
            out.put(from[1..]);
            return true;
        }
        if (phone(if (from[0] == '+') from[1..] else from, out)) return true;
        const negative = from[0] == '-' and from.len > 1 and std.ascii.isDigit(from[1]);
        const length = numberIn(from[@intFromBool(negative)..]);
        if (length == 0) return false;
        const text = from[0 .. length + @intFromBool(negative)];
        const rest = from[text.len..];
        const one = eql(text, "1");
        if (rest.len == 0) {
            out.put(text);
            if (tail.len == 0 and next.lead.len == 0) for (units) |unit| if (eql(unit[0], next.core)) {
                // Other single letters are too often something else.
                if (next.core.len == 1 and std.mem.findScalar(u8, "mgWV\x86", next.core[0]) == null) break;
                out.word(if (one) unit[1] else unit[2]);
                self.take(tail);
                break;
            };
            return true;
        }
        for (units) |unit| if (eql(unit[0], rest)) {
            out.put(text);
            // The 90s are years, not seconds.
            if (eql(rest, "s") and text.len >= 2 and text[text.len - 1] == '0') out.put("s") else out.word(if (one) unit[1] else unit[2]);
            return true;
        };
        if (pairOf(&amounts, rest)) |amount| {
            out.put(text);
            out.word(amount);
            return true;
        }
        if (eql(rest, "x") or (rest.len == 1 and rest[0] == TIMES)) {
            out.put(text);
            out.put(" times");
            return true;
        }
        const second = rest[1..];
        const digits = numberIn(second);
        if (digits == 0) return false;
        const between: []const u8 = switch (rest[0]) {
            // 1920x1080, 10-20, 16:9, 10^6
            'x', TIMES => " by ",
            '-' => if (text[0] == '0') return false else " to ",
            Mark.dash, ':' => " to ",
            '^' => " to the power of ",
            '=' => " equals ",
            '+' => " plus ",
            '*' => " times ",
            '/' => return digits == second.len and self.fraction(text, second),
            else => return false,
        };
        out.put(text);
        out.put(between);
        if (!self.number(second, tail, next)) out.put(second);
        return true;
    }

    fn fraction(self: *Rewriter, top: []const u8, bottom: []const u8) bool {
        const out = self.out;
        const over = value(bottom, 3) orelse 0;
        const up = value(top, 3) orelse 0;
        if (up == 0 or over < 2 or over > 100 or up >= over) {
            out.print("{s} over {s}", .{ top, bottom });
            return true;
        }
        // "2 1/2" is two and a half.
        if (lexicon.isDigits(self.last)) out.put("and ");
        const many = up != 1;
        var words: numbers.Words = .{};
        numbers.cardinal(up, &words);
        if (over == 2) words.add("half") else if (over == 4) words.add(if (many) "quarters" else "quarter") else numbers.ordinal(over, &words);
        for (words.items()) |word| out.word(word);
        if (many and over != 4) out.put("s");
        return true;
    }

    /// 555-123-4567: digit by digit, a pause between the groups.
    fn phone(text: []const u8, out: *Out) bool {
        var digits: usize = 0;
        var groups: usize = 1;
        var length: usize = 0;
        for (text) |c| {
            if (c == '-') {
                if (length == 0) return false;
                groups += 1;
                length = 0;
            } else {
                if (!std.ascii.isDigit(c)) return false;
                digits += 1;
                length += 1;
            }
        }
        if (length != 4 or groups < 2 or groups > 4 or (digits != 7 and digits != 10 and digits != 11)) return false;
        for (text) |c| {
            if (c == '-') out.put(",") else out.word(&.{c});
        }
        return true;
    }

    /// Web and mail addresses and file names: the dots are said.
    fn address(given: []const u8, out: *Out) bool {
        var word = given;
        inline for (.{ "https://", "http://", "file://" }) |scheme| {
            if (std.mem.startsWith(u8, word, scheme)) word = word[scheme.len..];
        }
        const web = word.len < given.len;
        word = std.mem.trimEnd(u8, word, "/");
        if (word.len == 0) return true;
        var named = web or std.mem.findScalar(u8, word, '@') != null or word[0] == '/';
        var letters = false;
        // More than two letters or digits on a side of a dot: not initials.
        var run: usize = 0;
        for (word, 0..) |c, i| {
            if (std.ascii.isAlphabetic(c)) letters = true;
            run = if (std.ascii.isAlphanumeric(c)) run + 1 else if (c != '.') 0 else dot: {
                var after: usize = 0;
                for (word[i + 1 ..]) |d| if (std.ascii.isAlphanumeric(d)) {
                    after += 1;
                } else break;
                if (after > 0 and (run > 2 or after > 2)) named = true;
                break :dot 0;
            };
        }
        if (!named or !letters) return false;
        for (word) |c| switch (c) {
            '.' => out.put(" dot "),
            '@' => out.put(" at "),
            '/' => out.put(" slash "),
            ':' => out.put(" colon "),
            '-' => out.put(if (web) " dash " else "-"),
            '?', '&', '=', '%', '#', '~', '+' => out.space(),
            else => out.put(&.{c}),
        };
        return true;
    }

    fn plain(self: *Rewriter, word: []const u8) void {
        for (word) |c| switch (c) {
            DEGREE => self.out.word("degrees "),
            TIMES => self.out.word("times "),
            '=' => self.out.word("equals "),
            '<' => if (word.len == 1) self.out.put("less than"),
            '>' => if (word.len == 1) self.out.put("greater than"),
            '~', '^', '*' => {},
            else => self.out.put(&.{c}),
        };
    }
};

/// The sentences of rewritten text, one by one.
pub const Sentences = struct {
    text: []const u8,
    at: usize = 0,

    pub fn next(self: *Sentences) ?[]const u8 {
        while (self.at < self.text.len) {
            const start = self.at;
            const end = self.endOf(start);
            self.at = @min(self.text.len, end + 1);
            const sentence = std.mem.trim(u8, self.text[start..end], " ");
            for (sentence) |c| if (std.ascii.isAlphanumeric(c)) return sentence;
        }
        return null;
    }

    fn endOf(self: *const Sentences, start: usize) usize {
        const text = self.text;
        var i = start;
        while (i < text.len) : (i += 1) {
            const c = text[i];
            if (c == '\n') return i;
            if (c != '.' and c != '!' and c != '?' and c != Mark.ellipsis) continue;
            // Marks and quotes that belong to the end.
            var past = i + 1;
            while (past < text.len and (std.mem.findScalar(u8, ".!?)]}\"'", text[past]) != null or text[past] == Mark.close_quote or text[past] == Mark.ellipsis)) past += 1;
            if (past >= text.len or text[past] == '\n') return past;
            if (text[past] != ' ') continue;
            const small = past + 1 < text.len and std.ascii.isLower(text[past + 1]);
            // A small letter goes on after "..." or a quoted "Why?".
            if (c != '.' and small) continue;
            if (c == '.' and !closes(text[start..i], small)) continue;
            return past;
        }
        return text.len;
    }

    /// Whether the dot after `before` closes a sentence or belongs to initials.
    fn closes(before: []const u8, small_next: bool) bool {
        const space = if (std.mem.findScalarLast(u8, before, ' ')) |i| i + 1 else 0;
        const word = before[space..];
        if (word.len == 0) return true;
        if (word.len == 1 and std.ascii.isUpper(word[0]) and word[0] != 'I') return false;
        if (std.mem.findScalar(u8, word, '.') == null) return true;
        for (word) |c| if (std.ascii.isDigit(c)) return true;
        // "at 5 p.m. The" ends; "the U.S. Army" does not.
        return !small_next and std.ascii.isLower(word[0]);
    }
};

test "written forms become words" {
    const cases = [_][2][]const u8{
        .{ "Meet at 3:45 PM.", "Meet at 3 45 p.m." },
        .{ "At 5pm we eat.", "At 5 p.m. we eat." },
        .{ "It is 10:00 now, 14:05 there.", "It is 10 o'clock now, 14 oh 5 there." },
        .{ "Done in 1:02:03", "Done in 1 hour 2 minutes 3 seconds" },
        .{ "Due 2025-12-25.", "Due December 25th, 2025." },
        .{ "Due 12/25/2025, or 31/1/24", "Due December 25th, 2025, or January 31st, 2024" },
        .{ "On Dec. 3, 2024 and 5 March 2020", "On December 3rd, 2024 and 5th of March 2020" },
        .{ "Jan 2nd or May 5", "January 2nd or May 5th" },
        .{ "I may go in May.", "I may go in May." },
        .{ "It costs $4.2M or £3bn, not -$5.", "It costs $4.2 million or \x843 billion, not minus $5." },
        .{ "Dr. Lee lives on Elm St. near St. Mary.", "Doctor Lee lives on Elm Street near Saint Mary." },
        .{ "Use a cable, e.g. USB, etc.", "Use a cable, for example USB, etcetera." },
        .{ "16GB of RAM at 3.2 GHz", "16 gigabytes of RAM at 3.2 gigahertz" },
        .{ "It is 21°C, i.e. 70 °F.", "It is 21 degrees Celsius, that is 70 degrees Fahrenheit." },
        .{ "1 km, 5 km/h, 5'", "1 kilometer, 5 kilometers per hour, 5'" },
        .{ "The 90s and 1980s; wait 30s", "The 90s and 1980s; wait 30s" },
        .{ "Pages 10-20, 3/4 done, 2 1/2 cups", "Pages 10 to 20, three quarters done, 2 and one half cups" },
        .{ "Call 555-123-4567 now", "Call 5 5 5, 1 2 3, 4 5 6 7 now" },
        .{ "See https://sig.dev/docs or a@b.org", "See sig dot dev slash docs or a at b dot org" },
        .{ "Open notes.txt in the U.S. today", "Open notes dot txt in the U.S. today" },
        .{ "Issue #42 & issue #7", "Issue number 42 and issue number 7" },
        .{ "1920x1080 at 2x", "1920 by 1080 at 2 times" },
        .{ "World War II, Henry II", "World War two, Henry II" },
        .{ "**Bold** and `code` and [a link](http://x.y)", "Bold and code and a link" },
        .{ "# Title\n- one\n* two", "Title\none\ntwo" },
        .{ "“Caf\u{e9}” — na\u{ef}ve… \u{1f600}", "\x82Cafe\x83 \x80 naive\x81" },
        .{ "2 + 2 = 4", "2 plus 2 equals 4" },
        .{ "about ~50 items, 50% off", "about about 50 items, 50% off" },
        .{ "Mr. and Mrs. Jones vs. No. 5", "Mister and Mrs Jones versus number 5" },
    };
    for (cases) |case| {
        var buffers: [2][512]u8 = undefined;
        var folded: Out = .{ .bytes = &buffers[0] };
        fold(case[0], &folded);
        var out: Out = .{ .bytes = &buffers[1] };
        rewrite(folded.items(), &out);
        try std.testing.expectEqualStrings(case[1], std.mem.trimEnd(u8, out.items(), "\n "));
    }
}

test "sentences" {
    var all: Sentences = .{ .text = "I met J. R. Smith at 5 p.m. The U.S. Army came. \x82Why?\x83 he said. So... yes! \n - \nPart one\nIt cost $3.50. Ph.D. work is hard. Am I? Yes." };
    for ([_][]const u8{ "I met J. R. Smith at 5 p.m.", "The U.S. Army came.", "\x82Why?\x83 he said.", "So...", "yes!", "Part one", "It cost $3.50.", "Ph.D. work is hard.", "Am I?", "Yes." }) |want| {
        try std.testing.expectEqualStrings(want, all.next() orelse return error.TooFew);
    }
    try std.testing.expect(all.next() == null);
}

test "any bytes are survived" {
    var random: std.Random.DefaultPrng = .init(7);
    var text: [64]u8 = undefined;
    var buffers: [2][256]u8 = undefined;
    for (0..20_000) |i| {
        // Half from the marks that steer the rewriting.
        for (&text) |*c| c.* = if (i % 2 == 0) random.random().int(u8) else "0123456789 :-/.,$#%'\"()[]pamDx\n"[random.random().uintLessThan(usize, 32)];
        var folded: Out = .{ .bytes = &buffers[0] };
        fold(&text, &folded);
        var out: Out = .{ .bytes = &buffers[1] };
        rewrite(folded.items(), &out);
        var all: Sentences = .{ .text = out.items() };
        while (all.next()) |sentence| try std.testing.expect(sentence.len > 0);
    }
}
