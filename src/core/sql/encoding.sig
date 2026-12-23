//! Character set conversion (Layer 0, types lane): PostgreSQL's
//! pg_convert / pg_do_encoding_conversion for convert(), convert_to() and
//! convert_from(), and the verifiers they share with COPY ... ENCODING.
//!
//! Encodings are PostgreSQL's pg_enc IDs (catalog.encoding_names). The
//! server encoding is UTF8. Implemented here:
//!   - verification (pg_verify_mbstr) of UTF8, LATIN1..10 / WIN* / KOI8* /
//!     ISO_8859_* (single-byte: NUL refused), EUC_JP, EUC_CN, EUC_KR and
//!     SQL_ASCII (accepted as is);
//!   - LATIN1 <-> UTF8 (iso8859_1_to_utf8 / utf8_to_iso8859_1);
//!   - EUC_KR <-> UTF8 and EUC_JP <-> UTF8 (euc_kr_to_utf8 and friends),
//!     over PostgreSQL's radix maps decoded into encoding_maps.sig;
//!   - text that is plain ASCII converts unchanged between any two
//!     ASCII-compatible encodings with a default conversion, which is what
//!     every PostgreSQL conversion does with it.
//! Other non-ASCII conversions (the other table-driven ones) are refused with
//! 0A000 `conversion from X to Y is not supported`.
//!
//! Every function writes into caller storage: no allocation.
const std = @import("std");
const maps = @import("encoding_maps.sig");

pub const sql_ascii: u8 = 0;
pub const euc_jp: u8 = 1;
pub const euc_cn: u8 = 2;
pub const euc_kr: u8 = 3;
pub const euc_tw: u8 = 4;
pub const utf8: u8 = 6;
pub const mule_internal: u8 = 7;
pub const latin1: u8 = 8;
/// The first client-only encoding (SJIS and after): pg_enc's PG_SJIS.
const first_client_only: u8 = 35;
const encoding_count: u8 = 42;

/// Why a conversion stopped, with the offending bytes' place.
pub const Failure = struct {
    kind: Kind,
    /// The encoding the bad bytes are in (invalid) or come from
    /// (untranslatable).
    encoding: u8 = 0,
    /// The encoding an untranslatable character has no equivalent in.
    target: u8 = 0,
    at: usize = 0,
    len: usize = 0,

    pub const Kind = enum {
        /// report_invalid_encoding (22021).
        invalid,
        /// report_untranslatable_char (22P05).
        untranslatable,
        /// No default conversion between the encodings (42883).
        no_conversion,
        /// A conversion PostgreSQL has but this build does not (0A000).
        unsupported,
        /// The output does not fit the caller's storage.
        capacity,
    };
};

pub const Result = union(enum) {
    /// The converted bytes (the input itself when nothing changes).
    bytes: []const u8,
    failure: Failure,
};

fn singleByte(id: u8) bool {
    return id >= latin1 and id < first_client_only and id != utf8;
}

/// pg_encoding_mblen for the multibyte server encodings verified here.
fn mblen(id: u8, lead: u8) usize {
    if (lead < 0x80) return 1;
    return switch (id) {
        utf8 => if (lead & 0xe0 == 0xc0) 2 else if (lead & 0xf0 == 0xe0) 3 else if (lead & 0xf8 == 0xf0) 4 else 1,
        euc_jp => if (lead == 0x8f) 3 else 2,
        euc_tw => if (lead == 0x8e) 4 else 2,
        else => 2,
    };
}

/// pg_utf8_islegal over one character.
fn utf8Legal(bytes: []const u8) bool {
    switch (bytes.len) {
        1 => return bytes[0] < 0x80,
        2 => return bytes[0] >= 0xc2 and bytes[0] <= 0xdf and bytes[1] & 0xc0 == 0x80,
        3 => {
            const b = bytes[1];
            const second_ok = switch (bytes[0]) {
                0xe0 => b >= 0xa0 and b <= 0xbf,
                0xed => b >= 0x80 and b <= 0x9f,
                0xe1...0xec, 0xee, 0xef => b >= 0x80 and b <= 0xbf,
                else => false,
            };
            return second_ok and bytes[2] & 0xc0 == 0x80;
        },
        4 => {
            const b = bytes[1];
            const second_ok = switch (bytes[0]) {
                0xf0 => b >= 0x90 and b <= 0xbf,
                0xf4 => b >= 0x80 and b <= 0x8f,
                0xf1...0xf3 => b >= 0x80 and b <= 0xbf,
                else => false,
            };
            return second_ok and bytes[2] & 0xc0 == 0x80 and bytes[3] & 0xc0 == 0x80;
        },
        else => return false,
    }
}

/// The EUC multibyte character at the start of `bytes` (verifychar).
fn eucLegal(id: u8, bytes: []const u8) bool {
    const lead = bytes[0];
    const inRange = struct {
        fn f(b: u8) bool {
            return b >= 0xa1 and b <= 0xfe;
        }
    }.f;
    return switch (id) {
        euc_jp => switch (lead) {
            0x8e => bytes.len == 2 and bytes[1] >= 0xa1 and bytes[1] <= 0xdf,
            0x8f => bytes.len == 3 and inRange(bytes[1]) and inRange(bytes[2]),
            else => bytes.len == 2 and inRange(lead) and inRange(bytes[1]),
        },
        euc_tw => switch (lead) {
            0x8e => bytes.len == 4 and bytes[1] >= 0xa1 and bytes[1] <= 0xa7 and inRange(bytes[2]) and inRange(bytes[3]),
            else => bytes.len == 2 and inRange(lead) and inRange(bytes[1]),
        },
        else => bytes.len == 2 and inRange(lead) and inRange(bytes[1]),
    };
}

/// Whether the verifier of `id` is implemented here.
pub fn verifiable(id: u8) bool {
    return id == sql_ascii or id == utf8 or singleByte(id) or id == euc_jp or id == euc_cn or id == euc_kr or id == euc_tw;
}

/// pg_verify_mbstr(id, bytes): the first invalid character, if any.
/// SQL_ASCII accepts anything; an encoding without a verifier here only
/// refuses NUL.
pub fn verify(id: u8, bytes: []const u8) ?Failure {
    if (id == sql_ascii) return null;
    var at: usize = 0;
    while (at < bytes.len) {
        const lead = bytes[at];
        if (lead == 0) return .{ .kind = .invalid, .encoding = id, .at = at, .len = 1 };
        if (lead < 0x80 or singleByte(id) or !verifiable(id)) {
            at += 1;
            continue;
        }
        const want = mblen(id, lead);
        const have = @min(want, bytes.len - at);
        const char = bytes[at..][0..have];
        const legal = have == want and (if (id == utf8) utf8Legal(char) else eucLegal(id, char));
        if (!legal) return .{ .kind = .invalid, .encoding = id, .at = at, .len = have };
        at += want;
    }
    return null;
}

/// Whether PostgreSQL has a default conversion from `source` to `target`
/// (pg_conversion.dat's condefault pairs, by encoding family).
pub fn hasConversion(source: u8, target: u8) bool {
    if (source == target) return true;
    if (source == sql_ascii or target == sql_ascii) return true;
    if (source >= encoding_count or target >= encoding_count) return false;
    // UTF8 converts to and from every encoding but MULE_INTERNAL.
    if (source == utf8 or target == utf8) return source != mule_internal and target != mule_internal;
    const families = [_][]const u8{
        // Cyrillic: KOI8R, WIN1251, WIN866, ISO_8859_5 and MULE_INTERNAL.
        &.{ 22, 23, 20, 25, 7 },
        // EUC_JP, SJIS, MULE_INTERNAL.
        &.{ 1, 35, 7 },
        // EUC_TW, BIG5, MULE_INTERNAL.
        &.{ 4, 36, 7 },
        // LATIN2, WIN1250, MULE_INTERNAL.
        &.{ 9, 29, 7 },
        // EUC_JIS_2004, SHIFT_JIS_2004.
        &.{ 5, 41 },
        // EUC_CN / EUC_KR / LATIN1 / LATIN3 / LATIN4 with MULE_INTERNAL.
        &.{ 2, 7 }, &.{ 3, 7 }, &.{ 8, 7 }, &.{ 10, 7 }, &.{ 11, 7 },
    };
    for (families) |family| {
        const has_source = std.mem.indexOfScalar(u8, family, source) != null;
        const has_target = std.mem.indexOfScalar(u8, family, target) != null;
        if (has_source and has_target) return true;
    }
    return false;
}

fn ascii(bytes: []const u8) bool {
    for (bytes) |byte| if (byte >= 0x80) return false;
    return true;
}

/// pg_convert: `bytes` in `source` to `target`, into `out` when they
/// change. Equal encodings only verify; SQL_ASCII on either side passes
/// the bytes (verified as `target` when that is the one that is not).
pub fn convert(source: u8, target: u8, bytes: []const u8, out: []u8) Result {
    if (source == target) {
        if (verify(source, bytes)) |failure| return .{ .failure = failure };
        return .{ .bytes = bytes };
    }
    if (target == sql_ascii) return .{ .bytes = bytes };
    if (source == sql_ascii) {
        if (verify(target, bytes)) |failure| return .{ .failure = failure };
        return .{ .bytes = bytes };
    }
    if (!hasConversion(source, target)) return .{ .failure = .{ .kind = .no_conversion, .encoding = source, .target = target } };
    if (source == latin1 and target == utf8) return latin1ToUtf8(bytes, out);
    if (source == utf8 and target == latin1) return utf8ToLatin1(bytes, out);
    if (target == utf8) if (tableMaps(source)) |table| return localToUtf8(source, table, bytes, out);
    if (source == utf8) if (tableMaps(target)) |table| return utf8ToLocal(target, table, bytes, out);
    // Every conversion verifies its input first; plain ASCII is unchanged.
    if (verify(source, bytes)) |failure| return .{ .failure = failure };
    if (ascii(bytes)) return .{ .bytes = bytes };
    return .{ .failure = .{ .kind = .unsupported, .encoding = source, .target = target } };
}

/// The map pair of a table-driven conversion with UTF8 (encoding_maps.sig).
const Maps = struct { to_codes: []const u16, to_cps: []const u16, from_cps: []const u16, from_codes: []const u16 };

fn tableMaps(id: u8) ?Maps {
    return switch (id) {
        euc_kr => .{ .to_codes = &maps.euc_kr_to_codes, .to_cps = &maps.euc_kr_to_cps, .from_cps = &maps.euc_kr_from_cps, .from_codes = &maps.euc_kr_from_codes },
        euc_jp => .{ .to_codes = &maps.euc_jp_to_codes, .to_cps = &maps.euc_jp_to_cps, .from_cps = &maps.euc_jp_from_cps, .from_codes = &maps.euc_jp_from_codes },
        else => null,
    };
}

fn put(out: []u8, used: *usize, piece: []const u8) bool {
    if (used.* + piece.len > out.len) return false;
    @memcpy(out[used.*..][0..piece.len], piece);
    used.* += piece.len;
    return true;
}

/// LocalToUtf (conv.c) over a radix map: ASCII is copied, each multibyte
/// character is verified (pg_encoding_verifymbchar) and mapped; the first
/// NUL or invalid character is report_invalid_encoding, the first one
/// without a mapping report_untranslatable_char.
fn localToUtf8(id: u8, table: Maps, bytes: []const u8, out: []u8) Result {
    var used: usize = 0;
    var at: usize = 0;
    while (at < bytes.len) {
        const lead = bytes[at];
        if (lead == 0) return .{ .failure = .{ .kind = .invalid, .encoding = id, .at = at, .len = 1 } };
        if (lead < 0x80) {
            if (!put(out, &used, bytes[at..][0..1])) return .{ .failure = .{ .kind = .capacity } };
            at += 1;
            continue;
        }
        const want = mblen(id, lead);
        const have = @min(want, bytes.len - at);
        const char = bytes[at..][0..have];
        if (have != want or !eucLegal(id, char)) return .{ .failure = .{ .kind = .invalid, .encoding = id, .at = at, .len = have } };
        const cp = maps.lookup(table.to_codes, table.to_cps, maps.pack(char)) orelse
            return .{ .failure = .{ .kind = .untranslatable, .encoding = id, .target = utf8, .at = at, .len = want } };
        var buffer: [4]u8 = undefined;
        const width = std.unicode.utf8Encode(cp, &buffer) catch unreachable;
        if (!put(out, &used, buffer[0..width])) return .{ .failure = .{ .kind = .capacity } };
        at += want;
    }
    return .{ .bytes = out[0..used] };
}

/// UtfToLocal (conv.c) over a radix map: ASCII is copied, each other
/// character must be legal UTF8 (report_invalid_encoding) and mapped
/// (report_untranslatable_char).
fn utf8ToLocal(id: u8, table: Maps, bytes: []const u8, out: []u8) Result {
    var used: usize = 0;
    var at: usize = 0;
    while (at < bytes.len) {
        const lead = bytes[at];
        if (lead == 0) return .{ .failure = .{ .kind = .invalid, .encoding = utf8, .at = at, .len = 1 } };
        const want = mblen(utf8, lead);
        const have = @min(want, bytes.len - at);
        const char = bytes[at..][0..have];
        if (have != want or !utf8Legal(char)) return .{ .failure = .{ .kind = .invalid, .encoding = utf8, .at = at, .len = have } };
        if (want == 1) {
            if (!put(out, &used, char)) return .{ .failure = .{ .kind = .capacity } };
            at += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(char) catch unreachable;
        const code = maps.lookup(table.from_cps, table.from_codes, cp) orelse
            return .{ .failure = .{ .kind = .untranslatable, .encoding = utf8, .target = id, .at = at, .len = want } };
        // Packed SS3 codes (below 0x8e00) are 0x8f and a row and cell.
        const encoded: [3]u8 = if (code < 0x8e00) .{ 0x8f, @intCast(0xa1 + code / 94), @intCast(0xa1 + code % 94) } else .{ @intCast(code >> 8), @truncate(code), 0 };
        if (!put(out, &used, encoded[0..if (code < 0x8e00) 3 else 2])) return .{ .failure = .{ .kind = .capacity } };
        at += want;
    }
    return .{ .bytes = out[0..used] };
}

/// iso8859_1_to_utf8: each byte is its code point; NUL is invalid LATIN1.
fn latin1ToUtf8(bytes: []const u8, out: []u8) Result {
    var used: usize = 0;
    for (bytes, 0..) |byte, at| {
        if (byte == 0) return .{ .failure = .{ .kind = .invalid, .encoding = latin1, .at = at, .len = 1 } };
        if (byte < 0x80) {
            if (used + 1 > out.len) return .{ .failure = .{ .kind = .capacity } };
            out[used] = byte;
            used += 1;
        } else {
            if (used + 2 > out.len) return .{ .failure = .{ .kind = .capacity } };
            out[used] = 0xc0 | (byte >> 6);
            out[used + 1] = 0x80 | (byte & 0x3f);
            used += 2;
        }
    }
    return .{ .bytes = out[0..used] };
}

/// utf8_to_iso8859_1: code points above U+00FF have no LATIN1 equivalent.
fn utf8ToLatin1(bytes: []const u8, out: []u8) Result {
    var used: usize = 0;
    var at: usize = 0;
    while (at < bytes.len) {
        const lead = bytes[at];
        if (lead == 0) return .{ .failure = .{ .kind = .invalid, .encoding = utf8, .at = at, .len = 1 } };
        const want = mblen(utf8, lead);
        const have = @min(want, bytes.len - at);
        if (have != want or !utf8Legal(bytes[at..][0..have])) return .{ .failure = .{ .kind = .invalid, .encoding = utf8, .at = at, .len = have } };
        if (used + 1 > out.len) return .{ .failure = .{ .kind = .capacity } };
        if (want == 1) {
            out[used] = lead;
        } else if (want == 2 and lead <= 0xc3) {
            out[used] = ((lead & 0x1f) << 6) | (bytes[at + 1] & 0x3f);
        } else return .{ .failure = .{ .kind = .untranslatable, .encoding = utf8, .target = latin1, .at = at, .len = want } };
        used += 1;
        at += want;
    }
    return .{ .bytes = out[0..used] };
}

/// "0xc3 0x28": the bytes of a failure as report_invalid_encoding and
/// report_untranslatable_char print them.
pub fn byteList(bytes: []const u8, buffer: []u8) []const u8 {
    var used: usize = 0;
    for (bytes, 0..) |byte, index| {
        const piece = std.fmt.bufPrint(buffer[used..], "{s}0x{x:0>2}", .{ if (index == 0) "" else " ", byte }) catch break;
        used += piece.len;
    }
    return buffer[0..used];
}

test "LATIN1 round trip and failures" {
    var out: [16]u8 = undefined;
    const up = convert(latin1, utf8, "a\xe9", &out);
    try std.testing.expectEqualStrings("a\xc3\xa9", up.bytes);
    var back: [16]u8 = undefined;
    try std.testing.expectEqualStrings("a\xe9", convert(utf8, latin1, "a\xc3\xa9", &back).bytes);
    try std.testing.expect(convert(utf8, latin1, "\xe2\x82\xac", &back).failure.kind == .untranslatable);
    try std.testing.expect(convert(utf8, utf8, "\xc3\x28", &back).failure.kind == .invalid);
    try std.testing.expect(convert(latin1, 9, "x", &back).failure.kind == .no_conversion);
    try std.testing.expectEqualStrings("ABC", convert(euc_jp, utf8, "ABC", &back).bytes);
}

test "EUC_KR and EUC_JP through the maps" {
    var out: [32]u8 = undefined;
    try std.testing.expectEqualStrings("a\u{c218}\u{d559}", convert(euc_kr, utf8, "a\xbc\xf6\xc7\xd0", &out).bytes);
    try std.testing.expectEqualStrings("\xbc\xf6\xc7\xd0", convert(utf8, euc_kr, "\u{c218}\u{d559}", &out).bytes);
    try std.testing.expectEqualStrings("\u{3042}\u{ff71}", convert(euc_jp, utf8, "\xa4\xa2\x8e\xb1", &out).bytes);
    try std.testing.expectEqualStrings("\xa4\xa2\x8e\xb1", convert(utf8, euc_jp, "\u{3042}\u{ff71}", &out).bytes);
    try std.testing.expect(convert(utf8, euc_kr, "\u{3042}x\u{1f600}", &out).failure.at == 4);
}
