//! US English words to phonemes by lexicon and rule: misaki's `Lexicon`
//! (Apache-2.0) over the language pack. Results go into a Sounds buffer as
//! model tokens; a function returns false when it knows no answer.
const std = @import("std");
const numbers = @import("numbers.sig");
const pack = @import("pack.sig");
const phonemes = @import("phonemes.sig");
const table = @import("table.sig");
const Class = @import("tagger.sig").Class;

const of = phonemes.of;
const literal = phonemes.literal;

pub const PRIMARY = of('ˈ');
pub const SECONDARY = of('ˌ');
/// Internal text bytes for the two currency signs outside ASCII.
pub const POUND = 0x84;
pub const EURO = 0x85;

pub fn among(token: u8, comptime set: []const u8) bool {
    const members = comptime members: {
        var all: [256]bool = @splat(false);
        for (literal(set)) |t| all[t] = true;
        break :members all;
    };
    return members[token];
}
pub fn isVowel(token: u8) bool {
    return among(token, "AIOQWYaiuæɑɒɔəɛɜɪʊʌᵻ");
}

/// What follows the word, as the lexicon sees it.
pub const Context = struct {
    /// Whether the next sound is a vowel; null before a pause.
    vowel_next: ?bool = null,
    to_next: bool = false,
};

pub const Sounds = struct {
    bytes: [8192]u8 = undefined,
    len: usize = 0,

    pub fn add(self: *Sounds, tokens: []const u8) void {
        const n = @min(tokens.len, self.bytes.len - self.len);
        @memcpy(self.bytes[self.len..][0..n], tokens[0..n]);
        self.len += n;
    }
    pub fn from(self: *Sounds, start: usize) []u8 {
        return self.bytes[start..self.len];
    }
    fn insert(self: *Sounds, at: usize, token: u8) void {
        if (self.len == self.bytes.len) return;
        std.mem.copyBackwards(u8, self.bytes[at + 1 .. self.len + 1], self.bytes[at..self.len]);
        self.bytes[at] = token;
        self.len += 1;
    }
    fn remove(self: *Sounds, at: usize) void {
        std.mem.copyForwards(u8, self.bytes[at .. self.len - 1], self.bytes[at + 1 .. self.len]);
        self.len -= 1;
    }
    fn has(self: *Sounds, start: usize, token: u8) bool {
        return std.mem.findScalar(u8, self.from(start), token) != null;
    }
    fn replace(self: *Sounds, start: usize, old: u8, new: u8) void {
        for (self.from(start)) |*t| if (t.* == old) {
            t.* = new;
        };
    }
    fn drop(self: *Sounds, start: usize, token: u8) void {
        var at = start;
        while (at < self.len) if (self.bytes[at] == token) self.remove(at) else {
            at += 1;
        };
    }

    /// misaki's apply_stress on what was added since `start`: levels from -2
    /// (no stress at all) to 2 (surely stressed).
    pub fn stress(self: *Sounds, start: usize, level: ?f32) void {
        const s = level orelse return;
        const primary = self.has(start, PRIMARY);
        const secondary = self.has(start, SECONDARY);
        if (s < -1) {
            self.drop(start, PRIMARY);
            self.drop(start, SECONDARY);
        } else if (s == -1 or ((s == 0 or s == -0.5) and primary)) {
            self.drop(start, SECONDARY);
            self.replace(start, PRIMARY, SECONDARY);
        } else if ((s == 0 or s == 0.5 or s == 1) and !primary and !secondary) {
            self.mark(start, SECONDARY);
        } else if (s >= 1 and !primary and secondary) {
            self.replace(start, SECONDARY, PRIMARY);
        } else if (s > 1 and !primary and !secondary) {
            self.mark(start, PRIMARY);
        }
    }
    /// A stress mark sits right before its vowel.
    fn mark(self: *Sounds, start: usize, token: u8) void {
        for (self.from(start), start..) |t, at| if (isVowel(t)) return self.insert(at, token);
    }
};

fn isAlpha(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| if (!std.ascii.isAlphabetic(c)) return false;
    return true;
}
pub fn isDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}
pub fn isUpper(text: []const u8) bool {
    for (text) |c| if (std.ascii.isLower(c)) return false;
    return true;
}
pub fn isLower(text: []const u8) bool {
    for (text) |c| if (std.ascii.isUpper(c)) return false;
    return true;
}
fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn oneOf(word: []const u8, comptime list: []const []const u8) bool {
    inline for (list) |item| if (eql(word, item)) return true;
    return false;
}

pub const Request = struct {
    class: Class,
    currency: u8 = 0,
    is_head: bool = true,
    context: Context = .{},
};

const WordBuffer = [table.MAX_KEY]u8;

pub const Lexicon = struct {
    words: table.Table,

    const Found = struct { tier: pack.Tier, sounds: []const u8 };

    fn exact(self: Lexicon, word: []const u8) ?Found {
        const value = self.words.find(word) orelse return null;
        if (value.len == 0 or value[0] > @backingInt(pack.Tier.varied)) return null;
        return .{ .tier = @fromBackingInt(@intCast(value[0])), .sounds = value[1..] };
    }

    /// The gold or the silver lexicon, which know a word at the start of a
    /// sentence by its plain form and a name by its small letters.
    fn get(self: Lexicon, word: []const u8, silver: bool) ?Found {
        if (self.exact(word)) |found| if ((found.tier == .silver) == silver) return found;
        if (word.len < 2 or word.len > table.MAX_KEY) return null;
        var buffer: WordBuffer = undefined;
        const other = loweredInto(&buffer, word);
        const capital = std.ascii.toUpper(other[0]);
        if (eql(other, word)) {
            if (capital == other[0]) return null;
            other[0] = capital;
        } else {
            if (word[0] != capital or !eql(word[1..], other[1..])) return null;
        }
        const found = self.exact(other) orelse return null;
        return if ((found.tier == .silver) == silver) found else null;
    }
    fn gold(self: Lexicon, word: []const u8) bool {
        return self.get(word, false) != null;
    }
    fn silverHas(self: Lexicon, word: []const u8) bool {
        return self.get(word, true) != null;
    }

    fn variant(entry: []const u8, name: []const u8) ?[]const u8 {
        var at: usize = 0;
        while (at + 2 <= entry.len) {
            const by_letter = entry[at + 1] == pack.SPELLED;
            const size: usize = if (by_letter) 0 else entry[at + 1];
            if (size > entry.len - at - 2) return null;
            if (entry[at] < pack.VARIANTS.len and eql(pack.VARIANTS[entry[at]], name)) return if (by_letter) &.{pack.SPELLED} else entry[at + 2 ..][0..size];
            at += 2 + size;
        }
        return null;
    }

    fn parent(class: Class) []const u8 {
        if (class.starts("VB")) return "VERB";
        if (class.starts("NN")) return "NOUN";
        if (class.starts("RB")) return "ADV";
        if (class.starts("JJ")) return "ADJ";
        return class.text();
    }

    /// Letter by letter, the last one stressed.
    fn spelled(self: Lexicon, word: []const u8, out: *Sounds) bool {
        const start = out.len;
        for (word) |c| {
            if (!std.ascii.isAlphabetic(c)) continue;
            const found = self.exact(&.{std.ascii.toUpper(c)}) orelse {
                out.len = start;
                return false;
            };
            out.add(if (found.tier == .varied) variant(found.sounds, "DEFAULT") orelse "" else found.sounds);
        }
        out.stress(start, 0);
        if (std.mem.findScalarLast(u8, out.from(start), SECONDARY)) |last| out.from(start)[last] = PRIMARY;
        return true;
    }

    fn symbol(word: []const u8) ?[]const u8 {
        if (word.len != 1) return null;
        return switch (word[0]) {
            '%' => "percent",
            '&' => "and",
            '+' => "plus",
            '@' => "at",
            else => null,
        };
    }

    fn isKnown(self: Lexicon, word: []const u8) bool {
        if (self.gold(word) or symbol(word) != null or self.silverHas(word)) return true;
        if (!isAlpha(word)) return false;
        if (word.len == 1) return true;
        if (isUpper(word)) return true;
        return isUpper(word[1..]);
    }

    pub fn lookup(self: Lexicon, given: []const u8, class: Class, stress: ?f32, context: ?Context, out: *Sounds) bool {
        var buffer: WordBuffer = undefined;
        if (given.len > buffer.len) return false;
        var word = given;
        var name: ?bool = null;
        if (isUpper(word) and !self.gold(word)) {
            word = loweredInto(&buffer, word);
            name = class == Class.of("NNP");
        }
        var found = self.get(word, false);
        if (found == null and name != true) found = self.get(word, true);
        const start = out.len;
        var known = false;
        if (found) |entry| {
            var sounds = entry.sounds;
            if (entry.tier == .varied) {
                const chosen = pausing: {
                    if (context) |c| if (c.vowel_next == null) if (variant(sounds, "None")) |v| break :pausing v;
                    break :pausing variant(sounds, class.text()) orelse variant(sounds, parent(class)) orelse variant(sounds, "DEFAULT");
                };
                sounds = chosen orelse &.{pack.SPELLED};
            }
            known = !eql(sounds, &.{pack.SPELLED});
            if (known) out.add(sounds);
        }
        if (!known or (name == true and !out.has(start, PRIMARY))) {
            const kept = out.len;
            if (self.spelled(word, out)) {
                std.mem.copyForwards(u8, out.bytes[start..], out.bytes[kept..out.len]);
                out.len -= kept - start;
                return true;
            }
            if (!known) return false;
        }
        out.stress(start, stress);
        return true;
    }

    fn special(self: Lexicon, word: []const u8, request: Request, stress: ?f32, out: *Sounds) bool {
        const class = request.class;
        const context = request.context;
        if (symbol(word)) |name| return self.lookup(name, .none, null, context, out);
        if (initials(word)) return self.spelled(word, out);
        if (oneOf(word, &.{ "a", "A" })) {
            out.add(if (class == Class.of("DT")) literal("ɐ") else literal("ˈA"));
        } else if (oneOf(word, &.{ "am", "Am", "AM" })) {
            if (class.starts("NN")) return self.spelled(word, out);
            if (context.vowel_next == null or !eql(word, "am") or (stress orelse 0) > 0) return self.lookup("am", .none, null, null, out);
            out.add(literal("ɐm"));
        } else if (oneOf(word, &.{ "an", "An", "AN" })) {
            if (eql(word, "AN") and class.starts("NN")) return self.spelled(word, out);
            out.add(literal("ɐn"));
        } else if (eql(word, "I") and class == Class.of("PRP")) {
            out.add(literal("ˌI"));
        } else if (oneOf(word, &.{ "by", "By", "BY" }) and class.starts("RB")) {
            out.add(literal("bˈI"));
        } else if (oneOf(word, &.{ "to", "To" }) or (eql(word, "TO") and oneOf(class.text(), &.{ "TO", "IN" }))) {
            if (context.vowel_next) |vowel| out.add(if (vowel) literal("tʊ") else literal("tə")) else return self.lookup("to", .none, null, null, out);
        } else if (oneOf(word, &.{ "in", "In" }) or (eql(word, "IN") and class != Class.of("NNP"))) {
            out.add(if (context.vowel_next == null or class != Class.of("IN")) literal("ˈɪn") else literal("ɪn"));
        } else if (oneOf(word, &.{ "the", "The" }) or (eql(word, "THE") and class == Class.of("DT"))) {
            out.add(if (context.vowel_next == true) literal("ði") else literal("ðə"));
        } else if (std.ascii.eqlIgnoreCase(word, "vs") or std.ascii.eqlIgnoreCase(word, "vs.")) {
            return self.lookup("versus", .none, null, context, out);
        } else if (oneOf(word, &.{ "used", "Used", "USED" })) {
            const habit = oneOf(class.text(), &.{ "VBD", "JJ" });
            return self.lookup("used", if (habit and context.to_next) Class.of("VBD") else .none, null, null, out);
        } else return false;
        return true;
    }

    /// U.S., a.m., Ph.D: dots between groups of at most two letters.
    fn initials(word: []const u8) bool {
        const inner = std.mem.trim(u8, word, ".");
        if (std.mem.findScalar(u8, inner, '.') == null) return false;
        var run: usize = 0;
        for (word) |c| {
            if (c == '.') {
                run = 0;
            } else {
                if (!std.ascii.isAlphabetic(c)) return false;
                run += 1;
                if (run > 2) return false;
            }
        }
        return true;
    }

    /// Adds an ending's sound to what was added since `start`.
    fn plural(out: *Sounds, start: usize) void {
        if (out.len == start) return;
        const last = out.bytes[out.len - 1];
        out.add(if (among(last, "ptkfθ")) literal("s") else if (among(last, "szʃʒʧʤ")) literal("ᵻz") else literal("z"));
    }
    fn past(out: *Sounds, start: usize) void {
        if (out.len == start) return;
        const last = out.bytes[out.len - 1];
        if (among(last, "pkfθʃsʧ")) return out.add(literal("t"));
        if (last == of('d')) return out.add(literal("ᵻd"));
        if (last != of('t')) return out.add(literal("d"));
        if (out.len - start < 2) return out.add(literal("ɪd"));
        if (flaps(out.bytes[out.len - 2])) {
            out.len -= 1;
            return out.add(literal("ɾᵻd"));
        }
        out.add(literal("ᵻd"));
    }
    fn progressive(out: *Sounds, start: usize) void {
        if (out.len == start) return;
        if (out.len - start > 1 and out.bytes[out.len - 1] == of('t') and flaps(out.bytes[out.len - 2])) {
            out.len -= 1;
            return out.add(literal("ɾɪŋ"));
        }
        out.add(literal("ɪŋ"));
    }
    fn flaps(token: u8) bool {
        return among(token, "AIOWYiuæɑəɛɪɹʊʌ");
    }

    fn stemS(self: Lexicon, word: []const u8, request: Request, stress: ?f32, out: *Sounds) bool {
        const n = word.len;
        if (n < 3 or word[n - 1] != 's') return false;
        var buffer: WordBuffer = undefined;
        const stem = stem: {
            if (word[n - 2] != 's' and self.isKnown(word[0 .. n - 1])) break :stem word[0 .. n - 1];
            const ies = std.mem.endsWith(u8, word, "ies");
            if ((std.mem.endsWith(u8, word, "'s") or (n > 4 and std.mem.endsWith(u8, word, "es") and !ies)) and self.isKnown(word[0 .. n - 2])) break :stem word[0 .. n - 2];
            if (n > 4 and ies and n <= buffer.len) {
                const single = swapEnd(&buffer, word[0 .. n - 3], 'y');
                if (self.isKnown(single)) break :stem single;
            }
            return false;
        };
        const start = out.len;
        if (!self.lookup(stem, request.class, stress, request.context, out)) return false;
        plural(out, start);
        return true;
    }

    fn stemEd(self: Lexicon, word: []const u8, request: Request, stress: ?f32, out: *Sounds) bool {
        const n = word.len;
        if (n < 4 or word[n - 1] != 'd') return false;
        const stem = if (word[n - 2] != 'd' and self.isKnown(word[0 .. n - 1]))
            word[0 .. n - 1]
        else if (n > 4 and std.mem.endsWith(u8, word, "ed") and !std.mem.endsWith(u8, word, "eed") and self.isKnown(word[0 .. n - 2]))
            word[0 .. n - 2]
        else
            return false;
        const start = out.len;
        if (!self.lookup(stem, request.class, stress, request.context, out)) return false;
        past(out, start);
        return true;
    }

    fn stemIng(self: Lexicon, word: []const u8, request: Request, stress: ?f32, out: *Sounds) bool {
        const n = word.len;
        if (n < 5 or !std.mem.endsWith(u8, word, "ing") or n > table.MAX_KEY) return false;
        var buffer: WordBuffer = undefined;
        const with_e = swapEnd(&buffer, word[0 .. n - 3], 'e');
        const stem = if (n > 5 and self.isKnown(word[0 .. n - 3]))
            word[0 .. n - 3]
        else if (self.isKnown(with_e))
            with_e
        else if (n > 5 and ((word[n - 4] == word[n - 5] and std.mem.findScalar(u8, "bcdgklmnprstvxz", word[n - 4]) != null) or std.mem.endsWith(u8, word, "cking")) and self.isKnown(word[0 .. n - 4]))
            word[0 .. n - 4]
        else
            return false;
        const start = out.len;
        if (!self.lookup(stem, request.class, stress, request.context, out)) return false;
        progressive(out, start);
        return true;
    }

    fn swapEnd(buffer: *WordBuffer, stem: []const u8, letter: u8) []const u8 {
        @memcpy(buffer[0..stem.len], stem);
        buffer[stem.len] = letter;
        return buffer[0 .. stem.len + 1];
    }

    fn getWord(self: Lexicon, given: []const u8, request: Request, stress: ?f32, out: *Sounds) bool {
        if (self.special(given, request, stress, out)) return true;
        var word = given;
        var buffer: WordBuffer = undefined;
        var small: WordBuffer = undefined;
        if (word.len > buffer.len) return false;
        const lower = loweredInto(&buffer, word);
        if (word.len > 1 and !eql(word, lower) and lettersAndApostrophes(word) and
            (request.class != Class.of("NNP") or word.len > 7) and
            !self.gold(word) and !self.silverHas(word) and (isUpper(word) or isLower(word[1..])))
        {
            const start = out.len;
            const known = self.gold(lower) or self.silverHas(lower) or self.stemS(lower, request, stress, out) or
                self.stemEd(lower, request, stress, out) or self.stemIng(lower, request, stress, out);
            out.len = start;
            if (known) word = lower;
        }
        if (self.isKnown(word)) return self.lookup(word, request.class, stress, request.context, out);
        if (std.mem.endsWith(u8, word, "s'")) {
            const n = word.len;
            @memcpy(small[0 .. n - 2], word[0 .. n - 2]);
            small[n - 2 ..][0..2].* = "'s".*;
            if (self.isKnown(small[0..n])) return self.lookup(small[0..n], request.class, stress, request.context, out);
        }
        if (std.mem.endsWith(u8, word, "'") and self.isKnown(word[0 .. word.len - 1])) return self.lookup(word[0 .. word.len - 1], request.class, stress, request.context, out);
        return self.stemS(word, request, stress, out) or self.stemEd(word, request, stress, out) or
            self.stemIng(word, request, stress orelse 0.5, out);
    }

    fn lettersAndApostrophes(word: []const u8) bool {
        var any = false;
        for (word) |c| {
            if (c == '\'') continue;
            if (!std.ascii.isAlphabetic(c)) return false;
            any = true;
        }
        return any;
    }

    /// The whole lexicon: a word, or a number with its ending and currency.
    pub fn say(self: Lexicon, word: []const u8, request: Request, out: *Sounds) bool {
        const stress: ?f32 = if (isLower(word)) null else if (isUpper(word)) 2 else 0.5;
        const start = out.len;
        if (self.getWord(word, request, stress, out)) {
            if (units(request.currency)) |unit| {
                out.add(literal(" "));
                self.money(unit[0], out);
            }
            return true;
        }
        out.len = start;
        if (isNumber(word, request.is_head)) return self.number(word, request, out);
        return false;
    }

    fn units(currency: u8) ?[2][]const u8 {
        return switch (currency) {
            '$' => .{ "dollar", "cent" },
            POUND => .{ "pound", "pence" },
            EURO => .{ "euro", "cent" },
            else => null,
        };
    }
    fn money(self: Lexicon, unit: []const u8, out: *Sounds) void {
        const start = out.len;
        if (self.lookup(unit, .none, null, null, out)) plural(out, start);
    }

    const endings = [_][]const u8{ "ing", "'d", "ed", "'s", "st", "nd", "rd", "th", "s" };

    fn isNumber(given: []const u8, is_head: bool) bool {
        var word = given;
        const any = for (word) |c| {
            if (std.ascii.isDigit(c)) break true;
        } else false;
        if (!any) return false;
        inline for (endings) |ending| if (std.mem.endsWith(u8, word, ending)) {
            word = word[0 .. word.len - ending.len];
            break;
        };
        for (word, 0..) |c, i| if (!std.ascii.isDigit(c) and c != ',' and c != '.' and !(is_head and i == 0 and c == '-')) return false;
        return true;
    }

    /// The words of a number, each looked up, a space between them.
    const Speech = struct {
        lexicon: Lexicon,
        out: *Sounds,
        start: usize,
        words: numbers.Words = .{},

        fn flush(self: *Speech) void {
            for (self.words.items()) |word| self.one(word, if (eql(word, "point")) -2 else null);
            self.words.count = 0;
        }
        fn one(self: *Speech, word: []const u8, stress: ?f32) void {
            if (self.out.len > self.start) self.out.add(literal(" "));
            _ = self.lexicon.lookup(word, .none, stress, null, self.out);
        }
    };

    fn number(self: Lexicon, given: []const u8, request: Request, out: *Sounds) bool {
        const start = out.len;
        var speech: Speech = .{ .lexicon = self, .out = out, .start = start };
        var end = given.len;
        while (end > 0 and (std.ascii.isLower(given[end - 1]) or given[end - 1] == '\'')) end -= 1;
        const suffix = given[end..];
        var word = given[0..end];
        const order = oneOf(suffix, &.{ "st", "nd", "rd", "th" });
        const negative = std.mem.startsWith(u8, word, "-");
        if (negative) {
            speech.one("minus", null);
            word = word[1..];
        }
        var plain_buffer: [64]u8 = undefined;
        if (word.len == 0 or word.len > plain_buffer.len) return false;
        const plain = plain_buffer[0..std.mem.replacementSize(u8, word, ",", "")];
        _ = std.mem.replace(u8, word, ",", "", plain);
        const dots = std.mem.countScalar(u8, word, '.');
        const words = &speech.words;
        const currency = units(request.currency);
        if (isDigits(word) and order) {
            if (std.fmt.parseInt(u64, word, 10)) |value| numbers.ordinal(value, words) else |_| numbers.digits(word, words);
        } else if (!negative and word.len == 4 and currency == null and isDigits(word)) {
            numbers.year(std.fmt.parseInt(u64, word, 10) catch unreachable, words);
        } else if (!request.is_head and dots == 0) {
            // Inside a word: a code or a serial number.
            if (plain.len == 0) return false;
            if (plain[0] == '0' or plain.len > 3) {
                numbers.digits(plain, words);
            } else if (plain.len == 3 and !std.mem.endsWith(u8, plain, "00")) {
                numbers.digits(plain[0..1], words);
                if (plain[1] == '0') {
                    speech.flush();
                    speech.one("O", -2);
                    numbers.digits(plain[2..], words);
                } else numbers.whole(plain[1..], words);
            } else numbers.whole(plain, words);
        } else if (dots > 1 or !request.is_head) {
            // A version or an address: the parts, dots unsaid.
            var parts = std.mem.tokenizeScalar(u8, plain, '.');
            while (parts.next()) |part| {
                const zeros = std.mem.trimStart(u8, part[1..], "0").len == 0;
                if (part[0] == '0' or (part.len != 2 and !zeros)) numbers.digits(part, words) else numbers.whole(part, words);
            }
        } else if (currency != null and isCurrency(word)) {
            self.price(plain, currency.?, &speech);
        } else if (dots == 0) {
            const value = std.fmt.parseInt(u64, plain, 10) catch null;
            if (value == null) numbers.digits(plain, words) else if (order) numbers.ordinal(value.?, words) else numbers.cardinal(value.?, words);
        } else if (plain[0] == '.') {
            words.add("point");
            numbers.digits(plain, words);
        } else numbers.decimal(plain, words);
        speech.flush();
        if (out.len == start) return false;
        if (oneOf(suffix, &.{ "s", "'s" })) plural(out, start);
        if (oneOf(suffix, &.{ "ed", "'d" })) past(out, start);
        if (eql(suffix, "ing")) progressive(out, start);
        return true;
    }

    fn isCurrency(word: []const u8) bool {
        const dot = std.mem.findScalar(u8, word, '.') orelse return true;
        const cents = word[dot + 1 ..];
        return std.mem.findScalar(u8, cents, '.') == null and cents.len < 3;
    }

    fn price(self: Lexicon, plain: []const u8, unit: [2][]const u8, speech: *Speech) void {
        const dot = std.mem.findScalar(u8, plain, '.') orelse plain.len;
        const big = plain[0..dot];
        const small = if (dot < plain.len) plain[dot + 1 ..] else "";
        const big_value = std.fmt.parseInt(u64, if (big.len == 0) "0" else big, 10) catch 2;
        var small_value = std.fmt.parseInt(u64, if (small.len == 0) "0" else small, 10) catch 0;
        // $1.5 is one dollar fifty.
        if (small.len == 1) small_value *= 10;
        if (big_value != 0 or small_value == 0) {
            if (big.len == 0) speech.words.add("zero") else numbers.whole(big, &speech.words);
            speech.flush();
            speech.out.add(literal(" "));
            if (big_value == 1) _ = self.lookup(unit[0], .none, null, null, speech.out) else self.money(unit[0], speech.out);
            if (small_value != 0) speech.one("and", null);
        }
        if (small_value == 0) return;
        numbers.cardinal(small_value, &speech.words);
        speech.flush();
        speech.out.add(literal(" "));
        if (small_value == 1 or eql(unit[1], "pence")) _ = self.lookup(unit[1], .none, null, null, speech.out) else self.money(unit[1], speech.out);
    }
};

fn loweredInto(to: []u8, text: []const u8) []u8 {
    for (to[0..text.len], text) |*c, x| c.* = std.ascii.toLower(x);
    return to[0..text.len];
}
