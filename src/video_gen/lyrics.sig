//! What is said in a clip: the spoken words cut into the pieces the clip
//! model knows, and the net that reads them. Written after ACE-Step's
//! lyric_tokenizer.py and lyric_encoder.py (Apache-2.0) as they are in
//! UniVerse-1 (Dorniwang/UniVerse-1-code, Apache-2.0).
//!
//! `speech_words.txt` is made of ACE-Step's vocab.json: the 6,681 pieces in
//! the order of their numbers, an empty line, and the 8,532 pairs that are
//! joined, the first ones first.
const std = @import("std");
const gen = @import("image_gen");
const unicode = @import("unicode");
const files = @import("files.sig");
const here = @import("here.sig");
const weights = gen.weights;
const plain = gen.plain;
const Worker = here.Worker;
const Map = here.Map;
const Dense = here.Dense;
pub const Error = here.Error;

/// The most pieces the model looks at.
pub const max_pieces = 128;
/// Pieces of a clip in which nobody speaks: all of them the number 0.
pub const silent = 32;
const start = 261;
const stop = 2;
const blank = 2;
const unknown = 1;
const piece_count = 6681;
const join_count = 8532;

pub const Language = struct {
    code: []const u8,
    name: []const u8,
    id: u32,
    /// Words written shorter, with a point behind.
    short: []const [2][]const u8 = &.{},
    /// & @ % # $ £ °
    signs: ?[7][]const u8 = null,
    /// It has to be written in Latin letters.
    spelled: bool = false,
    /// Words that nearly every sentence has, to tell the languages with
    /// Latin letters apart.
    common: []const u8 = "",
};
pub const languages = [_]Language{
    .{ .code = "en", .name = "English", .id = 259, .short = &.{ .{ "mrs", "misess" }, .{ "mr", "mister" }, .{ "dr", "doctor" }, .{ "st", "saint" }, .{ "co", "company" }, .{ "jr", "junior" }, .{ "maj", "major" }, .{ "gen", "general" }, .{ "drs", "doctors" }, .{ "rev", "reverend" }, .{ "lt", "lieutenant" }, .{ "hon", "honorable" }, .{ "sgt", "sergeant" }, .{ "capt", "captain" }, .{ "esq", "esquire" }, .{ "ltd", "limited" }, .{ "col", "colonel" }, .{ "ft", "fort" } }, .signs = .{ "and", "at", "percent", "hash", "dollar", "pound", "degree" }, .common = "the and a you is are of to in my that it this with for we i have good not so what" },
    .{ .code = "de", .name = "German", .id = 260, .short = &.{ .{ "fr", "frau" }, .{ "dr", "doktor" }, .{ "st", "sankt" }, .{ "co", "firma" }, .{ "jr", "junior" } }, .signs = .{ "und", "at", "prozent", "raute", "dollar", "pfund", "grad" }, .common = "der die das und ist ich nicht ein eine einen wir sie es mein meine guten auf mit zu den im für wie war" },
    .{ .code = "fr", .name = "French", .id = 262, .short = &.{ .{ "mme", "madame" }, .{ "mr", "monsieur" }, .{ "dr", "docteur" }, .{ "st", "saint" }, .{ "co", "compagnie" }, .{ "jr", "junior" }, .{ "ltd", "limitée" } }, .signs = .{ "et", "arobase", "pour cent", "dièse", "dollar", "livre", "degrés" }, .common = "le la les et est je vous nous un une des du pas mon que dans pour il elle ce au bonjour" },
    .{ .code = "es", .name = "Spanish", .id = 284, .short = &.{ .{ "sra", "señora" }, .{ "sr", "señor" }, .{ "dr", "doctor" }, .{ "dra", "doctora" }, .{ "st", "santo" }, .{ "co", "compañía" }, .{ "jr", "junior" }, .{ "ltd", "limitada" } }, .signs = .{ "y", "arroba", "por ciento", "numeral", "dolar", "libra", "grados" }, .common = "el la los las y es que no un una en mi con por para del está yo buenos muy estoy" },
    .{ .code = "it", .name = "Italian", .id = 285, .short = &.{ .{ "sig", "signore" }, .{ "dr", "dottore" }, .{ "st", "santo" }, .{ "co", "compagnia" }, .{ "jr", "junior" }, .{ "ltd", "limitata" } }, .signs = .{ "e", "chiocciola", "per cento", "cancelletto", "dollaro", "sterlina", "gradi" }, .common = "il la lo che e è non un una di del per con mio buona sono ciao gli della questo mi ti" },
    .{ .code = "pt", .name = "Portuguese", .id = 286, .short = &.{ .{ "sra", "senhora" }, .{ "sr", "senhor" }, .{ "dr", "doutor" }, .{ "dra", "doutora" }, .{ "st", "santo" }, .{ "co", "companhia" }, .{ "jr", "júnior" }, .{ "ltd", "limitada" } }, .signs = .{ "e", "arroba", "por cento", "cardinal", "dólar", "libra", "graus" }, .common = "o a os as e é que não um uma de do da em meu com para bom está eu você muito" },
    .{ .code = "pl", .name = "Polish", .id = 294, .short = &.{ .{ "p", "pani" }, .{ "m", "pan" }, .{ "dr", "doktor" }, .{ "sw", "święty" }, .{ "jr", "junior" } }, .signs = .{ "i", "małpa", "procent", "krzyżyk", "dolar", "funt", "stopnie" }, .common = "i w nie jest to się na z że jestem jak dzień moi dobry my ty co tak" },
    .{ .code = "tr", .name = "Turkish", .id = 295, .short = &.{ .{ "b", "bay" }, .{ "byk", "büyük" }, .{ "dr", "doktor" } }, .signs = .{ "ve", "at", "yüzde", "diyez", "dolar", "sterlin", "derece" }, .common = "ve bir bu ben sen çok için iyi ne değil var benim merhaba günaydın gün" },
    .{ .code = "ru", .name = "Russian", .id = 267, .short = &.{ .{ "г-жа", "госпожа" }, .{ "г-н", "господин" }, .{ "д-р", "доктор" } }, .signs = .{ "и", "собака", "процентов", "номер", "доллар", "фунт", "градус" } },
    .{ .code = "cs", .name = "Czech", .id = 293, .short = &.{ .{ "dr", "doktor" }, .{ "ing", "inženýr" }, .{ "p", "pan" } }, .signs = .{ "a", "na", "procento", "křížek", "dolar", "libra", "stupně" }, .common = "a je to se na v jsem dobrý že já ty jak ale den není moji můj si" },
    .{ .code = "nl", .name = "Dutch", .id = 297, .short = &.{ .{ "dhr", "de heer" }, .{ "mevr", "mevrouw" }, .{ "dr", "dokter" }, .{ "jhr", "jonkheer" } }, .signs = .{ "en", "bij", "procent", "hekje", "dollar", "pond", "graden" }, .common = "de het een en is ik niet van mijn wij we je dat goede op met voor zijn" },
    .{ .code = "ar", .name = "Arabic", .id = 5022, .short = &.{}, .signs = .{ "و", "على", "في المئة", "رقم", "دولار", "جنيه", "درجة" } },
    .{ .code = "hu", .name = "Hungarian", .id = 5753, .short = &.{ .{ "dr", "doktor" }, .{ "b", "bácsi" }, .{ "nőv", "nővér" } }, .signs = .{ "és", "kukac", "százalék", "kettőskereszt", "dollár", "font", "fok" }, .common = "a az és egy nem van hogy én jó ez te mi vagyok napot" },
    .{ .code = "hi", .name = "Hindi", .id = 6680, .short = &.{}, .signs = null },
    // Only in Latin letters: pinyin with the number of the tone behind each
    // syllable, romaji, and Hangul as it is usually written over.
    .{ .code = "zh", .name = "Chinese", .id = 5023, .spelled = true },
    .{ .code = "ja", .name = "Japanese", .id = 5412, .spelled = true },
    .{ .code = "ko", .name = "Korean", .id = 6152, .spelled = true },
};
const signs = [_][]const u8{ "&", "@", "%", "#", "$", "£", "°" };

/// The language of a word for it; "auto" looks at the letters, and among Latin
/// ones at the common words. Nothing to go by is English.
pub fn language(code: []const u8, text: []const u8) ?*const Language {
    if (!std.mem.eql(u8, code, "auto")) return named(code);
    var at: usize = 0;
    while (at < text.len) return named(switch (unicode.decode(text, &at)) {
        0x400...0x4ff => "ru",
        0x600...0x6ff => "ar",
        0x900...0x97f => "hi",
        else => continue,
    });
    // English stands first and keeps what is even.
    var best: *const Language = &languages[0];
    var most: usize = 0;
    for (&languages) |*l| {
        const n = commonIn(l, text);
        if (n > most) {
            most = n;
            best = l;
        }
    }
    return best;
}
fn named(code: []const u8) ?*const Language {
    return for (&languages) |*l| {
        if (std.mem.eql(u8, l.code, code)) break l;
    } else null;
}
/// How many words of a text are common ones of a language.
fn commonIn(l: *const Language, text: []const u8) usize {
    var n: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        const from = at;
        while (at < text.len and isWordAt(text, at)) _ = unicode.decode(text, &at);
        if (at == from) {
            _ = unicode.decode(text, &at);
            continue;
        }
        var room: [64]u8 = undefined;
        if (at - from > room.len / 2) continue;
        const word = room[0 .. unicode.mapCase(text[from..at], .lower, &room) orelse continue];
        var list = std.mem.tokenizeScalar(u8, l.common, ' ');
        while (list.next()) |c| n += @intFromBool(std.mem.eql(u8, c, word));
    }
    return n;
}

pub const Trouble = enum {
    none,
    /// More pieces than the model looks at.
    long,
    /// Numbers in figures, which are read out only in English.
    figures,
    /// Letters of a language that has to be written in Latin ones.
    letters,
};

// ── The words as they are spoken ────────────────────────────────────────────

const Text = struct {
    out: []u8,
    n: usize = 0,

    fn put(t: *Text, s: []const u8) void {
        const some: usize = @min(s.len, t.out.len - t.n);
        @memcpy(t.out[t.n..][0..some], s[0..some]);
        t.n += some;
    }
    fn all(t: *const Text) []const u8 {
        return t.out[0..t.n];
    }
};

const units = [_][]const u8{ "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen" };
const tens = [_][]const u8{ "", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety" };
const scales = [_]struct { u64, []const u8 }{ .{ 1_000_000_000_000, " trillion" }, .{ 1_000_000_000, " billion" }, .{ 1_000_000, " million" }, .{ 1000, " thousand" } };

/// As num2words writes it.
fn cardinal(t: *Text, n: u64) void {
    if (n < 20) return t.put(units[@intCast(n)]);
    if (n < 100) {
        t.put(tens[@intCast(n / 10)]);
        if (n % 10 == 0) return;
        t.put("-");
        return cardinal(t, n % 10);
    }
    if (n < 1000) {
        cardinal(t, n / 100);
        t.put(" hundred");
        if (n % 100 == 0) return;
        t.put(" and ");
        return cardinal(t, n % 100);
    }
    for (scales) |s| if (n >= s[0]) {
        cardinal(t, n / s[0]);
        t.put(s[1]);
        const rest = n % s[0];
        if (rest == 0) return;
        t.put(if (rest < 100) " and " else ", ");
        return cardinal(t, rest);
    };
}
fn ordinal(t: *Text, n: u64) void {
    cardinal(t, n);
    const last = t.all();
    for ([_][2][]const u8{ .{ "one", "first" }, .{ "two", "second" }, .{ "three", "third" }, .{ "five", "fifth" }, .{ "eight", "eighth" }, .{ "nine", "ninth" }, .{ "twelve", "twelfth" }, .{ "ty", "tieth" } }) |p| {
        if (!std.mem.endsWith(u8, last, p[0])) continue;
        t.n -= p[0].len;
        return t.put(p[1]);
    }
    t.put("th");
}

const Money = struct { sign: []const u8, one: []const u8, many: []const u8, small: []const u8, smalls: []const u8 };
const moneys = [_]Money{
    .{ .sign = "$", .one = "dollar", .many = "dollars", .small = "cent", .smalls = "cents" },
    .{ .sign = "£", .one = "pound", .many = "pounds", .small = "penny", .smalls = "pence" },
    .{ .sign = "€", .one = "euro", .many = "euro", .small = "cent", .smalls = "cents" },
};
fn money(s: []const u8) ?*const Money {
    return for (&moneys) |*m| {
        if (std.mem.startsWith(u8, s, m.sign)) break m;
    } else null;
}

/// Figures of an English text in words: numbers with commas and a point,
/// sums of money, first and second.
fn counted(in: []const u8, t: *Text) void {
    var i: usize = 0;
    while (i < in.len) {
        var paid = money(in[i..]);
        const from = i + (if (paid) |m| m.sign.len else 0);
        if (from >= in.len or !std.ascii.isDigit(in[from])) {
            t.put(in[i..][0..1]);
            i += 1;
            continue;
        }
        var end = from;
        var whole: u64 = 0;
        var figures: usize = 0;
        while (end < in.len) {
            if (std.ascii.isDigit(in[end])) {
                whole = whole *| 10 +| (in[end] - '0');
                figures += 1;
                end += 1;
            } else if (in[end] == ',' and end + 3 < in.len and std.ascii.isDigit(in[end + 1]) and std.ascii.isDigit(in[end + 2]) and std.ascii.isDigit(in[end + 3]) and (end + 4 == in.len or !std.ascii.isDigit(in[end + 4]))) {
                end += 1;
            } else break;
        }
        var part: []const u8 = "";
        if (end + 1 < in.len and in[end] == '.' and std.ascii.isDigit(in[end + 1])) {
            const first = end + 1;
            end = first;
            while (end < in.len and std.ascii.isDigit(in[end])) end += 1;
            part = std.mem.trimEnd(u8, in[first..end], "0");
        }
        if (paid == null) {
            paid = money(in[end..]);
            if (paid) |m| end += m.sign.len;
        }
        if (whole > 999_999_999_999_999) {
            // A long row of figures: one after the other.
            for (in[from..end]) |c| if (std.ascii.isDigit(c)) {
                t.put(units[c - '0']);
                t.put(" ");
            };
        } else if (paid) |m| {
            cardinal(t, whole);
            t.put(" ");
            t.put(if (whole == 1) m.one else m.many);
            if (part.len != 0) {
                const small: u64 = (part[0] - '0') * @as(u64, 10) + (if (part.len > 1) part[1] - '0' else 0);
                t.put(", ");
                cardinal(t, small);
                t.put(" ");
                t.put(if (small == 1) m.small else m.smalls);
            }
        } else if (part.len != 0) {
            cardinal(t, whole);
            t.put(" point");
            for (part) |c| {
                t.put(" ");
                t.put(units[c - '0']);
            }
        } else for ([_][]const u8{ "st", "nd", "rd", "th" }) |e| {
            if (std.mem.startsWith(u8, in[end..], e) and !isWordAt(in, end + 2)) {
                ordinal(t, whole);
                end += 2;
                break;
            }
        } else cardinal(t, whole);
        i = end;
    }
}

fn isWord(cp: u21) bool {
    return switch (unicode.generalCategory(cp)) {
        .Lu, .Ll, .Lt, .Lm, .Lo, .Mn, .Mc, .Me, .Nd, .Nl, .Pc => true,
        else => false,
    };
}
fn isWordAt(s: []const u8, at: usize) bool {
    if (at >= s.len) return false;
    var i = at;
    return isWord(unicode.decode(s, &i));
}

/// Small letters, whole words for short ones and for signs, single blanks.
fn spoken(l: *const Language, in: []const u8, room: *[2][max_text]u8, trouble: *Trouble) []const u8 {
    var a: Text = .{ .out = &room[0] };
    var b: Text = .{ .out = &room[1] };
    var at: usize = 0;
    var letters: [4]u8 = undefined;
    while (at < in.len) {
        const cp = unicode.decode(in, &at);
        if (cp == '"') continue;
        if (l.spelled) switch (cp) {
            0x1100...0x11ff, 0x3040...0x30ff, 0x3400...0x9fff, 0xac00...0xd7a3, 0x20000...0x3ffff => {
                trouble.* = .letters;
                return "";
            },
            else => {},
        };
        // Turkish: these are not what the general rule makes of them.
        if (cp == 0x130 and std.mem.eql(u8, l.code, "tr")) {
            a.put("i");
            continue;
        }
        a.put(letters[0..unicode.encode(cp, &letters)]);
    }
    const n = unicode.mapCase(a.all(), .lower, &room[1]) orelse 0;
    b.n = n;
    a.n = 0;
    if (std.mem.eql(u8, l.code, "en")) {
        counted(b.all(), &a);
        std.mem.swap(Text, &a, &b);
        a.n = 0;
    } else if (!l.spelled) {
        for (b.all()) |c| if (std.ascii.isDigit(c)) {
            trouble.* = .figures;
            return "";
        };
    }
    // Short words.
    const text = b.all();
    var i: usize = 0;
    var inside = false;
    outer: while (i < text.len) {
        if (!inside) for (l.short) |p| {
            const rest = text[i..];
            if (!std.mem.startsWith(u8, rest, p[0])) continue;
            // The Russian ones have no point behind them.
            const pointed = !std.mem.eql(u8, l.code, "ru");
            if (if (pointed) !std.mem.startsWith(u8, rest[p[0].len..], ".") else isWordAt(rest, p[0].len)) continue;
            a.put(p[1]);
            i += p[0].len + @intFromBool(pointed);
            continue :outer;
        };
        const from = i;
        inside = isWord(unicode.decode(text, &i));
        a.put(text[from..i]);
    }
    std.mem.swap(Text, &a, &b);
    a.n = 0;
    // Signs, and one blank for many.
    const words = b.all();
    i = 0;
    var gap = false;
    while (i < words.len) {
        var piece: []const u8 = "";
        var apart = false;
        if (l.signs) |own| for (signs, own) |s, name| if (std.mem.startsWith(u8, words[i..], s)) {
            piece = name;
            apart = true;
            i += s.len;
            break;
        };
        if (!apart) {
            const from = i;
            const cp = unicode.decode(words, &i);
            if (unicode.isWhiteSpace(cp)) {
                gap = true;
                continue;
            }
            piece = words[from..i];
        }
        if ((gap or apart) and a.n != 0) a.put(" ");
        a.put(piece);
        gap = apart;
    }
    return a.all();
}
const max_text = 4096;

// ── Pieces ──────────────────────────────────────────────────────────────────

pub const Pieces = struct {
    names: [piece_count][]const u8 = undefined,
    /// Numbers of the pieces by their name, plus one.
    places: [1 << 14]u16 = undefined,
    joins: [1 << 15]Join = undefined,
    room: [2][max_text]u8 = undefined,

    const Join = struct { left: u16 = none, right: u16 = 0, made: u16 = 0, rank: u16 = 0 };
    const none = 0xffff;

    pub fn open(self: *Pieces) void {
        @memset(&self.places, 0);
        @memset(&self.joins, .{});
        const file = @embedFile("speech_words.txt");
        var lines = std.mem.splitScalar(u8, file, '\n');
        for (&self.names, 1..) |*name, i| {
            name.* = lines.next().?;
            var at = hashed(name.*) % self.places.len;
            while (self.places[at] != 0) at = (at + 1) % self.places.len;
            self.places[at] = @intCast(i);
        }
        std.debug.assert(lines.next().?.len == 0);
        for (0..join_count) |rank| {
            const both = lines.next().?;
            const gap = std.mem.indexOfScalar(u8, both, ' ').?;
            var whole: [64]u8 = undefined;
            const long = both.len - 1;
            @memcpy(whole[0..gap], both[0..gap]);
            @memcpy(whole[gap..long], both[gap + 1 ..]);
            const j: Join = .{ .left = self.find(both[0..gap]).?, .right = self.find(both[gap + 1 ..]).?, .made = self.find(whole[0..long]).?, .rank = @intCast(rank) };
            var at = paired(j.left, j.right) % self.joins.len;
            // (some pairs are listed more than once: the last one counts, as in the makers' reader)
            while (self.joins[at].left != none and !(self.joins[at].left == j.left and self.joins[at].right == j.right)) at = (at + 1) % self.joins.len;
            self.joins[at] = j;
        }
    }
    fn hashed(name: []const u8) usize {
        return @truncate(std.hash.Wyhash.hash(0, name));
    }
    fn paired(left: u16, right: u16) usize {
        return ((@as(usize, left) * 40503 + right) *% 2654435761) >> 7;
    }
    fn find(self: *const Pieces, name: []const u8) ?u16 {
        var at = hashed(name) % self.places.len;
        while (self.places[at] != 0) : (at = (at + 1) % self.places.len) {
            if (std.mem.eql(u8, self.names[self.places[at] - 1], name)) return self.places[at] - 1;
        }
        return null;
    }
    fn joined(self: *const Pieces, left: u16, right: u16) ?Join {
        var at = paired(left, right) % self.joins.len;
        while (self.joins[at].left != none) : (at = (at + 1) % self.joins.len) {
            const j = self.joins[at];
            if (j.left == left and j.right == right) return j;
        }
        return null;
    }

    pub const Got = struct { ids: []const u32, trouble: Trouble = .none };

    /// The spoken words as numbers; without words, those of a silent clip.
    pub fn encode(self: *Pieces, l: *const Language, text: []const u8, out: *[max_pieces]u32) Got {
        const clean = std.mem.trim(u8, text, " \t\r\n");
        if (clean.len == 0) {
            @memset(out[0..silent], 0);
            return .{ .ids = out[0..silent] };
        }
        var trouble: Trouble = .none;
        if (clean.len > max_text / 4) return .{ .ids = &.{}, .trouble = .long };
        const words = spoken(l, clean, &self.room, &trouble);
        if (trouble != .none) return .{ .ids = &.{}, .trouble = trouble };
        out[0] = start;
        out[1] = l.id;
        var n: usize = 2;
        var at: usize = 0;
        while (at < words.len) {
            if (words[at] == ' ') {
                if (n == max_pieces) return .{ .ids = &.{}, .trouble = .long };
                out[n] = blank;
                n += 1;
                at += 1;
                continue;
            }
            // Letters and figures, or signs: as far as they go.
            const from = at;
            const kind = isWord(unicode.decode(words, &at));
            while (at < words.len and words[at] != ' ' and isWordAt(words, at) == kind) _ = unicode.decode(words, &at);
            n = self.cut(words[from..at], out, n) orelse return .{ .ids = &.{}, .trouble = .long };
        }
        if (n == max_pieces) return .{ .ids = &.{}, .trouble = .long };
        out[n] = stop;
        return .{ .ids = out[0 .. n + 1] };
    }
    /// One word: its letters, then always the pair that comes first in the
    /// list, and of two alike the left one.
    fn cut(self: *const Pieces, word: []const u8, out: *[max_pieces]u32, first: usize) ?usize {
        var list: [512]u16 = undefined;
        var n: usize = 0;
        var at: usize = 0;
        while (at < word.len) {
            const from = at;
            _ = unicode.decode(word, &at);
            if (n == list.len) return null;
            list[n] = self.find(word[from..at]) orelse unknown;
            n += 1;
        }
        while (true) {
            var best: ?Join = null;
            var where: usize = 0;
            for (0..n -| 1) |i| if (self.joined(list[i], list[i + 1])) |j| {
                if (best == null or j.rank < best.?.rank) {
                    best = j;
                    where = i;
                }
            };
            const j = best orelse break;
            list[where] = j.made;
            std.mem.copyForwards(u16, list[where + 1 .. n - 1], list[where + 2 .. n]);
            n -= 1;
        }
        if (n > max_pieces - first) return null;
        for (list[0..n], out[first..][0..n]) |id, *o| o.* = id;
        return first + n;
    }
};

// ── The net that reads them ─────────────────────────────────────────────────

const width = 1024;
const heads = 16;
const lanes = width / heads;
const hidden = 4096;
const layer_count = 6;
const epsilon = 1e-5;

const Layer = struct {
    q: Dense,
    k: Dense,
    v: Dense,
    out: Dense,
    place: Dense,
    up: Dense,
    down: Dense,
    near: [2][width]f32,
    norm: Row,
    forward_norm: Row,
};
/// A scale and a shift.
const Row = struct {
    scale: [width]f32,
    shift: [width]f32,

    fn open(file: *const files.Gguf, comptime name: []const u8, args: anytype) files.Error!Row {
        var self: Row = undefined;
        var full: weights.Name = .{};
        (try file.tensor(try full.of(name ++ ".weight", args), &.{width})).read(0, &self.scale);
        (try file.tensor(try full.of(name ++ ".bias", args), &.{width})).read(0, &self.shift);
        return self;
    }
    fn apply(self: *const Row, m: Map) void {
        here.evened(m, epsilon);
        for (0..m.h * m.w) |i| for (m.x[i * m.c ..][0..m.c], self.scale, self.shift) |*v, s, b| {
            v.* = v.* * s + b;
        };
    }
};

pub const Reader = struct {
    table: weights.Tensor = .{},
    rows: usize = 0,
    in: Dense = .{},
    in_norm: Row = undefined,
    layers: [layer_count]Layer = undefined,
    last_norm: Row = undefined,
    last: Dense = .{},

    /// The names are those convert.sig gives.
    pub fn open(self: *Reader, file: *const files.Gguf, outputs: usize) files.Error!void {
        const table = try file.shape("sound.words.weight");
        self.rows = @intCast(table[0]);
        if (self.rows < piece_count) return weights.wrong("there are {d} rows for {d} pieces of words", .{ self.rows, piece_count });
        self.table = try file.tensor("sound.words.weight", &.{ self.rows, width });
        self.in = try .open(file, "sound.speech.in", width, width, true);
        self.in_norm = try .open(file, "sound.speech.in_norm", .{});
        for (&self.layers, 0..) |*l, i| {
            var name: weights.Name = .{};
            l.* = .{
                .q = try .open(file, try name.of("sound.speech.{d}.q", .{i}), width, width, true),
                .k = try .open(file, try name.of("sound.speech.{d}.k", .{i}), width, width, true),
                .v = try .open(file, try name.of("sound.speech.{d}.v", .{i}), width, width, true),
                .out = try .open(file, try name.of("sound.speech.{d}.o", .{i}), width, width, true),
                .place = try .open(file, try name.of("sound.speech.{d}.place", .{i}), width, width, false),
                .up = try .open(file, try name.of("sound.speech.{d}.up", .{i}), hidden, width, true),
                .down = try .open(file, try name.of("sound.speech.{d}.down", .{i}), width, hidden, true),
                .near = undefined,
                .norm = try .open(file, "sound.speech.{d}.norm", .{i}),
                .forward_norm = try .open(file, "sound.speech.{d}.forward_norm", .{i}),
            };
            (try file.tensor(try name.of("sound.speech.{d}.near_u.weight", .{i}), &.{ heads, lanes })).read(0, &l.near[0]);
            (try file.tensor(try name.of("sound.speech.{d}.near_v.weight", .{i}), &.{ heads, lanes })).read(0, &l.near[1]);
        }
        self.last_norm = try .open(file, "sound.speech.last_norm", .{});
        self.last = try .open(file, "sound.speech.last", outputs, width, true);
    }

    /// out[pieces][outputs]
    pub fn read(self: *const Reader, w: *Worker, ids: []const u32, out: Map) Error!void {
        const mark = w.used;
        defer w.used = mark;
        const n = ids.len;
        const raw = try w.map(1, n, width);
        for (ids, 0..) |id, i| {
            if (id >= self.rows) return weights.wrong("piece {d} has no row", .{id});
            here.unfold(&self.table, id * width, raw.at(0, i));
        }
        const x = try w.map(1, n, width);
        try self.in.apply(w, raw, x);
        self.in_norm.apply(x);
        for (x.x) |*v| v.* *= @sqrt(@as(f32, width));
        const far = try w.map(1, 2 * n - 1, width);
        distances(far, n);
        const y = try w.map(1, n, width);
        for (&self.layers) |*l| {
            @memcpy(raw.x, x.x);
            l.norm.apply(raw);
            try look(w, l, raw, far, y);
            plain.add(x.x, y.x, 1);
            @memcpy(raw.x, x.x);
            l.forward_norm.apply(raw);
            const inside = w.used;
            defer w.used = inside;
            const wide = try w.map(1, n, hidden);
            try l.up.apply(w, raw, wide);
            try w.bend(wide.x, .silu);
            try l.down.apply(w, wide, y);
            plain.add(x.x, y.x, 1);
        }
        self.last_norm.apply(x);
        w.show("speech", x);
        try self.last.apply(w, x, out);
    }

    /// Row j stands for the distance n - 1 - j, from what asks back to what
    /// is asked.
    fn distances(out: Map, n: usize) void {
        for (0..out.w) |j| {
            const row = out.at(0, j);
            const away = @as(f64, @floatFromInt(n - 1)) - @as(f64, @floatFromInt(j));
            for (0..width / 2) |k| {
                const angle = away * @exp(@as(f64, @floatFromInt(2 * k)) * -(@log(10000.0) / @as(f64, width)));
                row[2 * k] = @floatCast(@sin(angle));
                row[2 * k + 1] = @floatCast(@cos(angle));
            }
        }
    }

    /// Everything looks at everything; how far apart two are counts, too.
    fn look(w: *Worker, l: *const Layer, x: Map, far: Map, out: Map) Error!void {
        const mark = w.used;
        defer w.used = mark;
        const n = x.w;
        const q = try w.map(1, n, width);
        const k = try w.map(1, n, width);
        const v = try w.map(1, n, width);
        const p = try w.map(1, far.w, width);
        const y = try w.map(1, n, width);
        try l.q.apply(w, x, q);
        try l.k.apply(w, x, k);
        try l.v.apply(w, x, v);
        try l.place.apply(w, far, p);
        const Job = struct {
            l: *const Layer,
            q: Map,
            k: Map,
            v: Map,
            p: Map,
            y: Map,
            pub fn run(j: *const @This(), part: usize, scores: []f32) void {
                const h = (part % heads) * lanes;
                const i = part / heads;
                const all = j.q.w;
                const asked = j.q.at(0, i)[h..][0..lanes];
                const u = j.l.near[0][h..][0..lanes];
                const t = j.l.near[1][h..][0..lanes];
                for (scores[0..all], 0..) |*s, other| {
                    const apart = j.p.at(0, all - 1 + other - i)[h..][0..lanes];
                    var sum: f32 = 0;
                    for (asked, j.k.at(0, other)[h..][0..lanes], apart, u, t) |a, b, c, d, e| sum += (a + d) * b + (a + e) * c;
                    s.* = sum / @sqrt(@as(f32, lanes));
                }
                plain.softmax(scores[0..all]);
                const to = j.y.at(0, i)[h..][0..lanes];
                @memset(to, 0);
                for (scores[0..all], 0..) |s, other| plain.add(to, j.v.at(0, other)[h..][0..lanes], s);
            }
        };
        const job: Job = .{ .l = l, .q = q, .k = k, .v = v, .p = p, .y = y };
        try w.share(n * heads, n, &job);
        try l.out.apply(w, y, out);
    }
};

const testing = std.testing;
const Bench = struct {
    var pieces: Pieces = .{};
    var ids: [max_pieces]u32 = undefined;
    fn of(code: []const u8, text: []const u8) Pieces.Got {
        return pieces.encode(language(code, text).?, text, &ids);
    }
};

test "pieces as the reference cuts them" {
    Bench.pieces.open();
    // Worked out with vocab.json in Python.
    try testing.expectEqualSlices(u32, &.{ 261, 259, 74, 2, 2012, 18, 2, 80, 2, 102, 29, 2468, 2, 199, 2, 42, 2, 1095, 45, 2864, 2, 59, 18, 2, 198, 88, 2 }, Bench.of("auto", "You make me happy when the clouds are gray").ids);
    try testing.expectEqualSlices(u32, &.{ 261, 259, 805, 4, 33, 2, 63, 161, 3, 3, 2 }, Bench.of("en", " Don't  \"stop\"!!\n").ids);
    try testing.expectEqualSlices(u32, &.{ 261, 259, 232, 50, 210, 2, 134, 84, 59, 32, 2 }, Bench.of("en", "$20").ids);
    try testing.expectEqualSlices(u32, &.{ 261, 260, 374, 2, 321, 2, 15, 495, 18, 2 }, Bench.of("de", "Über die Brücke").ids);
    const none = Bench.of("en", "  ");
    try testing.expectEqual(silent, none.ids.len);
    try testing.expectEqual(0, none.ids[31]);
}

test "what can not be read" {
    Bench.pieces.open();
    try testing.expectEqual(.figures, Bench.of("de", "Es gab 50 Soldaten").trouble);
    try testing.expectEqual(.letters, Bench.of("zh", "你好").trouble);
    try testing.expectEqual(.none, Bench.of("zh", "ni3hao3").trouble);
    try testing.expectEqual(.long, Bench.of("en", "a b " ** 60).trouble);
    try testing.expectEqual(null, language("xx", ""));
    try testing.expectEqualStrings("ru", language("auto", "да").?.code);
}

test "the language of a sentence" {
    for ([_][2][]const u8{
        .{ "en", "Good evening, my friends. It is so good to see you." },
        .{ "en", "Hello" },
        .{ "en", "" },
        .{ "de", "Guten Abend, meine Freunde. Es ist schön, euch zu sehen." },
        .{ "fr", "Bonjour mes amis, je suis content de vous voir." },
        .{ "es", "Buenos días, amigos, hoy es un día muy bonito." },
        .{ "it", "Ciao a tutti, questo è il mio gatto e non mangia." },
        .{ "pt", "Bom dia, eu não sei o que você quer." },
        .{ "pl", "Dzień dobry, jestem tutaj i nie wiem co to jest." },
        .{ "tr", "Merhaba, bu benim evim ve çok güzel." },
        .{ "cs", "Dobrý den, já jsem Petr a to je můj dům." },
        .{ "nl", "Goede avond, ik ben blij dat het niet regent." },
        .{ "hu", "Jó napot, én vagyok az orvos és ez a házam." },
        .{ "ru", "Добрый вечер" },
    }) |c| try testing.expectEqualStrings(c[0], language("auto", c[1]).?.code);
}

test "figures, short words and signs" {
    var room: [2][max_text]u8 = undefined;
    for ([_][3][]const u8{
        .{ "en", "In 12.5 seconds.", "in twelve point five seconds." },
        .{ "en", "This is a 1st test", "this is a first test" },
        .{ "en", "That will be 20.15€ sir.", "that will be twenty euro, fifteen cents sir." },
        .{ "en", "That's 100,000.5.", "that's one hundred thousand point five." },
        .{ "en", "1,234 and 32nd", "one thousand, two hundred and thirty-four and thirty-second" },
        .{ "en", "Hello Mr. Smith & Dr.  Jones", "hello mister smith and doctor jones" },
        .{ "de", "Fr. Meier, 100%"[0..10], "frau meier," },
        .{ "es", "La Dra. Martinez @ casa", "la doctora martinez arroba casa" },
        .{ "ru", "Г-н Иванов", "господин иванов" },
    }) |c| {
        var trouble: Trouble = .none;
        try testing.expectEqualStrings(c[2], spoken(language(c[0], c[1]).?, c[1], &room, &trouble));
        try testing.expectEqual(.none, trouble);
    }
}

test "the row for no distance stands in the middle" {
    const S = struct {
        var x: [5 * width]f32 = undefined;
    };
    const m: Map = .{ .h = 1, .w = 5, .c = width, .x = &S.x };
    Reader.distances(m, 3);
    try testing.expectEqual(0, m.at(0, 2)[0]);
    try testing.expectEqual(1, m.at(0, 2)[1]);
    // One back: sin 1; one ahead: -sin 1.
    try testing.expectApproxEqAbs(@sin(@as(f32, 1)), m.at(0, 1)[0], 1e-6);
    try testing.expectApproxEqAbs(-@sin(@as(f32, 1)), m.at(0, 3)[0], 1e-6);
}
