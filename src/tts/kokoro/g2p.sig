//! One sentence of plain text to phonemes: misaki's `G2P` for US English
//! (Apache-2.0) with a tagger and a tokenizer of our own size in place of
//! spaCy. Text arrives from normalize.sig: ASCII and the marks below.
const std = @import("std");
const lexicons = @import("lexicon.sig");
const nn = @import("nn.sig");
const phonemes = @import("phonemes.sig");
const spell = @import("spell.sig");
const tagger = @import("tagger.sig");
const table = @import("table.sig");

const Class = tagger.Class;
const Sounds = lexicons.Sounds;
const literal = phonemes.literal;
const of = phonemes.of;

/// Marks outside ASCII, one byte each.
pub const Mark = struct {
    pub const dash = 0x80;
    pub const ellipsis = 0x81;
    pub const open_quote = 0x82;
    pub const close_quote = 0x83;
    pub const pound = lexicons.POUND;
    pub const euro = lexicons.EURO;
};

pub const MAX_SENTENCE = 1024;

const to_class = Class.of("TO");
const in_class = Class.of("IN");

const Token = struct {
    text: []const u8,
    space: bool,
    class: Class = .none,
};

/// A piece of a token. `sounds` indexes the pool once it is known.
const Part = struct {
    text: []const u8,
    space: bool,
    class: Class,
    is_head: bool = true,
    /// "2" between letters is "to".
    alias: []const u8 = "",
    currency: u8 = 0,
    prespace: bool = false,
    known: bool = false,
    first: usize = 0,
    len: usize = 0,
};
const Word = struct { first: usize, count: usize, open: bool };

pub const Workspace = struct {
    tokens: [MAX_SENTENCE]Token = undefined,
    texts: [MAX_SENTENCE][]const u8 = undefined,
    classes: [MAX_SENTENCE]Class = undefined,
    parts: [MAX_SENTENCE]Part = undefined,
    words: [MAX_SENTENCE]Word = undefined,
    pool: [12 * MAX_SENTENCE]u8 = undefined,
    pool_used: usize = 0,
    scratch: Sounds = .{},
    merged: [MAX_SENTENCE]u8 = undefined,

    fn set(self: *Workspace, part: *Part, sounds: []const u8) void {
        const n = @min(sounds.len, self.pool.len - self.pool_used);
        @memcpy(self.pool[self.pool_used..][0..n], sounds[0..n]);
        part.known = true;
        part.first = self.pool_used;
        part.len = n;
        self.pool_used += n;
    }
    fn get(self: *Workspace, part: Part) []u8 {
        return self.pool[part.first..][0..part.len];
    }
};

pub const Speller = struct {
    lexicon: lexicons.Lexicon,
    classes: table.Table,
    /// The spelling network, with memory for it.
    net: *const nn.Net,

    /// Appends the sentence's phonemes to `out`.
    pub fn sentence(self: *const Speller, work: *Workspace, text: []const u8, out: *Sounds) nn.Error!void {
        std.debug.assert(text.len <= MAX_SENTENCE);
        work.pool_used = 0;
        const tokens = tokenize(text, &work.tokens);
        for (tokens, 0..) |token, i| {
            work.texts[i] = switch (token.text[0]) {
                Mark.open_quote => "``",
                Mark.close_quote => "''",
                else => token.text,
            };
            work.classes[i] = token.class;
        }
        tagger.tag(self.classes, work.texts[0..tokens.len], work.classes[0..tokens.len]);
        for (tokens, 0..) |*token, i| token.class = work.classes[i];
        const words = split(work, tokens);

        var context: lexicons.Context = .{};
        var i = words.len;
        while (i > 0) {
            i -= 1;
            const parts = work.parts[words[i].first..][0..words[i].count];
            if (parts.len > 1) {
                try self.group(work, parts, &context);
            } else {
                const part = &parts[0];
                if (!part.known) {
                    work.scratch.len = 0;
                    if (!self.say(part.*, partText(part.*), context, &work.scratch)) try self.fallback(partText(part.*), &work.scratch);
                    work.set(part, work.scratch.from(0));
                }
                context = after(context, work.get(part.*), part.text, part.class);
            }
        }

        for (words) |word| {
            const start = out.len;
            for (work.parts[word.first..][0..word.count]) |part| {
                if (part.prespace and out.len > start and part.len > 0 and out.bytes[out.len - 1] != of(' ')) out.add(literal(" "));
                out.add(work.get(part));
            }
            if (work.parts[word.first + word.count - 1].space) out.add(literal(" "));
        }
        for (out.from(0)) |*t| t.* = switch (t.*) {
            of('ɾ') => of('T'),
            of('ʔ') => of('t'),
            else => |other| other,
        };
    }

    fn partText(part: Part) []const u8 {
        return if (part.alias.len > 0) part.alias else part.text;
    }

    fn say(self: *const Speller, part: Part, text: []const u8, context: lexicons.Context, out: *Sounds) bool {
        return self.lexicon.say(text, .{ .class = part.class, .currency = part.currency, .is_head = part.is_head, .context = context }, out);
    }

    fn fallback(self: *const Speller, text: []const u8, out: *Sounds) nn.Error!void {
        // Marks alone have no sound.
        const any = for (text) |c| {
            if (std.ascii.isAlphanumeric(c)) break true;
        } else false;
        if (!any) return;
        var sounds: [spell.MAX_SOUNDS]u8 = undefined;
        out.add(try spell.spell(self.net, text, &sounds));
    }

    /// Parts with no space between them: the longest run the lexicon knows
    /// from the right, then what is left of it.
    fn group(self: *const Speller, work: *Workspace, parts: []Part, context: *lexicons.Context) nn.Error!void {
        var left: usize = 0;
        var right = parts.len;
        const unknown = while (left < right) {
            const free = for (parts[left..right]) |part| {
                if (part.alias.len > 0 or part.known) break false;
            } else true;
            const whole = merge(work, parts[left..right]);
            work.scratch.len = 0;
            if (free and self.say(whole, whole.text, context.*, &work.scratch)) {
                work.set(&parts[left], work.scratch.from(0));
                for (parts[left + 1 .. right]) |*part| work.set(part, "");
                context.* = after(context.*, work.get(parts[left]), whole.text, whole.class);
                right = left;
                left = 0;
            } else if (left + 1 < right) {
                left += 1;
            } else {
                right -= 1;
                const part = &parts[right];
                if (!part.known) {
                    if (part.alias.len > 0) {
                        work.scratch.len = 0;
                        _ = self.say(part.*, part.alias, context.*, &work.scratch);
                        work.set(part, work.scratch.from(0));
                        context.* = after(context.*, work.get(part.*), part.text, part.class);
                    } else if (junk(part.text)) work.set(part, "") else break true;
                }
                left = 0;
            }
        } else false;
        if (unknown) {
            const whole = merge(work, parts);
            work.scratch.len = 0;
            try self.fallback(whole.text, &work.scratch);
            work.set(&parts[0], work.scratch.from(0));
            for (parts[1..]) |*part| work.set(part, "");
            context.* = after(context.*, work.get(parts[0]), whole.text, whole.class);
            return;
        }
        resolve(work, parts);
    }

    /// One part out of several: the text run together, the class of the most
    /// telling one.
    fn merge(work: *Workspace, parts: []const Part) Part {
        var used: usize = 0;
        var best: usize = 0;
        var most: usize = 0;
        var whole = parts[0];
        for (parts, 0..) |part, i| {
            const n = @min(part.text.len, work.merged.len - used);
            @memcpy(work.merged[used..][0..n], part.text[0..n]);
            used += n;
            var weight: usize = 0;
            for (part.text) |c| weight += if (std.ascii.isUpper(c)) 2 else 1;
            if (weight > most) {
                most = weight;
                best = i;
            }
            whole.currency = @max(whole.currency, part.currency);
        }
        whole.text = work.merged[0..used];
        whole.class = parts[best].class;
        return whole;
    }

    /// Spaces inside a mixed word like "GPT-4", and at most half of a
    /// compound's parts with full stress.
    fn resolve(work: *Workspace, parts: []Part) void {
        var kinds = [3]bool{ false, false, false };
        var slash = false;
        for (parts) |part| for (part.text) |c| {
            if (c == '/') slash = true;
            if (junk(&.{c})) continue;
            kinds[if (std.ascii.isAlphabetic(c)) 0 else if (std.ascii.isDigit(c)) 1 else 2] = true;
        };
        const prespace = slash or @as(u2, @intFromBool(kinds[0])) + @intFromBool(kinds[1]) + @intFromBool(kinds[2]) > 1;
        for (parts[1..]) |*part| part.prespace = prespace;
        if (prespace) return;
        const Weight = struct { stressed: bool, weight: usize, at: usize };
        var weights: [MAX_SENTENCE]Weight = undefined;
        var count: usize = 0;
        var stressed: usize = 0;
        for (parts, 0..) |part, i| {
            if (part.len == 0) continue;
            var item: Weight = .{ .stressed = false, .weight = 0, .at = i };
            for (work.get(part)) |t| {
                if (t == lexicons.PRIMARY) item.stressed = true;
                item.weight += if (lexicons.among(t, "AIOQWYʤʧ")) 2 else 1;
            }
            stressed += @intFromBool(item.stressed);
            weights[count] = item;
            count += 1;
        }
        if (count == 2 and parts[weights[0].at].text.len == 1) return soften(work, &parts[weights[1].at]);
        if (count < 2 or stressed <= (count + 1) / 2) return;
        const lighter = struct {
            fn before(_: void, a: Weight, b: Weight) bool {
                if (a.stressed != b.stressed) return !a.stressed;
                return if (a.weight != b.weight) a.weight < b.weight else a.at < b.at;
            }
        }.before;
        std.sort.insertion(Weight, weights[0..count], {}, lighter);
        for (weights[0 .. count / 2]) |item| soften(work, &parts[item.at]);
    }

    fn soften(work: *Workspace, part: *Part) void {
        work.scratch.len = 0;
        work.scratch.add(work.get(part.*));
        work.scratch.stress(0, -0.5);
        work.set(part, work.scratch.from(0));
    }
};

fn junk(text: []const u8) bool {
    for (text) |c| if (std.mem.findScalar(u8, "',-._/", c) == null) return false;
    return true;
}

fn after(before: lexicons.Context, sounds: []const u8, text: []const u8, class: Class) lexicons.Context {
    var vowel = before.vowel_next;
    for (sounds) |t| {
        if (lexicons.among(t, ";:,.!?—…")) {
            vowel = null;
        } else if (lexicons.isVowel(t)) {
            vowel = true;
        } else if (lexicons.among(t, "bdfhjklmnpstvwzðŋɡɹɾʃʒʤʧθ")) {
            vowel = false;
        } else continue;
        break;
    }
    const to = std.mem.eql(u8, text, "to") or std.mem.eql(u8, text, "To") or
        (std.mem.eql(u8, text, "TO") and (class == to_class or class == in_class));
    return .{ .vowel_next = vowel, .to_next = to };
}

/// Tokens into parts, parts into words, with the marks' sounds filled in.
fn split(work: *Workspace, tokens: []const Token) []Word {
    var parts: usize = 0;
    var words: usize = 0;
    var currency: u8 = 0;
    for (tokens, 0..) |token, i| {
        const first = parts;
        var pieces: Pieces = .{ .text = token.text };
        while (pieces.next()) |piece| {
            if (parts == work.parts.len) break;
            work.parts[parts] = .{ .text = piece, .space = false, .class = token.class };
            parts += 1;
        }
        if (parts == first) {
            if (words > 0 and token.space) {
                work.parts[parts - 1].space = true;
                work.words[words - 1].open = false;
            }
            continue;
        }
        work.parts[parts - 1].space = token.space;
        for (first..parts) |j| {
            const part = &work.parts[j];
            const c = part.text[0];
            if (part.class == Class.of("$") and part.text.len == 1 and (c == '$' or c == Mark.pound or c == Mark.euro)) {
                currency = c;
                work.set(part, "");
            } else if (punctuation(part.*)) |sounds| {
                work.set(part, sounds);
            } else if (currency != 0) {
                if (part.class != Class.of("CD")) {
                    currency = 0;
                } else if (j + 1 == parts and (i + 1 == tokens.len or tokens[i + 1].class != Class.of("CD"))) {
                    part.currency = currency;
                }
            } else if (j > first and j + 1 < parts and std.mem.eql(u8, part.text, "2") and
                std.ascii.isAlphabetic(work.parts[j - 1].text[work.parts[j - 1].text.len - 1]) and std.ascii.isAlphabetic(work.parts[j + 1].text[0]))
            {
                part.alias = "to";
            }
            const alone = part.known or part.alias.len > 0;
            if (!alone and words > 0 and work.words[words - 1].open) {
                part.is_head = false;
                work.words[words - 1].count += 1;
            } else {
                work.words[words] = .{ .first = j, .count = 1, .open = !alone };
                words += 1;
            }
            if (part.space) work.words[words - 1].open = false;
        }
    }
    return work.words[0..words];
}

fn punctuation(part: Part) ?[]const u8 {
    const is = struct {
        fn is(class: Class, comptime name: []const u8) bool {
            return class == Class.of(name);
        }
    }.is;
    const class = part.class;
    if (is(class, "(")) return literal("(");
    if (is(class, ")")) return literal(")");
    if (is(class, "``")) return literal("“");
    if (is(class, "''")) return literal("”");
    if (!is(class, ".") and !is(class, ",") and !is(class, ":") and !is(class, "$") and !is(class, "#")) return null;
    return switch (part.text[0]) {
        '.' => literal("."),
        ',' => literal(","),
        '!' => literal("!"),
        '?' => literal("?"),
        ';' => literal(";"),
        ':' => literal(":"),
        '-', Mark.dash => literal("—"),
        Mark.ellipsis => literal("…"),
        else => if (std.ascii.isAlphabetic(part.text[0])) null else "",
    };
}

/// misaki's sub-token pattern: capitals, digits and letters apart, apostrophes
/// kept inside words.
const Pieces = struct {
    text: []const u8,
    at: usize = 0,

    fn next(self: *Pieces) ?[]const u8 {
        while (self.at < self.text.len) {
            const n = self.match();
            const start = self.at;
            self.at += @max(n, 1);
            if (n > 0) return self.text[start..self.at];
        }
        return null;
    }

    fn match(self: *const Pieces) usize {
        const text = self.text[self.at..];
        const c = text[0];
        const quotes = count(text, isQuote);
        if (self.at == 0 and quotes > 0) return quotes;
        const upper = std.ascii.isUpper;
        const lower = std.ascii.isLower;
        const alpha = std.ascii.isAlphabetic;
        const digit = std.ascii.isDigit;
        if (text.len > 2 and upper(c) and upper(text[1]) and lower(text[2])) return 1;
        {
            var n: usize = if (self.at == 0 and c == '-') 1 else 0;
            const from = n;
            while (n < text.len) {
                if (digit(text[n])) n += 1 else if ((text[n] == ',' or text[n] == '.') and n + 1 < text.len and digit(text[n + 1])) n += 2 else break;
            }
            if (n > from) return n;
        }
        const joins = count(text, isJoin);
        if (joins > 0) return joins;
        if (quotes > 1) return quotes;
        if (alpha(c)) {
            // Letters up to a small one with a capital after it: camelCase.
            var n: usize = 0;
            while (n < text.len) {
                if (alpha(text[n])) {
                    if (lower(text[n]) and n + 1 < text.len and upper(text[n + 1])) return n + 1;
                    n += 1;
                } else if (isQuote(text[n]) and n + 1 < text.len and alpha(text[n + 1])) {
                    n += 1;
                } else break;
            }
            // Otherwise letters, then apostrophes with one letter each.
            n = count(text, std.ascii.isAlphabetic);
            while (n + 1 < text.len and isQuote(text[n]) and alpha(text[n + 1])) n += 2;
            return n;
        }
        if (!isQuote(c)) return 1;
        return if (quotes == text.len) quotes else 0;
    }

    fn count(text: []const u8, comptime is: fn (u8) bool) usize {
        for (text, 0..) |c, i| if (!is(c)) return i;
        return text.len;
    }
    fn isQuote(c: u8) bool {
        return c == '\'';
    }
    fn isJoin(c: u8) bool {
        return c == '-' or c == '_';
    }
};

/// Words and marks of a sentence, the Penn Treebank way: endings like "n't"
/// and "'s" are tokens of their own for the tagger.
fn tokenize(text: []const u8, out: []Token) []Token {
    var count: usize = 0;
    var chunks: usize = 0;
    var quote_open = false;
    while (chunks < text.len) {
        if (text[chunks] == ' ') {
            chunks += 1;
            continue;
        }
        const end = std.mem.findScalarPos(u8, text, chunks, ' ') orelse text.len;
        var start = chunks;
        var stop = end;
        chunks = end;
        const first = count;
        if (std.ascii.eqlIgnoreCase(text[start..stop], "'n'")) {
            push(out, &count, text[start..stop], Class.of("CC"));
            start = stop;
        }
        // Marks in front.
        while (start < stop) {
            const c = text[start];
            const class: Class = switch (c) {
                '(', '[', '{' => Class.of("("),
                ')', ']', '}' => Class.of(")"),
                Mark.open_quote => Class.of("``"),
                Mark.close_quote => Class.of("''"),
                '"' => quote: {
                    quote_open = !quote_open;
                    break :quote if (quote_open) Class.of("``") else Class.of("''");
                },
                '\'' => if (stop - start > 1 and !startsWord(text[start..stop])) Class.of("``") else break,
                '$', Mark.pound, Mark.euro => Class.of("$"),
                '#' => Class.of("#"),
                ',' => Class.of(","),
                ':', ';', Mark.dash, Mark.ellipsis => Class.of(":"),
                '-' => if (stop - start == 1) Class.of(":") else break,
                '.', '!', '?' => if (stop - start == 1 or !std.ascii.isDigit(text[start + 1])) Class.of(".") else break,
                '%', '&', '+', '*', '=', '~', '<', '>', '|', '\\', '^', '/', '@' => .none,
                else => break,
            };
            push(out, &count, text[start..][0..1], class);
            start += 1;
        }
        // Marks behind, collected back to front.
        const Tail = struct { text: []const u8, class: Class };
        var tail: [64]Tail = undefined;
        var tails: usize = 0;
        while (start < stop and tails < tail.len) {
            const word = text[start..stop];
            const c = word[word.len - 1];
            var size: usize = 1;
            const class: Class = switch (c) {
                '(', '[', '{' => Class.of("("),
                ')', ']', '}' => Class.of(")"),
                Mark.open_quote => Class.of("``"),
                Mark.close_quote => Class.of("''"),
                '"' => quote: {
                    quote_open = !quote_open;
                    break :quote if (quote_open) Class.of("``") else Class.of("''");
                },
                '\'' => if (word.len > 1 and (word[word.len - 2] == 's' or word[word.len - 2] == 'S')) Class.of("POS") else Class.of("''"),
                ',' => Class.of(","),
                ':', ';', Mark.dash, Mark.ellipsis => Class.of(":"),
                '!', '?' => Class.of("."),
                '.' => if (keepsDot(word)) break else Class.of("."),
                '%', '&', '+', '*', '=', '~', '<', '>', '|', '\\', '^', '/' => .none,
                else => ending: {
                    size = suffix(word);
                    if (size == 0) break;
                    break :ending .none;
                },
            };
            tail[tails] = .{ .text = word[word.len - size ..], .class = class };
            tails += 1;
            stop -= size;
        }
        // Inside: hyphens, dashes and marks between letters.
        while (start < stop) {
            const word = text[start..stop];
            const cut = inside(word) orelse {
                push(out, &count, word, .none);
                break;
            };
            push(out, &count, word[0..cut], .none);
            const c = word[cut];
            push(out, &count, word[cut..][0..1], switch (c) {
                '-' => .hyphen,
                Mark.dash, Mark.ellipsis, ':', ';' => Class.of(":"),
                ',' => Class.of(","),
                Mark.open_quote => Class.of("``"),
                Mark.close_quote => Class.of("''"),
                '(', '[' => Class.of("("),
                ')', ']' => Class.of(")"),
                '!', '?' => Class.of("."),
                else => .none,
            });
            start += cut + 1;
        }
        while (tails > 0) {
            tails -= 1;
            push(out, &count, tail[tails].text, tail[tails].class);
        }
        if (count > first and end < text.len) out[count - 1].space = true;
    }
    return out[0..count];
}

fn push(out: []Token, count: *usize, text: []const u8, class: Class) void {
    if (count.* == out.len or text.len == 0) return;
    // Money and years hang on numbers: not left to the tagger's guess.
    const number = for (text) |c| {
        if (!std.ascii.isDigit(c) and c != '.' and c != ',') break false;
    } else std.ascii.isDigit(text[0]);
    out[count.*] = .{ .text = text, .space = false, .class = if (number) Class.of("CD") else class };
    count.* += 1;
}

/// Words that begin with an apostrophe.
fn startsWord(text: []const u8) bool {
    inline for (.{ "'em", "'cause", "'til", "'tis", "'twas", "'bout", "'round", "'cuz" }) |word| {
        if (std.ascii.startsWithIgnoreCase(text, word) and (text.len == word.len or !std.ascii.isAlphabetic(text[word.len]))) return true;
    }
    // '90s, and an ending on its own.
    return std.ascii.isDigit(text[1]) or suffix(text) == text.len;
}

/// Length of a verb or possessive ending with its apostrophe.
fn suffix(word: []const u8) usize {
    inline for (.{ "n't", "'s", "'re", "'ve", "'ll", "'d", "'m" }) |ending| {
        if (word.len >= ending.len and std.ascii.endsWithIgnoreCase(word, ending)) return ending.len;
    }
    return 0;
}

/// U.S. and J. keep their dot; "end." does not.
fn keepsDot(word: []const u8) bool {
    const inner = word[0 .. word.len - 1];
    if (inner.len == 0) return false;
    if (inner.len == 1) return std.ascii.isUpper(inner[0]);
    if (std.ascii.eqlIgnoreCase(inner, "etc")) return false;
    var run: usize = 0;
    var dots: usize = 0;
    for (inner) |c| {
        if (c == '.') {
            dots += 1;
            run = 0;
        } else {
            if (!std.ascii.isAlphabetic(c)) return false;
            run += 1;
            if (run > 2) return false;
        }
    }
    return dots > 0;
}

fn inside(word: []const u8) ?usize {
    if (word.len < 3) return null;
    for (word[1 .. word.len - 1], 1..) |c, i| {
        const before = std.ascii.isAlphanumeric(word[i - 1]);
        const letter = std.ascii.isAlphabetic(word[i + 1]);
        switch (c) {
            '-', ':', '=', '<', '>', '/' => if (before and letter) return i,
            ',' => if (std.ascii.isAlphabetic(word[i - 1]) and letter) return i,
            Mark.dash, Mark.ellipsis, Mark.open_quote, Mark.close_quote, '(', ')', '[', ']', '!', '?', ';', '"' => return i,
            else => {},
        }
    }
    return null;
}
