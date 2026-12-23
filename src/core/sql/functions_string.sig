//! PostgreSQL text functions for a UTF-8 database (Layer 0, B11).
//!
//! Character positions and lengths count characters as pg_mblen does: the
//! UTF-8 lead byte gives the width, clamped at the end of the value. Results
//! are either subslices of an argument or bytes appended to a caller-owned
//! fixed buffer (`Out`, TextCapacity 54000 beyond it). Every loop whose
//! length depends on the input calls the statement's execution checkpoint.
//!
//! Case mapping (lower/upper/initcap) follows the C.UTF-8 ctype of a
//! PostgreSQL database created with the libc provider (wave 4 text-json):
//! towupper / towlower per character and iswalnum word boundaries for
//! initcap (unicode_case.sig); ASCII maps as asc_toupper does.
const types = @import("types.sig");
const unicode_case = @import("unicode_case.sig");
const full_case = @import("unicode_full_case.sig");
const Error = types.Error;

pub const Control = ?*types.ExecutionControl;

fn tick(control: Control) Error!void {
    if (control) |active| try active.checkpoint();
}

/// A caller-owned output buffer.
pub const Out = struct {
    bytes: []u8,
    len: usize = 0,
    /// A write found no room (its TextCapacity is this buffer's).
    full: bool = false,

    pub fn append(self: *Out, data: []const u8) Error!void {
        if (data.len > self.bytes.len - self.len) return self.overflow();
        @memcpy(self.bytes[self.len..][0..data.len], data);
        self.len += data.len;
    }

    /// append() under the SQL/XML publishing name.
    pub fn add(self: *Out, data: []const u8) Error!void {
        return self.append(data);
    }

    pub fn overflow(self: *Out) Error {
        self.full = true;
        return error.TextCapacity;
    }

    pub fn byte(self: *Out, value: u8) Error!void {
        if (self.len == self.bytes.len) return self.overflow();
        self.bytes[self.len] = value;
        self.len += 1;
    }

    pub fn slice(self: *const Out) []const u8 {
        return self.bytes[0..self.len];
    }
};

// Non-unreserved PostgreSQL 18 keywords from src/include/parser/kwlist.h.
// Quoting uses PostgreSQL's keyword classes, independent of the Sig parser.
const quoted_keywords = [_][]const u8{
    "all", "analyse", "analyze", "and", "any", "array", "as", "asc", "asymmetric", "authorization",
    "between", "bigint", "binary", "bit", "boolean", "both", "case", "cast", "char", "character",
    "check", "coalesce", "collate", "collation", "column", "concurrently", "constraint", "create",
    "cross", "current_catalog", "current_date", "current_role", "current_schema", "current_time",
    "current_timestamp", "current_user", "dec", "decimal", "default", "deferrable", "desc", "distinct",
    "do", "else", "end", "except", "exists", "extract", "false", "fetch", "float", "for", "foreign",
    "freeze", "from", "full", "grant", "greatest", "group", "grouping", "having", "ilike", "in",
    "initially", "inner", "inout", "int", "integer", "intersect", "interval", "into", "is", "isnull",
    "join", "json", "json_array", "json_arrayagg", "json_exists", "json_object", "json_objectagg",
    "json_query", "json_scalar", "json_serialize", "json_table", "json_value", "lateral", "leading",
    "least", "left", "like", "limit", "localtime", "localtimestamp", "merge_action", "national",
    "natural", "nchar", "none", "normalize", "not", "notnull", "null", "nullif", "numeric", "offset",
    "on", "only", "or", "order", "out", "outer", "overlaps", "overlay", "placing", "position",
    "precision", "primary", "real", "references", "returning", "right", "row", "select", "session_user",
    "setof", "similar", "smallint", "some", "substring", "symmetric", "system_user", "table",
    "tablesample", "then", "time", "timestamp", "to", "trailing", "treat", "trim", "true", "union",
    "unique", "user", "using", "values", "varchar", "variadic", "verbose", "when", "where", "window",
    "with", "xmlattributes", "xmlconcat", "xmlelement", "xmlexists", "xmlforest", "xmlnamespaces",
    "xmlparse", "xmlpi", "xmlroot", "xmlserialize", "xmltable",
};

fn bareIdentifier(text: []const u8) bool {
    if (text.len == 0 or types.digit(text[0])) return false;
    for (text) |byte| {
        if (byte != '_' and !(byte >= 'a' and byte <= 'z') and !types.digit(byte)) return false;
    }
    var low: usize = 0;
    var high: usize = quoted_keywords.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        switch (@import("std").mem.order(u8, text, quoted_keywords[mid])) {
            .lt => high = mid,
            .eq => return false,
            .gt => low = mid + 1,
        }
    }
    return true;
}

pub fn quoteSql(text: []const u8, identifier: bool, quote_all: bool, out: *Out, control: Control) Error!void {
    if (identifier and !quote_all and bareIdentifier(text)) return out.append(text);
    const quote: u8 = if (identifier) '"' else '\'';
    const escape = !identifier and @import("std").mem.indexOfScalar(u8, text, '\\') != null;
    if (escape) try out.byte('E');
    try out.byte(quote);
    for (text) |byte| {
        try tick(control);
        if (byte == quote or (escape and byte == '\\')) try out.byte(byte);
        try out.byte(byte);
    }
    try out.byte(quote);
}

/// pg_utf_mblen.
pub fn leadWidth(byte: u8) usize {
    if (byte & 0x80 == 0) return 1;
    if (byte & 0xe0 == 0xc0) return 2;
    if (byte & 0xf0 == 0xe0) return 3;
    if (byte & 0xf8 == 0xf0) return 4;
    return 1;
}

/// Width of the character at `at`, clamped to the value (pg_mblen_range).
pub fn widthAt(text: []const u8, at: usize) usize {
    return @min(leadWidth(text[at]), text.len - at);
}

/// pg_mbstrlen_with_len.
pub fn charLength(text: []const u8, control: Control) Error!usize {
    var count: usize = 0;
    var at: usize = 0;
    while (at < text.len) : (count += 1) {
        try tick(control);
        at += widthAt(text, at);
    }
    return count;
}

/// textlen's pg_mbstrlen_with_len (UTF8): characters up to a NUL byte; a
/// character its bytes left cannot hold is CharacterNotInRepertoire
/// (pg_mblen_with_len; `truncatedChar` finds it for the message).
pub fn textLength(text: []const u8, control: Control) Error!usize {
    var count: usize = 0;
    var at: usize = 0;
    while (at < text.len and text[at] != 0) : (count += 1) {
        try tick(control);
        const width = leadWidth(text[at]);
        if (width > text.len - at) return error.CharacterNotInRepertoire;
        at += width;
    }
    return count;
}

/// The first character whose lead byte claims more bytes than are left:
/// its offset, or null.
pub fn truncatedChar(text: []const u8) ?usize {
    var at: usize = 0;
    while (at < text.len) {
        const width = leadWidth(text[at]);
        if (width > text.len - at) return at;
        at += width;
    }
    return null;
}

/// Byte offset after the first `limit` characters (pg_mbcharcliplen);
/// a limit <= 0 is 0.
pub fn clip(text: []const u8, limit: i64, control: Control) Error!usize {
    var at: usize = 0;
    var count: i64 = 0;
    while (at < text.len and count < limit) : (count += 1) {
        try tick(control);
        at += widthAt(text, at);
    }
    return at;
}

fn asciiLower(byte: u8) u8 {
    return if (byte >= 'A' and byte <= 'Z') byte + 32 else byte;
}

fn asciiUpper(byte: u8) u8 {
    return if (byte >= 'a' and byte <= 'z') byte - 32 else byte;
}

pub const Case = enum { lower, upper, initcap };

/// One UTF-8 character at `at` and its width (an invalid sequence is its
/// first byte, unmapped).
fn decodeAt(text: []const u8, at: usize) struct { cp: u32, width: usize, valid: bool } {
    const lead = text[at];
    const width: usize = if (lead >= 0xf0 and lead < 0xf8) 4 else if (lead >= 0xe0 and lead < 0xf0) 3 else if (lead >= 0xc0 and lead < 0xe0) 2 else 1;
    if (width == 1 or at + width > text.len) return .{ .cp = lead, .width = 1, .valid = lead < 0x80 };
    var cp: u32 = lead & (@as(u32, 0x7f) >> @intCast(width));
    for (text[at + 1 .. at + width]) |byte| {
        if (byte & 0xc0 != 0x80) return .{ .cp = lead, .width = 1, .valid = false };
        cp = (cp << 6) | (byte & 0x3f);
    }
    return .{ .cp = cp, .width = width, .valid = true };
}

fn encodeTo(cp: u32, out: *Out) Error!void {
    if (cp < 0x80) return out.byte(@intCast(cp));
    if (cp < 0x800) {
        try out.byte(@intCast(0xc0 | (cp >> 6)));
    } else if (cp < 0x10000) {
        try out.byte(@intCast(0xe0 | (cp >> 12)));
        try out.byte(@intCast(0x80 | ((cp >> 6) & 0x3f)));
    } else {
        try out.byte(@intCast(0xf0 | (cp >> 18)));
        try out.byte(@intCast(0x80 | ((cp >> 12) & 0x3f)));
        try out.byte(@intCast(0x80 | ((cp >> 6) & 0x3f)));
    }
    try out.byte(@intCast(0x80 | (cp & 0x3f)));
}

/// lower/upper/initcap (str_tolower and friends over wide characters):
/// each character maps through towlower / towupper; initcap upper-cases
/// a character after a non-alphanumeric one and lower-cases the others.
/// Every input byte is one work checkpoint.
pub fn mapCase(text: []const u8, mode: Case, out: *Out, control: Control) Error!void {
    return mapCaseCtype(text, mode, false, out, control);
}

/// mapCase under a collation's ctype (B11 wave 6): `c_ctype` is the C ctype
/// of "C", "POSIX" and ucs_basic (asc_tolower / asc_toupper / asc_initcap:
/// non-ASCII bytes are copied and are never word characters).
pub fn mapCaseCtype(text: []const u8, mode: Case, c_ctype: bool, out: *Out, control: Control) Error!void {
    var in_word = false;
    var at: usize = 0;
    while (at < text.len) {
        const lead = text[at];
        if (c_ctype and lead >= 0x80) {
            try tick(control);
            try out.byte(lead);
            in_word = false;
            at += 1;
            continue;
        }
        if (lead < 0x80) {
            try tick(control);
            const mapped = switch (mode) {
                .lower => asciiLower(lead),
                .upper => asciiUpper(lead),
                .initcap => if (in_word) asciiLower(lead) else asciiUpper(lead),
            };
            in_word = (mapped >= 'A' and mapped <= 'Z') or (mapped >= 'a' and mapped <= 'z') or (mapped >= '0' and mapped <= '9');
            try out.byte(mapped);
            at += 1;
            continue;
        }
        const character = decodeAt(text, at);
        for (0..character.width) |_| try tick(control);
        if (!character.valid) {
            try out.append(text[at..][0..character.width]);
            in_word = false;
        } else {
            const mapped = switch (mode) {
                .lower => unicode_case.toLower(character.cp),
                .upper => unicode_case.toUpper(character.cp),
                .initcap => if (in_word) unicode_case.toLower(character.cp) else unicode_case.toUpper(character.cp),
            };
            in_word = unicode_case.isAlnum(mapped);
            try encodeTo(mapped, out);
        }
        at += character.width;
    }
}

/// lower / upper / initcap / casefold under the builtin provider
/// (unicode_case.c's convert_case over Unicode 16 tables): C.UTF-8
/// (pg_c_utf8, `full` false) uses the simple mappings, initcap upper-cases
/// the first character of a word and words are runs of letters and the
/// ASCII digits (POSIX-compatible classes); PG_UNICODE_FAST (`full`) uses
/// the full mappings of SpecialCasing.txt (without its language-sensitive
/// entries) and CaseFolding.txt, title-cases the first character of a
/// word, counts every Nd digit as a word character, and lowers capital
/// sigma to final sigma where the Final_Sigma condition holds.
pub fn mapCaseUnicode(text: []const u8, mode: Case, fold: bool, full: bool, out: *Out, control: Control) Error!void {
    const Kind = enum { lower, upper, title, fold };
    var bounds: WordBounds = .{ .text = text, .posix = !full };
    const titling = mode == .initcap and !fold;
    var boundary: usize = if (titling) bounds.next() else 0;
    var at: usize = 0;
    while (at < text.len) {
        const character = decodeAt(text, at);
        for (0..character.width) |_| try tick(control);
        if (!character.valid) {
            try out.append(text[at..][0..character.width]);
            at += character.width;
            continue;
        }
        const cp = character.cp;
        var kind: Kind = if (fold) .fold else switch (mode) {
            .lower => .lower,
            .upper => .upper,
            .initcap => .lower,
        };
        if (titling and at == boundary) {
            kind = if (full) .title else .upper;
            boundary = bounds.next();
        }
        if (cp < 0x80) {
            const byte: u8 = @intCast(cp);
            try out.byte(if (kind == .upper or kind == .title) asciiUpper(byte) else asciiLower(byte));
            at += character.width;
            continue;
        }
        if (full) if (full_case.special(cp)) |entry| {
            if (!entry.final_sigma or finalSigma(text, at)) {
                const seq = switch (kind) {
                    .lower => &entry.lower,
                    .upper => &entry.upper,
                    .title => &entry.title,
                    .fold => &entry.fold,
                };
                for (seq.cps[0..seq.len]) |item| try encodeTo(item, out);
                at += character.width;
                continue;
            }
        };
        try encodeTo(full_case.mapped(switch (kind) {
            .lower => &full_case.lower_runs,
            .upper => &full_case.upper_runs,
            .title => &full_case.title_runs,
            .fold => &full_case.fold_runs,
        }, cp), out);
        at += character.width;
    }
}

/// lower / upper / initcap / casefold under pg_c_utf8 (simple mappings).
pub fn mapCaseBuiltin(text: []const u8, mode: Case, fold: bool, out: *Out, control: Control) Error!void {
    return mapCaseUnicode(text, mode, fold, false, out, control);
}

/// initcap's word boundaries under the builtin provider (initcap_wbnext):
/// every offset where a run of alphanumeric characters starts or ends.
const WordBounds = struct {
    text: []const u8,
    posix: bool,
    offset: usize = 0,
    started: bool = false,
    previous: bool = false,

    fn next(self: *WordBounds) usize {
        while (self.offset < self.text.len) {
            const character = decodeAt(self.text, self.offset);
            const alnum = character.valid and unicodeAlnum(character.cp, self.posix);
            if (!self.started or alnum != self.previous) {
                const start = self.offset;
                self.started = true;
                self.offset += character.width;
                self.previous = alnum;
                return start;
            }
            self.offset += character.width;
        }
        return self.text.len;
    }
};

/// pg_u_isalnum: Alphabetic, or a digit (POSIX-compatible: 0-9 only;
/// otherwise every Nd character).
fn unicodeAlnum(cp: u32, posix: bool) bool {
    if (full_case.inRanges(&full_case.alphabetic, cp)) return true;
    if (posix) return cp >= '0' and cp <= '9';
    return full_case.inRanges(&full_case.decimal_digit, cp);
}

/// The Final_Sigma condition at `offset`: a cased letter before it and
/// none after it, case-ignorable characters skipped (unicode_case.c).
fn finalSigma(text: []const u8, offset: usize) bool {
    var i = offset;
    const preceded = while (i > 0) {
        i -= 1;
        if (text[i] & 0xc0 == 0x80) continue;
        const cp = decodeAt(text, i).cp;
        if (full_case.inRanges(&full_case.case_ignorable, cp)) continue;
        break full_case.inRanges(&full_case.cased, cp);
    } else false;
    if (!preceded) return false;
    var j = offset + decodeAt(text, offset).width;
    while (j < text.len) {
        const character = decodeAt(text, j);
        j += character.width;
        if (full_case.inRanges(&full_case.case_ignorable, character.cp)) continue;
        return !full_case.inRanges(&full_case.cased, character.cp);
    }
    return true;
}

/// text_substring: characters [start, start+count) intersected with

/// [1, end]; a negative count is 22011; no count runs to the end.
pub fn substring(text: []const u8, start: i64, count: ?i64, control: Control) Error![]const u8 {
    const first = @max(start, 1);
    var end_position: ?i64 = null;
    if (count) |length| {
        if (length < 0) return error.SubstringError;
        // An end past i64 runs to the end of the string.
        const end = @addWithOverflow(start, length);
        if (end[1] == 0) {
            if (end[0] <= 1) return text[0..0];
            end_position = end[0];
        }
    }
    // text_substring: the string's length in characters, up to the
    // substring's end (pg_mbcharcliplen_chars) or all of it
    // (pg_mbstrlen_with_len), each counted character checked
    // (pg_mblen_with_len: a character cut short is 22021); both stop at
    // a NUL byte.
    var length: i64 = 0;
    var at: usize = 0;
    while (at < text.len and text[at] != 0) {
        try tick(control);
        const width = leadWidth(text[at]);
        if (width > text.len - at) return error.CharacterNotInRepertoire;
        length += 1;
        if (end_position) |end| if (length == end - 1) break;
        at += width;
    }
    if (first > length) return text[0..0];
    const last = if (end_position) |end| @min(end, 1 + length) else 1 + length;
    const from = try clip(text, first - 1, control);
    const rest = text[from..];
    return rest[0..try clip(rest, last - first, control)];
}

/// The byte offset of the first occurrence of `needle` at or after `from`.
fn find(haystack: []const u8, needle: []const u8, from: usize, control: Control) Error!?usize {
    if (needle.len > haystack.len) return null;
    var at = from;
    while (at + needle.len <= haystack.len) : (at += 1) {
        try tick(control);
        if (types.same(haystack[at..][0..needle.len], needle)) return at;
    }
    return null;
}

/// strpos/position: 1-based character position of the first match; 0 if
/// none; an empty needle is found at 1.
pub fn position(haystack: []const u8, needle: []const u8, control: Control) Error!i64 {
    if (needle.len == 0) return 1;
    const at = (try find(haystack, needle, 0, control)) orelse return 0;
    return @as(i64, @intCast(try charLength(haystack[0..at], control))) + 1;
}

/// replace: every non-overlapping match, left to right. An empty `from`
/// returns the input.
pub fn replace(text: []const u8, from: []const u8, to: []const u8, out: *Out, control: Control) Error!void {
    if (from.len == 0) return out.append(text);
    var at: usize = 0;
    while (try find(text, from, at, control)) |match| {
        try out.append(text[at..match]);
        try out.append(to);
        at = match + from.len;
    }
    try out.append(text[at..]);
}

/// text_left: the first n characters; negative n drops the last |n|.
pub fn left(text: []const u8, n: i32, control: Control) Error![]const u8 {
    if (n >= 0) return text[0..try clip(text, n, control)];
    const total: i64 = @intCast(try charLength(text, control));
    return text[0..try clip(text, total + n, control)];
}

/// text_right: the last n characters; negative n drops the first |n|.
/// INT_MIN drops everything (PostgreSQL 18.7 negates in 64 bits).
pub fn right(text: []const u8, n: i32, control: Control) Error![]const u8 {
    const skip: i64 = if (n < 0) -@as(i64, n) else @as(i64, @intCast(try charLength(text, control))) - n;
    return text[try clip(text, skip, control)..];
}

/// repeat: a negative count is zero.
pub fn repeat(text: []const u8, count: i32, out: *Out, control: Control) Error!void {
    var remaining = @max(count, 0);
    if (text.len == 0) return;
    while (remaining > 0) : (remaining -= 1) {
        try tick(control);
        try out.append(text);
    }
}

/// reverse: characters in reverse order.
pub fn reverse(text: []const u8, out: *Out, control: Control) Error!void {
    if (text.len > out.bytes.len - out.len) return out.overflow();
    var at: usize = 0;
    const base = out.len;
    while (at < text.len) {
        try tick(control);
        // text_reverse's pg_mblen_range: a cut character is refused.
        const width = leadWidth(text[at]);
        if (width > text.len - at) return error.CharacterNotInRepertoire;
        const target = base + text.len - at - width;
        @memcpy(out.bytes[target..][0..width], text[at..][0..width]);
        at += width;
    }
    out.len = base + text.len;
}

/// lpad/rpad: pad with `fill` (cycled) or truncate to `length` characters.
pub fn pad(text: []const u8, length: i32, fill: []const u8, at_left: bool, out: *Out, control: Control) Error!void {
    var wanted: i64 = @max(length, 0);
    var keep: i64 = @intCast(try charLength(text, control));
    if (keep > wanted) keep = wanted;
    if (fill.len == 0) wanted = keep;
    const kept = text[0..try clip(text, keep, control)];
    if (!at_left) try out.append(kept);
    var missing = wanted - keep;
    var at: usize = 0;
    while (missing > 0) : (missing -= 1) {
        try tick(control);
        const width = widthAt(fill, at);
        try out.append(fill[at..][0..width]);
        at += width;
        if (at == fill.len) at = 0;
    }
    if (at_left) try out.append(kept);
}

fn member(set: []const u8, character: []const u8, control: Control) Error!bool {
    var at: usize = 0;
    while (at < set.len) {
        try tick(control);
        const width = widthAt(set, at);
        if (types.same(set[at..][0..width], character)) return true;
        at += width;
    }
    return false;
}

/// btrim/ltrim/rtrim: strip characters found in `set` (default one space).
pub fn trim(text: []const u8, set: []const u8, leading: bool, trailing: bool, control: Control) Error![]const u8 {
    if (text.len == 0 or set.len == 0) return text;
    var start: usize = 0;
    if (leading) {
        while (start < text.len) {
            const width = widthAt(text, start);
            if (!try member(set, text[start..][0..width], control)) break;
            start += width;
        }
    }
    var end = text.len;
    if (trailing) {
        // One forward pass: the start of the final run of set members.
        var run: ?usize = null;
        var at = start;
        while (at < text.len) {
            const width = widthAt(text, at);
            if (try member(set, text[at..][0..width], control)) {
                if (run == null) run = at;
            } else run = null;
            at += width;
        }
        end = run orelse text.len;
    }
    return text[start..end];
}

/// split_part: field 0 is 22023; negative fields count from the end.
pub fn splitPart(text: []const u8, separator: []const u8, field_in: i32, control: Control) Error![]const u8 {
    if (field_in == 0) return error.InvalidParameterValue;
    if (text.len == 0) return text;
    var field: i64 = field_in;
    if (separator.len == 0) return if (field == 1 or field == -1) text else text[0..0];
    const first = (try find(text, separator, 0, control)) orelse return if (field == 1 or field == -1) text else text[0..0];
    if (field < 0) {
        var fields: i64 = 2;
        var last = first;
        var at = first + separator.len;
        while (try find(text, separator, at, control)) |match| {
            fields += 1;
            last = match;
            at = match + separator.len;
        }
        if (field == -1) return text[last + separator.len ..];
        field += fields + 1;
        if (field <= 0) return text[0..0];
    }
    var start: usize = 0;
    var end: ?usize = first;
    while (field > 1) : (field -= 1) {
        const finish = end orelse return text[0..0];
        start = finish + separator.len;
        end = try find(text, separator, start, control);
    }
    return text[start .. end orelse text.len];
}

pub fn startsWith(text: []const u8, prefix: []const u8) bool {
    return prefix.len <= text.len and types.same(text[0..prefix.len], prefix);
}

/// ascii: the first character's code point (0 for empty text).
pub fn ascii(text: []const u8) error{CharacterNotInRepertoire}!i64 {
    if (text.len == 0) return 0;
    const lead = text[0];
    if (lead <= 127) return lead;
    var value: i64 = 0;
    var extra: usize = 0;
    if (lead >= 0xf0) {
        value = lead & 0x07;
        extra = 3;
    } else if (lead >= 0xe0) {
        value = lead & 0x0f;
        extra = 2;
    } else if (lead > 0xc0) {
        value = lead & 0x1f;
        extra = 1;
    } else return error.CharacterNotInRepertoire;
    // oracle_compat.c ascii(): every continuation byte present and one.
    if (extra >= text.len) return error.CharacterNotInRepertoire;
    for (1..extra + 1) |index| {
        if (text[index] & 0xc0 != 0x80) return error.CharacterNotInRepertoire;
        value = (value << 6) + (text[index] & 0x3f);
    }
    return value;
}

/// chr: a negative code is 22023; 0, code points above U+10FFFF and
/// surrogates are 54000.
pub fn chr(code: i64, out: *Out) Error!void {
    if (code < 0) return error.InvalidParameterValue;
    if (code == 0 or code > 0x10ffff or (code >= 0xd800 and code <= 0xdfff)) return error.ProgramLimitExceeded;
    const value: u32 = @intCast(code);
    if (value < 0x80) return out.byte(@intCast(value));
    if (value < 0x800) {
        try out.byte(@intCast(0xc0 | (value >> 6)));
    } else if (value < 0x10000) {
        try out.byte(@intCast(0xe0 | (value >> 12)));
        try out.byte(@intCast(0x80 | ((value >> 6) & 0x3f)));
    } else {
        try out.byte(@intCast(0xf0 | (value >> 18)));
        try out.byte(@intCast(0x80 | ((value >> 12) & 0x3f)));
        try out.byte(@intCast(0x80 | ((value >> 6) & 0x3f)));
    }
    try out.byte(@intCast(0x80 | (value & 0x3f)));
}

/// translate: each character found in `from` becomes the character at the
/// same index of `to`, or is deleted when `to` is shorter.
pub fn translate(text: []const u8, from: []const u8, to: []const u8, out: *Out, control: Control) Error!void {
    var at: usize = 0;
    while (at < text.len) {
        const width = widthAt(text, at);
        const character = text[at..][0..width];
        var index: usize = 0;
        var scan: usize = 0;
        var found = false;
        while (scan < from.len) {
            try tick(control);
            const step = widthAt(from, scan);
            if (types.same(from[scan..][0..step], character)) {
                found = true;
                break;
            }
            scan += step;
            index += 1;
        }
        if (!found) {
            try out.append(character);
        } else {
            var target: usize = 0;
            var skipped: usize = 0;
            while (skipped < index and target < to.len) : (skipped += 1) {
                try tick(control);
                target += widthAt(to, target);
            }
            if (target < to.len) try out.append(to[target..][0..widthAt(to, target)]);
        }
        at += width;
    }
}

/// text_overlay: a start below 1 is 22011; start + count overflowing int4
/// is 22003.
pub fn overlay(text: []const u8, placing: []const u8, start: i32, count: i32, out: *Out, control: Control) Error!void {
    if (start <= 0) return error.SubstringError;
    const after = @addWithOverflow(start, count);
    if (after[1] != 0) return error.NumericValueOutOfRange;
    try out.append(try substring(text, 1, start - 1, control));
    try out.append(placing);
    try out.append(try substring(text, after[0], null, control));
}

/// to_hex: two's-complement digits of an int4 or int8, lower case.
pub fn toHex(value: i64, bits: u7, out: *Out) Error!void {
    var magnitude: u64 = if (bits == 32) @as(u32, @bitCast(@as(i32, @truncate(value)))) else @bitCast(value);
    var digits: [16]u8 = undefined;
    var index: usize = digits.len;
    while (true) {
        index -= 1;
        digits[index] = "0123456789abcdef"[@intCast(magnitude & 15)];
        magnitude >>= 4;
        if (magnitude == 0) break;
    }
    try out.append(digits[index..]);
}
