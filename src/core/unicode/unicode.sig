//! Unicode text algorithms over the Unicode 16.0.0 Character Database, with
//! no allocation: UTF-8 decoding, character (extended grapheme cluster)
//! boundaries per UAX #29, NFC and NFD per UAX #15 and canonical comparison,
//! full case mapping, General_Category and White_Space.
//!
//! The tables are generated: normalization_tables.sig by
//! tools/gen_unicode_normalization.py (shared with sql/functions_unicode.sig)
//! and text_tables.sig by tools/gen_unicode_text.py. Hangul syllables are
//! composed and decomposed algorithmically.
//!
//! Not done: the compatibility forms (NFKC, NFKD) here (the SQL layer has
//! them); case mappings that depend on language or context (Turkish dotless
//! i, final sigma), which SpecialCasing lists as conditional; word, line and
//! sentence boundaries. A run of more than `segment_capacity` scalars with no
//! stable code point between them (Stream-Safe text has at most 31) is
//! normalized in pieces of that size, so its marks are ordered within each
//! piece only.
const std = @import("std");
const nt = @import("normalization_tables.sig");
const tt = @import("text_tables.sig");

pub const version = "16.0.0";

comptime {
    if (!std.mem.eql(u8, nt.version, version) or !std.mem.eql(u8, tt.version, version))
        @compileError("the Unicode tables are of different versions");
}

// ── UTF-8 ───────────────────────────────────────────────────────────────────

pub const replacement: u21 = 0xFFFD;

/// The scalar at `at.*`, advancing past it. A byte that does not begin a
/// well-formed sequence decodes as U+FFFD and is skipped alone.
pub fn decode(text: []const u8, at: *usize) u21 {
    const i = at.*;
    const b0 = text[i];
    if (b0 < 0x80) {
        at.* = i + 1;
        return b0;
    }
    const n: usize = if (b0 >= 0xC2 and b0 <= 0xDF) 2 else if (b0 >= 0xE0 and b0 <= 0xEF) 3 else if (b0 >= 0xF0 and b0 <= 0xF4) 4 else 0;
    if (n == 0 or i + n > text.len) {
        at.* = i + 1;
        return replacement;
    }
    var cp: u21 = switch (n) {
        2 => b0 & 0x1F,
        3 => b0 & 0x0F,
        else => b0 & 0x07,
    };
    for (1..n) |k| {
        const c = text[i + k];
        if (c & 0xC0 != 0x80) {
            at.* = i + 1;
            return replacement;
        }
        cp = (cp << 6) | (c & 0x3F);
    }
    if ((n == 3 and (cp < 0x800 or (cp >= 0xD800 and cp <= 0xDFFF))) or (n == 4 and (cp < 0x10000 or cp > 0x10FFFF))) {
        at.* = i + 1;
        return replacement;
    }
    at.* = i + n;
    return cp;
}

/// `cp` as UTF-8 into `out`; its length.
pub fn encode(cp: u21, out: *[4]u8) usize {
    if (cp < 0x80) {
        out[0] = @intCast(cp);
        return 1;
    }
    if (cp < 0x800) {
        out[0] = @intCast(0xC0 | (cp >> 6));
        out[1] = @intCast(0x80 | (cp & 0x3F));
        return 2;
    }
    if (cp < 0x10000) {
        out[0] = @intCast(0xE0 | (cp >> 12));
        out[1] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        out[2] = @intCast(0x80 | (cp & 0x3F));
        return 3;
    }
    out[0] = @intCast(0xF0 | (cp >> 18));
    out[1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
    out[2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
    out[3] = @intCast(0x80 | (cp & 0x3F));
    return 4;
}

pub fn isAscii(text: []const u8) bool {
    for (text) |c| if (c >= 0x80) return false;
    return true;
}

// ── Properties ──────────────────────────────────────────────────────────────

pub const GeneralCategory = enum(u5) {
    Lu, Ll, Lt, Lm, Lo, Mn, Mc, Me, Nd, Nl, No, Pc, Pd, Ps, Pe, Pi, Pf, Po,
    Sm, Sc, Sk, So, Zs, Zl, Zp, Cc, Cf, Cs, Co, Cn,
};
pub const GraphemeBreak = enum(u4) {
    other, cr, lf, control, extend, zwj, regional_indicator, prepend,
    spacing_mark, l, v, t, lv, lvt,
};
pub const ConjunctBreak = enum(u2) { none, linker, consonant, extend };

pub const Properties = struct {
    general: GeneralCategory,
    grapheme: GraphemeBreak,
    pictographic: bool,
    conjunct: ConjunctBreak,
};

/// The properties of a scalar (past U+10FFFF: those of U+10FFFF).
pub fn properties(cp: u21) Properties {
    var low: usize = 0;
    var high: usize = tt.properties.len;
    while (high - low > 1) {
        const middle = low + (high - low) / 2;
        if (tt.properties[middle] >> 32 <= cp) low = middle else high = middle;
    }
    const v = tt.properties[low];
    return .{
        .general = @enumFromInt(@as(u5, @truncate(v))),
        .grapheme = @enumFromInt(@as(u4, @truncate(v >> 5))),
        .pictographic = (v >> 9) & 1 != 0,
        .conjunct = @enumFromInt(@as(u2, @truncate(v >> 10))),
    };
}

pub fn generalCategory(cp: u21) GeneralCategory {
    return properties(cp).general;
}

pub fn isWhiteSpace(cp: u21) bool {
    for (tt.white_space) |w| if (w == cp) return true;
    return false;
}

// ── Characters (UAX #29 extended grapheme clusters) ─────────────────────────

/// The end of the character that starts at `start` (a boundary).
pub fn nextBoundary(text: []const u8, start: usize) usize {
    if (start >= text.len) return text.len;
    if (text[start] < 0x80 and (start + 1 == text.len or text[start + 1] < 0x80))
        return if (text[start] == '\r' and start + 1 < text.len and text[start + 1] == '\n') start + 2 else start + 1;
    var i = start;
    var prev = properties(decode(text, &i));
    var state = Cluster.begin(prev);
    while (i < text.len) {
        var j = i;
        const cur = properties(decode(text, &j));
        if (state.breaksBefore(prev, cur)) break;
        state.advance(cur);
        prev = cur;
        i = j;
    }
    return i;
}

/// The number of characters in `text`.
pub fn characterCount(text: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (n += 1) i = nextBoundary(text, i);
    return n;
}

/// What the rules that look back further than one scalar need.
const Cluster = struct {
    /// Regional indicators in a row, ending at the previous scalar.
    regional: usize,
    /// The text so far ends with Extended_Pictographic Extend* (GB11).
    pictographic: bool,
    /// ... with Extended_Pictographic Extend* ZWJ.
    pictographic_zwj: bool,
    /// GB9c: none, a consonant then Extend/Linker*, or that with a Linker.
    conjunct: enum { none, consonant, linked },

    fn begin(p: Properties) Cluster {
        return .{
            .regional = @intFromBool(p.grapheme == .regional_indicator),
            .pictographic = p.pictographic,
            .pictographic_zwj = false,
            .conjunct = if (p.conjunct == .consonant) .consonant else .none,
        };
    }

    fn breaksBefore(self: Cluster, prev: Properties, cur: Properties) bool {
        const a = prev.grapheme;
        const b = cur.grapheme;
        if (a == .cr and b == .lf) return false; // GB3
        if (a == .control or a == .cr or a == .lf) return true; // GB4
        if (b == .control or b == .cr or b == .lf) return true; // GB5
        if (a == .l and (b == .l or b == .v or b == .lv or b == .lvt)) return false; // GB6
        if ((a == .lv or a == .v) and (b == .v or b == .t)) return false; // GB7
        if ((a == .lvt or a == .t) and b == .t) return false; // GB8
        if (b == .extend or b == .zwj) return false; // GB9
        if (b == .spacing_mark) return false; // GB9a
        if (a == .prepend) return false; // GB9b
        if (self.conjunct == .linked and cur.conjunct == .consonant) return false; // GB9c
        if (self.pictographic_zwj and cur.pictographic) return false; // GB11
        if (a == .regional_indicator and b == .regional_indicator and self.regional % 2 == 1) return false; // GB12, GB13
        return true; // GB999
    }

    fn advance(self: *Cluster, cur: Properties) void {
        self.pictographic_zwj = cur.grapheme == .zwj and self.pictographic;
        self.pictographic = cur.pictographic or (cur.grapheme == .extend and self.pictographic);
        self.regional = if (cur.grapheme == .regional_indicator) self.regional + 1 else 0;
        self.conjunct = switch (cur.conjunct) {
            .consonant => .consonant,
            .linker => if (self.conjunct != .none) .linked else .none,
            .extend => self.conjunct,
            .none => .none,
        };
    }
};

// ── Normalization (UAX #15) ─────────────────────────────────────────────────

const s_base: u21 = 0xAC00;
const l_base: u21 = 0x1100;
const v_base: u21 = 0x1161;
const t_base: u21 = 0x11A7;
const l_count: u21 = 19;
const v_count: u21 = 21;
const t_count: u21 = 28;
const n_count: u21 = v_count * t_count;
const s_count: u21 = l_count * n_count;

/// Canonical_Combining_Class.
pub fn combiningClass(cp: u21) u8 {
    var low: usize = 0;
    var high: usize = nt.combining.len;
    while (low < high) {
        const middle = (low + high) / 2;
        const entry = nt.combining[middle];
        const first: u21 = @intCast(entry >> 29);
        const last: u21 = @intCast((entry >> 8) & 0x1FFFFF);
        if (cp < first) {
            high = middle;
        } else if (cp > last) {
            low = middle + 1;
        } else return @intCast(entry & 0xFF);
    }
    return 0;
}

/// NFC_Quick_Check is Yes.
fn nfcQuickYes(cp: u21) bool {
    var low: usize = 0;
    var high: usize = tt.nfc_quick_check.len;
    while (low < high) {
        const middle = (low + high) / 2;
        const entry = tt.nfc_quick_check[middle];
        const first: u21 = @intCast(entry >> 29);
        const last: u21 = @intCast((entry >> 8) & 0x1FFFFF);
        if (cp < first) {
            high = middle;
        } else if (cp > last) {
            low = middle + 1;
        } else return false;
    }
    return true;
}

/// A stable code point: normalization never reaches back across one, so
/// text can be normalized a piece at a time, cut before each.
fn isStable(cp: u21) bool {
    return cp < 0x300 or (combiningClass(cp) == 0 and nfcQuickYes(cp));
}

/// The canonical decomposition mapping of `cp` (one level), if it has one.
fn canonicalMapping(cp: u21) ?[]const u21 {
    var low: usize = 0;
    var high: usize = nt.decompositions.len;
    while (low < high) {
        const middle = (low + high) / 2;
        const entry = nt.decompositions[middle];
        const key: u21 = @intCast(entry >> 22);
        if (cp < key) {
            high = middle;
        } else if (cp > key) {
            low = middle + 1;
        } else {
            if ((entry >> 21) & 1 == 1) return null;
            const start: usize = @intCast((entry >> 5) & 0xFFFF);
            const len: usize = @intCast(entry & 0x1F);
            return nt.mapping[start..][0..len];
        }
    }
    return null;
}

/// Appends the full canonical decomposition of `cp`; false when it does
/// not fit.
fn decomposeInto(cp: u21, buf: []u21, len: *usize) bool {
    if (cp >= s_base and cp < s_base + s_count) {
        const s = cp - s_base;
        const t = s % t_count;
        const need: usize = if (t == 0) 2 else 3;
        if (len.* + need > buf.len) return false;
        buf[len.*] = l_base + s / n_count;
        buf[len.* + 1] = v_base + (s % n_count) / t_count;
        if (t != 0) buf[len.* + 2] = t_base + t;
        len.* += need;
        return true;
    }
    if (canonicalMapping(cp)) |m| {
        for (m) |c| if (!decomposeInto(c, buf, len)) return false;
        return true;
    }
    if (len.* == buf.len) return false;
    buf[len.*] = cp;
    len.* += 1;
    return true;
}

/// The primary composite of a pair, if one exists.
fn composePair(first: u21, second: u21) ?u21 {
    if (first >= l_base and first < l_base + l_count and second >= v_base and second < v_base + v_count)
        return s_base + ((first - l_base) * v_count + (second - v_base)) * t_count;
    if (first >= s_base and first < s_base + s_count and (first - s_base) % t_count == 0 and second > t_base and second < t_base + t_count)
        return first + (second - t_base);
    const key = (@as(u64, first) << 21) | second;
    var low: usize = 0;
    var high: usize = nt.compositions.len;
    while (low < high) {
        const middle = (low + high) / 2;
        const entry = nt.compositions[middle];
        const pair = entry >> 21;
        if (key < pair) {
            high = middle;
        } else if (key > pair) {
            low = middle + 1;
        } else return @intCast(entry & 0x1FFFFF);
    }
    return null;
}

/// The canonical ordering algorithm: each run of non-starters sorted by
/// combining class, stably.
fn canonicalOrder(buf: []u21) void {
    var i: usize = 1;
    while (i < buf.len) : (i += 1) {
        const cc = combiningClass(buf[i]);
        if (cc == 0) continue;
        var j = i;
        while (j > 0) : (j -= 1) {
            const pc = combiningClass(buf[j - 1]);
            if (pc == 0 or pc <= cc) break;
            std.mem.swap(u21, &buf[j - 1], &buf[j]);
        }
    }
}

/// The canonical composition algorithm over decomposed, ordered scalars;
/// the composed length.
fn composeRun(buf: []u21) usize {
    if (buf.len == 0) return 0;
    var starter: usize = 0;
    var last_class: u16 = combiningClass(buf[0]);
    if (last_class != 0) last_class = 256; // no starter: nothing composes
    var out: usize = 1;
    for (buf[1..]) |c| {
        const cc = combiningClass(c);
        if (last_class < cc or last_class == 0) {
            if (composePair(buf[starter], c)) |composite| {
                buf[starter] = composite;
                continue;
            }
        }
        if (cc == 0) starter = out;
        last_class = cc;
        buf[out] = c;
        out += 1;
    }
    return out;
}

pub const Form = enum { nfc, nfd };

pub const segment_capacity = 64;

/// The scalars of `text` in a normalization form, a piece at a time.
pub const Normalizer = struct {
    text: []const u8,
    at: usize = 0,
    form: Form,
    buf: [segment_capacity]u21 = undefined,
    len: usize = 0,
    pos: usize = 0,

    pub fn init(text: []const u8, form: Form) Normalizer {
        return .{ .text = text, .form = form };
    }

    /// The next scalar, or null at the end.
    pub fn next(self: *Normalizer) ?u21 {
        if (self.pos == self.len and !self.fill()) return null;
        const c = self.buf[self.pos];
        self.pos += 1;
        return c;
    }

    /// The next scalar's UTF-8 into `out`; its length (0 at the end).
    pub fn nextBytes(self: *Normalizer, out: *[4]u8) usize {
        const c = self.next() orelse return 0;
        return encode(c, out);
    }

    fn fill(self: *Normalizer) bool {
        if (self.at >= self.text.len) return false;
        self.len = 0;
        self.pos = 0;
        var first = true;
        while (self.at < self.text.len) {
            var j = self.at;
            const cp = decode(self.text, &j);
            if (!first and isStable(cp)) break;
            const before = self.len;
            if (!decomposeInto(cp, &self.buf, &self.len)) {
                self.len = before;
                if (first) unreachable; // a decomposition is at most 4 scalars
                break;
            }
            self.at = j;
            first = false;
        }
        canonicalOrder(self.buf[0..self.len]);
        if (self.form == .nfc) self.len = composeRun(self.buf[0..self.len]);
        return true;
    }
};

/// Whether `text` is in NFC already (true without looking when ASCII).
pub fn isNfc(text: []const u8) bool {
    if (isAscii(text)) return true;
    var n = Normalizer.init(text, .nfc);
    var i: usize = 0;
    while (i < text.len) {
        const original = decode(text, &i);
        const normal = n.next() orelse return false;
        if (original != normal) return false;
    }
    return n.next() == null;
}

/// Two texts' order by the scalars of their NFC forms (equal when
/// canonically equivalent).
pub fn compareCanonical(a: []const u8, b: []const u8) std.math.Order {
    if (std.mem.eql(u8, a, b)) return .eq;
    if (isAscii(a) and isAscii(b)) return std.mem.order(u8, a, b);
    var x = Normalizer.init(a, .nfc);
    var y = Normalizer.init(b, .nfc);
    while (true) {
        const p = x.next();
        const q = y.next();
        if (p == null) return if (q == null) .eq else .lt;
        if (q == null) return .gt;
        if (p.? != q.?) return std.math.order(p.?, q.?);
    }
}

/// `text` in `form` into `out`; its length, or null when it does not fit.
pub fn normalize(text: []const u8, form: Form, out: []u8) ?usize {
    var n = Normalizer.init(text, form);
    var len: usize = 0;
    var bytes: [4]u8 = undefined;
    while (true) {
        const k = n.nextBytes(&bytes);
        if (k == 0) return len;
        if (k > out.len - len) return null;
        @memcpy(out[len..][0..k], bytes[0..k]);
        len += k;
    }
}

// ── Case mapping ────────────────────────────────────────────────────────────

pub const Case = enum { lower, upper, title };

pub const longest_case_mapping = tt.longest_case_mapping;

/// The full case mapping of `cp` (itself when it has none).
pub fn caseMapping(cp: u21, case: Case, out: *[longest_case_mapping]u21) []const u21 {
    const table: []const u64 = switch (case) {
        .lower => &tt.lower,
        .upper => &tt.upper,
        .title => &tt.title,
    };
    var low: usize = 0;
    var high: usize = table.len;
    while (low < high) {
        const middle = (low + high) / 2;
        const entry = table[middle];
        const key: u21 = @intCast(entry >> 32);
        if (cp < key) {
            high = middle;
        } else if (cp > key) {
            low = middle + 1;
        } else {
            const start: usize = @intCast((entry >> 8) & 0xFFFFFF);
            const len: usize = @intCast(entry & 0xFF);
            return tt.case_mapping[start..][0..len];
        }
    }
    out[0] = cp;
    return out[0..1];
}

/// `text` mapped to a case into `out`; its length, or null when it does
/// not fit. (Each scalar maps alone: see the module's notes.)
pub fn mapCase(text: []const u8, case: Case, out: []u8) ?usize {
    var len: usize = 0;
    var i: usize = 0;
    var one: [longest_case_mapping]u21 = undefined;
    var bytes: [4]u8 = undefined;
    while (i < text.len) {
        for (caseMapping(decode(text, &i), case, &one)) |c| {
            const k = encode(c, &bytes);
            if (k > out.len - len) return null;
            @memcpy(out[len..][0..k], bytes[0..k]);
            len += k;
        }
    }
    return len;
}

/// The UTF-8 length of `text` mapped to a case.
pub fn mappedCaseLength(text: []const u8, case: Case) usize {
    var len: usize = 0;
    var i: usize = 0;
    var one: [longest_case_mapping]u21 = undefined;
    var bytes: [4]u8 = undefined;
    while (i < text.len) {
        for (caseMapping(decode(text, &i), case, &one)) |c| len += encode(c, &bytes);
    }
    return len;
}

// ── Tests ───────────────────────────────────────────────────────────────────

test "characters" {
    try std.testing.expectEqual(@as(usize, 1), characterCount("e\u{301}"));
    try std.testing.expectEqual(@as(usize, 1), characterCount("\r\n"));
    try std.testing.expectEqual(@as(usize, 2), characterCount("\n\r"));
    // a family (ZWJ sequence), a flag, a skin tone
    try std.testing.expectEqual(@as(usize, 1), characterCount("\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"));
    try std.testing.expectEqual(@as(usize, 2), characterCount("\u{1F1EE}\u{1F1F1}\u{1F1FA}\u{1F1F8}"));
    try std.testing.expectEqual(@as(usize, 1), characterCount("\u{1F44D}\u{1F3FD}"));
    // a Hangul syllable as jamo; a Devanagari conjunct (GB9c)
    try std.testing.expectEqual(@as(usize, 1), characterCount("\u{1100}\u{1161}\u{11A8}"));
    try std.testing.expectEqual(@as(usize, 1), characterCount("\u{0915}\u{094D}\u{0937}"));
    try std.testing.expectEqual(@as(usize, 3), characterCount("abc"));
}

test "normalization" {
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("caf\u{E9}", out[0..normalize("cafe\u{301}", .nfc, &out).?]);
    try std.testing.expectEqualStrings("cafe\u{301}", out[0..normalize("caf\u{E9}", .nfd, &out).?]);
    // marks reordered: dot below (220) before acute (230)
    try std.testing.expectEqualStrings("\u{1E0D}\u{301}", out[0..normalize("d\u{301}\u{323}", .nfc, &out).?]);
    try std.testing.expectEqualStrings("\u{AC01}", out[0..normalize("\u{1100}\u{1161}\u{11A8}", .nfc, &out).?]);
    try std.testing.expect(compareCanonical("caf\u{E9}", "cafe\u{301}") == .eq);
    try std.testing.expect(compareCanonical("a", "\u{E9}") == .lt);
    try std.testing.expect(isNfc("caf\u{E9}"));
    try std.testing.expect(!isNfc("cafe\u{301}"));
}

test "case" {
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("STRASSE", out[0..mapCase("stra\u{DF}e", .upper, &out).?]);
    try std.testing.expectEqualStrings("\u{3C3}\u{3C3}", out[0..mapCase("\u{3A3}\u{3A3}", .lower, &out).?]);
    try std.testing.expectEqualStrings("\u{10D0}", out[0..mapCase("\u{1C90}", .lower, &out).?]);
    try std.testing.expectEqual(@as(usize, 7), mappedCaseLength("stra\u{DF}e", .upper));
    try std.testing.expect(generalCategory('A') == .Lu);
    try std.testing.expect(generalCategory(0x4E00) == .Lo);
    try std.testing.expect(generalCategory(0x10FFFF) == .Cn);
    try std.testing.expect(isWhiteSpace(0x3000) and !isWhiteSpace('a'));
}
