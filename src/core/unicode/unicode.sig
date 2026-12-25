//! Unicode text algorithms over the Unicode 16.0.0 Character Database, with
//! no allocation: UTF-8 decoding, character (extended grapheme cluster),
//! word and sentence boundaries per UAX #29, NFC, NFD, NFKC and NFKD per
//! UAX #15 and canonical comparison, full case mapping, General_Category and
//! White_Space, the binary properties in `Binary` (every binary property of
//! the UCD and emoji data that is not deprecated-only or contributory, and
//! Basic_Emoji's single code points), the enumerated properties in
//! `Enumerated` (Bidi_Class, Block, Script, Line_Break, East_Asian_Width,
//! Joining_Type and the rest, by their long value names), the lead and
//! trail canonical combining classes, and numeric types and values
//! (UnicodeData's: Han ideographs' Unihan values are not included).
//!
//! The tables are generated: normalization_tables.sig by
//! tools/gen_unicode_normalization.py (shared with sql/functions_unicode.sig),
//! text_tables.sig by tools/gen_unicode_text.py and property_tables.sig by
//! tools/gen_unicode_properties.py. Hangul syllables are composed and
//! decomposed algorithmically.
//!
//! Word and sentence boundaries are UAX #29's default rules (no
//! dictionary: a run of Han or Thai letters is one word, as the default
//! rules say).
//!
//! Not done: case mappings that depend on language or context (Turkish
//! dotless i, final sigma), which SpecialCasing lists as conditional; line
//! boundaries (UAX #14). A run of more than `segment_capacity` scalars with
//! no stable code point between them (Stream-Safe text has at most 31) is
//! normalized in pieces of that size, so its marks are ordered within each
//! piece only.
const std = @import("std");
const nt = @import("normalization_tables.sig");
const tt = @import("text_tables.sig");
const pt = @import("property_tables.sig");

/// The generated normalization data, for other modules (sql's normalize())
/// that need the raw tables: a program that links both sql and unicode then
/// holds one copy of them.
pub const normalization_tables = nt;

pub const version = "16.0.0";

comptime {
    if (!std.mem.eql(u8, nt.version, version) or !std.mem.eql(u8, tt.version, version) or !std.mem.eql(u8, pt.version, version))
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

/// The binary properties `hasProperty` answers: the first 24 are
/// text_tables.binary's bits (tools/gen_unicode_text.py's BINARY order),
/// the rest property_tables.binary's (tools/gen_unicode_properties.py's).
pub const Binary = enum(u7) {
    alphabetic, lowercase, uppercase, cased, case_ignorable,
    default_ignorable_code_point, id_start, id_continue, xid_start,
    xid_continue, math, bidi_control, variation_selector, ascii_hex_digit,
    hex_digit, dash, quotation_mark, white_space, emoji, emoji_presentation,
    emoji_modifier, emoji_modifier_base, emoji_component,
    extended_pictographic,
    // property_tables.binary
    join_control, hyphen, terminal_punctuation, ideographic, diacritic,
    extender, noncharacter_code_point, ids_binary_operator,
    ids_trinary_operator, ids_unary_operator, radical, unified_ideograph,
    deprecated, soft_dotted, logical_order_exception, id_compat_math_start,
    id_compat_math_continue, sentence_terminal, pattern_white_space,
    pattern_syntax, prepended_concatenation_mark, regional_indicator,
    modifier_combining_mark, grapheme_base, grapheme_extend, grapheme_link,
    changes_when_lowercased, changes_when_uppercased,
    changes_when_titlecased, changes_when_casefolded,
    changes_when_casemapped, full_composition_exclusion,
    changes_when_nfkc_casefolded, bidi_mirrored, basic_emoji,
    case_sensitive, nfd_inert, nfkd_inert, nfc_inert, nfkc_inert,
    segment_starter,
};
const text_binaries = 24;

comptime {
    const tags = std.meta.fieldNames(Binary);
    if (tags.len != text_binaries + pt.binary_names.len) @compileError("Binary and property_tables.binary_names differ");
    for (pt.binary_names, 0..) |n, i| {
        if (!std.mem.eql(u8, n, tags[text_binaries + i])) @compileError("Binary and property_tables.binary_names differ at " ++ n);
    }
}

/// The index of the run holding `cp` in runs sorted by `value >> shift`.
fn runAt(comptime T: type, runs: []const T, comptime shift: comptime_int, cp: u21) usize {
    var low: usize = 0;
    var high: usize = runs.len;
    while (high - low > 1) {
        const middle = low + (high - low) / 2;
        if (runs[middle] >> shift <= cp) low = middle else high = middle;
    }
    return low;
}

/// Whether a scalar has binary property `p` (past U+10FFFF: no).
pub fn hasProperty(cp: u21, p: Binary) bool {
    if (cp > 0x10FFFF) return false;
    const i: u7 = @intFromEnum(p);
    if (i < text_binaries) return (tt.binary[runAt(u64, &tt.binary, 32, cp)] >> @intCast(i)) & 1 != 0;
    return (pt.binary[runAt(u64, &pt.binary, 43, cp)] >> @intCast(i - text_binaries)) & 1 != 0;
}

/// The enumerated properties `enumerated` answers, by their UCD names.
pub const Enumerated = enum {
    bidi_class, block, decomposition_type, east_asian_width, joining_group,
    joining_type, line_break, script, hangul_syllable_type, nfd_quick_check,
    nfkd_quick_check, nfc_quick_check, nfkc_quick_check,
    bidi_paired_bracket_type, indic_positional_category,
    indic_syllabic_category, vertical_orientation, identifier_status,
};

/// Property `p`'s values: an enum of their long names in
/// PropertyValueAliases.txt (UTS #39's for Identifier_Status), in its order.
pub fn Value(comptime p: Enumerated) type {
    return @field(pt, @tagName(p)).Value;
}

pub const BidiClass = Value(.bidi_class);
pub const Block = Value(.block);
pub const Script = Value(.script);
pub const LineBreak = Value(.line_break);
pub const EastAsianWidth = Value(.east_asian_width);

/// A scalar's value of enumerated property `p` (past U+10FFFF: its
/// default, the @missing value).
pub fn enumerated(cp: u21, comptime p: Enumerated) Value(p) {
    const t = @field(pt, @tagName(p));
    if (cp > 0x10FFFF) return t.default;
    return @enumFromInt(@as(u11, @truncate(t.runs[runAt(u32, &t.runs, 11, cp)])));
}

/// The canonical combining class of the first scalar of `cp`'s full
/// canonical decomposition (its own when it has none).
pub fn leadCombiningClass(cp: u21) u8 {
    if (cp > 0x10FFFF) return 0;
    const r = &pt.lead_canonical_combining_class.runs;
    return @truncate(r[runAt(u32, r, 11, cp)]);
}

/// The canonical combining class of the last scalar of `cp`'s full
/// canonical decomposition (its own when it has none).
pub fn trailCombiningClass(cp: u21) u8 {
    if (cp > 0x10FFFF) return 0;
    const r = &pt.trail_canonical_combining_class.runs;
    return @truncate(r[runAt(u32, r, 11, cp)]);
}

pub const NumericType = enum(u2) { decimal = 1, digit = 2, numeric = 3 };
pub const Numeric = struct { type: NumericType, value: f64 };

/// A scalar's numeric type and value, if it has one.
pub fn numeric(cp: u21) ?Numeric {
    var low: usize = 0;
    var high: usize = tt.numeric.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        const code = tt.numeric[middle] >> 8;
        if (code == cp) return .{ .type = @enumFromInt(@as(u2, @truncate(tt.numeric[middle]))), .value = tt.numeric_values[middle] };
        if (code < cp) low = middle + 1 else high = middle;
    }
    return null;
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

// ── Words and sentences (UAX #29) ───────────────────────────────────────────

pub const WordBreak = enum(u5) {
    other, cr, lf, newline, extend, zwj, regional_indicator, format,
    katakana, hebrew_letter, aletter, single_quote, double_quote,
    mid_num_let, mid_letter, mid_num, numeric, extend_num_let, wseg_space,
};
pub const SentenceBreak = enum(u4) {
    other, cr, lf, extend, sep, format, sp, lower, upper, oletter, numeric,
    aterm, scontinue, sterm, close,
};

const Segment = struct { word: WordBreak, sentence: SentenceBreak, pictographic: bool };

fn segmentOf(cp: u21) Segment {
    var low: usize = 0;
    var high: usize = tt.segment.len;
    while (high - low > 1) {
        const middle = low + (high - low) / 2;
        if (tt.segment[middle] >> 32 <= cp) low = middle else high = middle;
    }
    const v = tt.segment[low];
    return .{
        .word = @enumFromInt(@as(u5, @truncate(v))),
        .sentence = @enumFromInt(@as(u4, @truncate(v >> 5))),
        .pictographic = properties(cp).pictographic,
    };
}

pub fn wordBreak(cp: u21) WordBreak {
    return segmentOf(cp).word;
}

pub fn sentenceBreak(cp: u21) SentenceBreak {
    return segmentOf(cp).sentence;
}

/// The start of the scalar that ends at `end` (> 0).
fn scalarBefore(text: []const u8, end: usize) usize {
    var i = end - 1;
    while (i > 0 and end - i < 4 and text[i] & 0xC0 == 0x80) i -= 1;
    // (a stray continuation byte decodes alone: start where decode would)
    var j = i;
    _ = decode(text, &j);
    return if (j == end) i else end - 1;
}

fn scalarAt(text: []const u8, at: usize) u21 {
    var j = at;
    return decode(text, &j);
}

/// Word_Break's WB4 and Sentence_Break's SB5: these attach to what is
/// before them.
fn wordIgnored(w: WordBreak) bool {
    return w == .extend or w == .format or w == .zwj;
}
fn sentenceIgnored(s: SentenceBreak) bool {
    return s == .extend or s == .format;
}
fn wordHard(w: WordBreak) bool {
    return w == .cr or w == .lf or w == .newline;
}
fn paraSep(s: SentenceBreak) bool {
    return s == .sep or s == .cr or s == .lf;
}

/// The effective scalar before `end` with the ignored ones skipped (WB4,
/// SB5): the start of the scalar they attach to, or null at the start of
/// the text. Ignored scalars right after the start or a hard break stand
/// for themselves.
fn effectiveBefore(text: []const u8, end: usize, comptime words: bool) ?usize {
    if (end == 0) return null;
    var i = scalarBefore(text, end);
    while (true) {
        const s = segmentOf(scalarAt(text, i));
        const ignored = if (words) wordIgnored(s.word) else sentenceIgnored(s.sentence);
        if (!ignored or i == 0) return i;
        const p = scalarBefore(text, i);
        const ps = segmentOf(scalarAt(text, p));
        if (if (words) wordHard(ps.word) else paraSep(ps.sentence)) return i;
        i = p;
    }
}

/// The effective scalar after the one at `at`: the next one that is not
/// ignored, or null at the end of the text.
fn effectiveAfter(text: []const u8, at: usize, comptime words: bool) ?usize {
    var i = at;
    _ = decode(text, &i);
    while (i < text.len) {
        const s = segmentOf(scalarAt(text, i));
        const ignored = if (words) wordIgnored(s.word) else sentenceIgnored(s.sentence);
        if (!ignored) return i;
        _ = decode(text, &i);
    }
    return null;
}

fn ahLetter(w: WordBreak) bool {
    return w == .aletter or w == .hebrew_letter;
}
fn midNumLetQ(w: WordBreak) bool {
    return w == .mid_num_let or w == .single_quote;
}

/// Whether there is a word boundary at `at`, a scalar boundary of `text`
/// (UAX #29's WB rules; the text's start and end are boundaries).
pub fn isWordBoundary(text: []const u8, at: usize) bool {
    if (at == 0 or at >= text.len) return true; // WB1, WB2
    const a_at = scalarBefore(text, at);
    const ra = segmentOf(scalarAt(text, a_at));
    const rb = segmentOf(scalarAt(text, at));
    if (ra.word == .cr and rb.word == .lf) return false; // WB3
    if (wordHard(ra.word)) return true; // WB3a
    if (wordHard(rb.word)) return true; // WB3b
    if (ra.word == .zwj and rb.pictographic) return false; // WB3c
    if (ra.word == .wseg_space and rb.word == .wseg_space) return false; // WB3d
    if (wordIgnored(rb.word)) return false; // WB4
    const a_pos = effectiveBefore(text, at, true).?;
    const a = segmentOf(scalarAt(text, a_pos)).word;
    const b = rb.word;
    const before_a: ?WordBreak = if (effectiveBefore(text, a_pos, true)) |p| segmentOf(scalarAt(text, p)).word else null;
    const after_b: ?WordBreak = if (effectiveAfter(text, at, true)) |p| segmentOf(scalarAt(text, p)).word else null;
    if (ahLetter(a) and ahLetter(b)) return false; // WB5
    if (ahLetter(a) and (b == .mid_letter or midNumLetQ(b)) and after_b != null and ahLetter(after_b.?)) return false; // WB6
    if (before_a != null and ahLetter(before_a.?) and (a == .mid_letter or midNumLetQ(a)) and ahLetter(b)) return false; // WB7
    if (a == .hebrew_letter and b == .single_quote) return false; // WB7a
    if (a == .hebrew_letter and b == .double_quote and after_b == .hebrew_letter) return false; // WB7b
    if (before_a == .hebrew_letter and a == .double_quote and b == .hebrew_letter) return false; // WB7c
    if (a == .numeric and b == .numeric) return false; // WB8
    if (ahLetter(a) and b == .numeric) return false; // WB9
    if (a == .numeric and ahLetter(b)) return false; // WB10
    if (before_a == .numeric and (a == .mid_num or midNumLetQ(a)) and b == .numeric) return false; // WB11
    if (a == .numeric and (b == .mid_num or midNumLetQ(b)) and after_b == .numeric) return false; // WB12
    if (a == .katakana and b == .katakana) return false; // WB13
    if ((ahLetter(a) or a == .numeric or a == .katakana or a == .extend_num_let) and b == .extend_num_let) return false; // WB13a
    if (a == .extend_num_let and (ahLetter(b) or b == .numeric or b == .katakana)) return false; // WB13b
    if (a == .regional_indicator and b == .regional_indicator) { // WB15, WB16
        var n: usize = 0;
        var p: ?usize = a_pos;
        while (p) |q| : (p = effectiveBefore(text, q, true)) {
            if (segmentOf(scalarAt(text, q)).word != .regional_indicator) break;
            n += 1;
        }
        return n % 2 == 0;
    }
    return true; // WB999
}

/// Whether there is a sentence boundary at `at`, a scalar boundary of
/// `text` (UAX #29's SB rules; the text's start and end are boundaries).
pub fn isSentenceBoundary(text: []const u8, at: usize) bool {
    if (at == 0 or at >= text.len) return true; // SB1, SB2
    const ra = segmentOf(scalarAt(text, scalarBefore(text, at))).sentence;
    const b = segmentOf(scalarAt(text, at)).sentence;
    if (ra == .cr and b == .lf) return false; // SB3
    if (paraSep(ra)) return true; // SB4
    if (sentenceIgnored(b)) return false; // SB5
    const a_pos = effectiveBefore(text, at, false).?;
    const a = segmentOf(scalarAt(text, a_pos)).sentence;
    if (a == .aterm and b == .numeric) return false; // SB6
    if (a == .aterm and b == .upper) { // SB7
        if (effectiveBefore(text, a_pos, false)) |p| {
            const pa = segmentOf(scalarAt(text, p)).sentence;
            if (pa == .upper or pa == .lower) return false;
        }
    }
    // Back from `at`: Sp*, then Close*, then the terminator (SATerm).
    var p: ?usize = a_pos;
    var spaces: usize = 0;
    while (p) |q| : (p = effectiveBefore(text, q, false)) {
        if (segmentOf(scalarAt(text, q)).sentence != .sp) break;
        spaces += 1;
    }
    while (p) |q| : (p = effectiveBefore(text, q, false)) {
        if (segmentOf(scalarAt(text, q)).sentence != .close) break;
    }
    const term_pos = p orelse return false;
    const term = segmentOf(scalarAt(text, term_pos)).sentence;
    if (term != .aterm and term != .sterm) return false; // SB998
    if (term == .aterm) { // SB8
        var f: ?usize = at;
        while (f) |q| : (f = effectiveAfter(text, q, false)) {
            const s = segmentOf(scalarAt(text, q)).sentence;
            if (s == .lower) return false;
            if (s == .oletter or s == .upper or paraSep(s) or s == .aterm or s == .sterm) break;
        }
    }
    if (b == .scontinue or b == .aterm or b == .sterm) return false; // SB8a
    if (spaces == 0 and (b == .close or b == .sp or paraSep(b))) return false; // SB9
    if (b == .sp or paraSep(b)) return false; // SB10
    return true; // SB11
}

/// The end of the word (or the run between words) that starts at `start`,
/// a word boundary.
pub fn nextWordBoundary(text: []const u8, start: usize) usize {
    if (start >= text.len) return text.len;
    var i = start;
    _ = decode(text, &i);
    while (i < text.len and !isWordBoundary(text, i)) _ = decode(text, &i);
    return i;
}

/// The end of the sentence that starts at `start`, a sentence boundary.
pub fn nextSentenceBoundary(text: []const u8, start: usize) usize {
    if (start >= text.len) return text.len;
    var i = start;
    _ = decode(text, &i);
    while (i < text.len and !isSentenceBoundary(text, i)) _ = decode(text, &i);
    return i;
}

/// Whether the piece of text between two word boundaries is a word: it
/// holds a letter, a number or an ideograph (not only spaces, punctuation
/// or symbols), as word enumeration reports words.
pub fn isWordLike(piece: []const u8) bool {
    var i: usize = 0;
    while (i < piece.len) {
        const cp = decode(piece, &i);
        const w = wordBreak(cp);
        if (ahLetter(w) or w == .numeric or w == .katakana or w == .extend_num_let) return true;
        switch (generalCategory(cp)) {
            .Lu, .Ll, .Lt, .Lm, .Lo, .Nd, .Nl, .No => return true,
            else => {},
        }
    }
    return false;
}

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
/// text can be normalized a piece at a time, cut before each. For the
/// compatibility forms, a code point with a compatibility mapping is
/// stable only when its mapping begins with a stable one (a halfwidth
/// voiced mark maps to a combining mark, which reaches back).
fn isStable(cp: u21, compat: bool) bool {
    if (cp < 0x300) return true;
    if (combiningClass(cp) != 0 or !nfcQuickYes(cp)) return false;
    if (!compat) return true;
    const m = mappingOf(cp, true) orelse return true;
    return isStable(m[0], true);
}

/// The decomposition mapping of `cp` (one level), if it has one: canonical
/// only, or compatibility ones too (`compat`).
fn mappingOf(cp: u21, compat: bool) ?[]const u21 {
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
            if ((entry >> 21) & 1 == 1 and !compat) return null;
            const start: usize = @intCast((entry >> 5) & 0xFFFF);
            const len: usize = @intCast(entry & 0x1F);
            return nt.mapping[start..][0..len];
        }
    }
    return null;
}

/// Appends the full canonical (or, `compat`, compatibility) decomposition
/// of `cp`; false when it does not fit.
fn decomposeInto(cp: u21, compat: bool, buf: []u21, len: *usize) bool {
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
    if (mappingOf(cp, compat)) |m| {
        for (m) |c| if (!decomposeInto(c, compat, buf, len)) return false;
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

pub const Form = enum {
    nfc,
    nfd,
    nfkc,
    nfkd,

    fn composes(f: Form) bool {
        return f == .nfc or f == .nfkc;
    }
    fn compat(f: Form) bool {
        return f == .nfkc or f == .nfkd;
    }
};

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
            if (!first and isStable(cp, self.form.compat())) break;
            const before = self.len;
            if (!decomposeInto(cp, self.form.compat(), &self.buf, &self.len)) {
                self.len = before;
                // (a full decomposition is at most 18 scalars: U+FDFA's)
                if (first) unreachable;
                break;
            }
            self.at = j;
            first = false;
        }
        canonicalOrder(self.buf[0..self.len]);
        if (self.form.composes()) self.len = composeRun(self.buf[0..self.len]);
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

test "compatibility forms" {
    var out: [128]u8 = undefined;
    try std.testing.expectEqualStrings("fi", out[0..normalize("\u{FB01}", .nfkc, &out).?]);
    try std.testing.expectEqualStrings("fi", out[0..normalize("\u{FB01}", .nfkd, &out).?]);
    try std.testing.expectEqualStrings("\u{FB01}", out[0..normalize("\u{FB01}", .nfc, &out).?]);
    // fullwidth letters, a superscript, a circled digit
    try std.testing.expectEqualStrings("AB2", out[0..normalize("\u{FF21}\u{FF22}\u{00B2}", .nfkc, &out).?]);
    try std.testing.expectEqualStrings("1", out[0..normalize("\u{2460}", .nfkd, &out).?]);
    // halfwidth katakana with a halfwidth voiced mark: one composed letter
    try std.testing.expectEqualStrings("\u{30AC}", out[0..normalize("\u{FF76}\u{FF9E}", .nfkc, &out).?]);
    try std.testing.expectEqualStrings("\u{30AB}\u{3099}", out[0..normalize("\u{FF76}\u{FF9E}", .nfkd, &out).?]);
    // the longest decomposition (18 scalars)
    try std.testing.expect(normalize("\u{FDFA}", .nfkd, &out).? > 30);
    try std.testing.expectEqualStrings("\u{1E69}", out[0..normalize("\u{1E9B}\u{323}", .nfkc, &out).?]);
}

fn splitWords(text: []const u8, out: [][]const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const e = nextWordBoundary(text, i);
        out[n] = text[i..e];
        n += 1;
        i = e;
    }
    return n;
}

test "words" {
    var w: [16][]const u8 = undefined;
    var n = splitWords("Hello, World", &w);
    try std.testing.expectEqual(@as(usize, 4), n);
    try std.testing.expectEqualStrings("Hello", w[0]);
    try std.testing.expectEqualStrings(",", w[1]);
    try std.testing.expectEqualStrings("World", w[3]);
    // apostrophes and decimal points stay inside
    n = splitWords("can't 3.14 e.g.", &w);
    try std.testing.expectEqualStrings("can't", w[0]);
    try std.testing.expectEqualStrings("3.14", w[2]);
    try std.testing.expectEqualStrings("e.g", w[4]);
    try std.testing.expect(isWordLike("can't") and !isWordLike(", ") and !isWordLike("."));
    // a flag pair and an emoji ZWJ sequence are one piece each
    n = splitWords("\u{1F1EE}\u{1F1F1}\u{1F1FA}\u{1F1F8}", &w);
    try std.testing.expectEqual(@as(usize, 2), n);
    n = splitWords("\u{1F468}\u{200D}\u{1F469}", &w);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expect(isWordBoundary("a b", 1) and !isWordBoundary("ab", 1));
}

test "sentences" {
    const t = "Mr. Smith arrived. He sat down! Was it 3.5 p.m.? Yes.";
    var i: usize = 0;
    var n: usize = 0;
    var ends: [8]usize = undefined;
    while (i < t.len) : (n += 1) {
        i = nextSentenceBoundary(t, i);
        ends[n] = i;
    }
    // "Mr. " breaks (no lowercase follows): UAX #29's default rules know no
    // abbreviations
    try std.testing.expectEqual(@as(usize, 5), n);
    try std.testing.expectEqualStrings("He sat down! ", t[ends[1]..ends[2]]);
    try std.testing.expectEqualStrings("Was it 3.5 p.m.? ", t[ends[2]..ends[3]]);
    try std.testing.expect(!isSentenceBoundary("etc. and", 5));
    try std.testing.expect(isSentenceBoundary("a\nb", 2));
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

test "properties" {
    try std.testing.expect(hasProperty('a', .alphabetic) and hasProperty('a', .lowercase) and !hasProperty('a', .uppercase));
    try std.testing.expect(hasProperty(0x1F600, .emoji) and hasProperty(0x1F600, .emoji_presentation));
    try std.testing.expect(hasProperty('#', .emoji) and !hasProperty('#', .emoji_presentation));
    try std.testing.expect(hasProperty(0x1F3FD, .emoji_modifier) and hasProperty(0xFE0F, .variation_selector));
    try std.testing.expect(hasProperty(0x200E, .bidi_control) and hasProperty(0x00AD, .default_ignorable_code_point));
    try std.testing.expect(hasProperty('F', .ascii_hex_digit) and !hasProperty('G', .ascii_hex_digit));
    try std.testing.expect(hasProperty('_', .xid_continue) and !hasProperty('_', .xid_start));
    try std.testing.expect(hasProperty(0x3000, .white_space) and !hasProperty(0x110000, .alphabetic));
    try std.testing.expectEqual(NumericType.decimal, numeric('7').?.type);
    try std.testing.expectEqual(@as(f64, 7), numeric('7').?.value);
    try std.testing.expectEqual(NumericType.digit, numeric(0x00B2).?.type);
    try std.testing.expectEqual(@as(f64, 0.5), numeric(0x00BD).?.value);
    try std.testing.expectEqual(@as(f64, 1e12), numeric(0x16B61).?.value);
    try std.testing.expect(numeric('x') == null);
}

test "every binary and enumerated property" {
    const t = std.testing;
    // grapheme extenders: a combining mark, ZWNJ (not ZWJ: GCB=ZWJ), a variation selector; a skin tone is GCB=Extend but not Grapheme_Extend
    try t.expect(hasProperty(0x0301, .grapheme_extend) and hasProperty(0x200C, .grapheme_extend) and !hasProperty(0x200D, .grapheme_extend));
    try t.expect(hasProperty(0xFE0F, .grapheme_extend) and !hasProperty(0x1F3FB, .grapheme_extend) and hasProperty(0x1F3FB, .emoji_modifier));
    try t.expect(!hasProperty('a', .grapheme_extend) and hasProperty('a', .grapheme_base));
    try t.expect(hasProperty(0x094D, .grapheme_link) and hasProperty(0x200D, .join_control));
    try t.expect(hasProperty(0x1F1E6, .regional_indicator) and !hasProperty(0x1F1E5, .regional_indicator));
    try t.expect(hasProperty(0x1F600, .basic_emoji) and !hasProperty('#', .basic_emoji) and !hasProperty(0x263A, .basic_emoji));
    try t.expect(hasProperty(0x4E00, .ideographic) and hasProperty(0x4E00, .unified_ideograph));
    try t.expect(hasProperty('(', .bidi_mirrored) and hasProperty('-', .hyphen) and hasProperty('.', .sentence_terminal));
    try t.expect(hasProperty(0xFDD0, .noncharacter_code_point) and hasProperty(0x0600, .prepended_concatenation_mark));
    try t.expect(hasProperty('A', .changes_when_lowercased) and hasProperty('A', .case_sensitive) and !hasProperty('1', .case_sensitive));
    try t.expect(hasProperty(0x0958, .full_composition_exclusion) and hasProperty('A', .changes_when_nfkc_casefolded));
    try t.expect(hasProperty('a', .nfd_inert) and !hasProperty(0xE9, .nfd_inert) and !hasProperty(0x0301, .nfc_inert));
    try t.expect(!hasProperty('e', .nfc_inert) and hasProperty('1', .nfc_inert) and !hasProperty(0xFB01, .nfkd_inert));
    try t.expect(hasProperty('a', .segment_starter) and !hasProperty(0x0301, .segment_starter));
    try t.expect(hasProperty(0x0654, .modifier_combining_mark) and hasProperty(0x2E80, .radical));

    try t.expectEqual(BidiClass.Arabic_Letter, enumerated(0x0627, .bidi_class));
    try t.expectEqual(BidiClass.Right_To_Left, enumerated(0x05D0, .bidi_class));
    try t.expectEqual(BidiClass.Right_To_Left, enumerated(0x05FF, .bidi_class)); // @missing default
    try t.expectEqual(BidiClass.Nonspacing_Mark, enumerated(0x0301, .bidi_class));
    try t.expectEqual(Block.Basic_Latin, enumerated('a', .block));
    try t.expectEqual(Block.No_Block, enumerated(0x2FE0, .block));
    try t.expectEqual(Script.Han, enumerated(0x4E00, .script));
    try t.expectEqual(Script.Inherited, enumerated(0x0301, .script));
    try t.expectEqual(Script.Common, enumerated('1', .script));
    try t.expectEqual(Script.Unknown, enumerated(0x0378, .script));
    try t.expectEqual(LineBreak.Ideographic, enumerated(0x4E00, .line_break));
    try t.expectEqual(LineBreak.ZWJ, enumerated(0x200D, .line_break));
    try t.expectEqual(LineBreak.Regional_Indicator, enumerated(0x1F1E6, .line_break));
    try t.expectEqual(LineBreak.E_Modifier, enumerated(0x1F3FB, .line_break));
    try t.expectEqual(EastAsianWidth.Wide, enumerated(0x4E00, .east_asian_width));
    try t.expectEqual(EastAsianWidth.Wide, enumerated(0x3400, .east_asian_width));
    try t.expectEqual(EastAsianWidth.Narrow, enumerated('a', .east_asian_width));
    try t.expectEqual(Value(.hangul_syllable_type).LV_Syllable, enumerated(0xAC00, .hangul_syllable_type));
    try t.expectEqual(Value(.hangul_syllable_type).LVT_Syllable, enumerated(0xAC01, .hangul_syllable_type));
    try t.expectEqual(Value(.joining_type).Dual_Joining, enumerated(0x0628, .joining_type));
    try t.expectEqual(Value(.joining_type).Transparent, enumerated(0x064B, .joining_type));
    try t.expectEqual(Value(.joining_group).Beh, enumerated(0x0628, .joining_group));
    try t.expectEqual(Value(.decomposition_type).Canonical, enumerated(0xE9, .decomposition_type));
    try t.expectEqual(Value(.decomposition_type).Font, enumerated(0x2102, .decomposition_type));
    try t.expectEqual(Value(.nfc_quick_check).Maybe, enumerated(0x0301, .nfc_quick_check));
    try t.expectEqual(Value(.nfd_quick_check).No, enumerated(0xE9, .nfd_quick_check));
    try t.expectEqual(Value(.bidi_paired_bracket_type).Open, enumerated('(', .bidi_paired_bracket_type));
    try t.expectEqual(Value(.indic_syllabic_category).Virama, enumerated(0x094D, .indic_syllabic_category));
    try t.expectEqual(Value(.vertical_orientation).Upright, enumerated(0x4E00, .vertical_orientation));
    try t.expectEqual(Value(.identifier_status).Allowed, enumerated('a', .identifier_status));
    try t.expectEqual(Value(.identifier_status).Restricted, enumerated(0x2460, .identifier_status));
    try t.expectEqual(@as(u8, 0), leadCombiningClass(0xE9));
    try t.expectEqual(@as(u8, 230), trailCombiningClass(0xE9));
    try t.expectEqual(@as(u8, 230), leadCombiningClass(0x0344));
}
