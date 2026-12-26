//! Collations (Layer 0): the built-in collations, the locales CREATE
//! COLLATION accepts and PostgreSQL's collation derivation state
//! (parse_collate.c), conformance lane B11 (text, then wave 6 collations).
//!
//! Every collation this engine supports orders text by code point (bytes of
//! UTF-8): "C" and "POSIX" (memcmp), the libc C.UTF-8 family (glibc 2.35+
//! sorts it by code point) and the builtin provider's "C" locale. They are
//! all deterministic, so equality is byte equality everywhere. What differs
//! is the character classification (ctype): "C", "POSIX", ucs_basic and
//! builtin "C" collations are ASCII-only (PostgreSQL's C ctype: upper,
//! lower, initcap, ILIKE and regular-expression classes leave non-ASCII
//! characters alone), while the database default and the libc C.UTF-8
//! family use glibc's C.UTF-8 tables (unicode_case.sig).
//!
//! Built-in collations of the reference cluster (PostgreSQL 18.7, database
//! locale C.UTF-8 under libc) that need other data are refused with 0A000:
//! pg_c_utf8 and pg_unicode_fast (the builtin provider's Unicode case
//! mapping and classes differ from glibc's) and the ICU collations
//! ("unicode" and the imported ones). CREATE COLLATION refuses the ICU
//! provider and the builtin C.UTF-8 / PG_UNICODE_FAST locales the same way.
//!
//! Derivation follows parse_collate.c: every expression node carries a
//! collation OID and a strength (none < implicit < conflict < explicit). A
//! COLLATE clause is explicit; a column, a constant or a collatable result
//! without collatable inputs is implicit (its column's or type's
//! collation); a non-default implicit collation beats "default", two
//! different non-default implicit collations conflict (raised only where a
//! collation is needed: 42P21 for ORDER BY / GROUP BY / DISTINCT targets and
//! set operations, 42P22 at run time for comparisons and ctype functions),
//! and two different explicit collations are 42P21 at once.
const types = @import("types.sig");

/// Derivation strength (parse_collate.c CollateStrength, in its order) plus
/// the unresolved forms of a COLLATE clause.
pub const State = enum(u8) {
    none = 0,
    implicit = 1,
    conflict = 2,
    explicit = 3,
    /// A COLLATE clause naming a collation the binder resolves through
    /// the catalog: `collation` is the Pool.collation_names slot.
    pending = 4,
    /// A COLLATE clause naming a built-in collation this engine cannot
    /// honour (0A000).
    unsupported = 5,
};

/// The character classification an expression's input collation selects.
pub const Ctype = enum(u8) {
    /// glibc C.UTF-8 (the database default and the libc C.UTF-8 family).
    utf8 = 0,
    /// ASCII-only ("C", "POSIX", ucs_basic, builtin "C").
    c = 1,
    /// Conflicting implicit collations: a function that needs one raises
    /// 42P22 when it runs.
    indeterminate = 2,
    /// The builtin provider's C.UTF-8 (pg_c_utf8): code point order,
    /// Unicode simple case mapping and folding, POSIX-compatible classes.
    builtin_utf8 = 3,
    /// The builtin provider's PG_UNICODE_FAST (pg_unicode_fast): code
    /// point order, Unicode full case mapping, title case and full case
    /// folding, Unicode (not POSIX-compatible) classes.
    unicode_fast = 4,
};

pub const none_oid: u32 = 0;
pub const default_oid: u32 = 100;
pub const c_oid: u32 = 950;
pub const posix_oid: u32 = 951;
pub const ucs_basic_oid: u32 = 962;
pub const c_utf8_oid: u32 = 12359;
/// pg_c_utf8: the builtin provider's C.UTF-8 locale (pg_collation.dat).
pub const pg_c_utf8_oid: u32 = 811;
/// pg_unicode_fast: the builtin provider's PG_UNICODE_FAST locale.
pub const pg_unicode_fast_oid: u32 = 812;
/// User collations take OIDs from here (catalog_objects.first_oid).
pub const first_user_oid: u32 = 16384;
/// Node.collation of a collatable value without a collation (strength
/// none): a derived column whose inputs conflicted (InvalidOid), which a
/// sort cannot compare (42P22).
pub const no_collation: u32 = 0xffff_fffe;

/// Supported built-in collations (pg_collation.dat plus the libc C.utf8
/// row initdb imports on the reference cluster), as parallel arrays.
pub const oids = [_]u32{ 100, 950, 951, 962, 12359, 811, 812 };
pub const names = [_][]const u8{ "default", "C", "POSIX", "ucs_basic", "C.utf8", "pg_c_utf8", "pg_unicode_fast" };
/// generate_collation_name spellings (quote_identifier).
pub const sql_names = [_][]const u8{ "\"default\"", "\"C\"", "\"POSIX\"", "ucs_basic", "\"C.utf8\"", "pg_c_utf8", "pg_unicode_fast" };
pub const builtin_ctypes = [_]Ctype{ .utf8, .c, .c, .c, .utf8, .builtin_utf8, .unicode_fast };
/// pg_collation.collprovider, collencoding, collcollate / collctype (libc
/// only), colllocale (builtin only) and collversion.
pub const builtin_providers = [_]u8{ 'd', 'c', 'c', 'b', 'c', 'b', 'b' };
pub const builtin_encodings = [_]i32{ -1, -1, -1, 6, 6, 6, 6 };
pub const builtin_libc = [_][]const u8{ "", "C", "POSIX", "", "C.utf8", "", "" };
pub const builtin_locales = [_][]const u8{ "", "", "", "C", "", "C.UTF-8", "PG_UNICODE_FAST" };
pub const builtin_versions = [_][]const u8{ "", "", "", "1", "", "1", "1" };

/// Built-in collations of PostgreSQL 18 that are not supported here (ICU).
const foreign = [_][]const u8{"unicode"};


/// The index of a supported built-in collation OID.
pub fn builtinIndex(oid: u32) ?usize {
    for (oids, 0..) |candidate, index| if (candidate == oid) return index;
    return null;
}

/// The OID of a supported built-in collation name (exact match).
pub fn builtinByName(name: []const u8) ?u32 {
    for (names, oids) |candidate, oid| if (types.same(candidate, name)) return oid;
    return null;
}

/// A PostgreSQL 18 built-in collation this engine refuses (0A000).
pub fn foreignBuiltin(name: []const u8) bool {
    for (foreign) |candidate| if (types.same(candidate, name)) return true;
    return false;
}

/// A built-in (pinned) collation: pg_catalog's, never a user's.
pub fn builtin(oid: u32) bool {
    return oid != 0 and oid < first_user_oid;
}

/// The ctype of a built-in collation OID (user OIDs: the catalog decides).
pub fn builtinCtype(oid: u32) Ctype {
    const index = builtinIndex(oid) orelse return .utf8;
    return builtin_ctypes[index];
}

/// The collname of a built-in collation OID ("" when unknown).
pub fn nameOfOid(oid: u32) []const u8 {
    const index = builtinIndex(oid) orelse return "";
    return names[index];
}

/// A column collation a table definition may store: a supported built-in
/// collation other than the database default, or a user collation (its
/// existence is the catalog's to check).
pub fn storedOid(oid: u32) bool {
    if (oid >= first_user_oid and oid < no_collation) return true;
    for (oids[1..]) |candidate| if (candidate == oid) return true;
    return false;
}

/// Types with a collation (typcollation != 0): the string types, name
/// ("C"), and arrays of them. Unknown literals take one when resolved.
pub fn collatable(ty: types.Type) bool {
    const base = types.elementType(ty) orelse ty;
    return switch (base) {
        .text, .varchar, .bpchar, .name, .unknown => true,
        else => false,
    };
}

/// The implicit catalog collation of a stored SQL type and its array type.
pub fn typeCollation(ty: types.Type) u32 {
    return switch (types.elementType(ty) orelse ty) {
        .name => c_oid,
        .text, .varchar, .bpchar => default_oid,
        // An untyped literal has none until it is resolved (unknown's
        // typcollation is 0).
        else => 0,
    };
}

/// merge_collation_state: folds one input's (collation, strength) into the
/// running state. Two different explicit collations are 42P21.
pub const Merge = struct {
    oid: u32 = 0,
    state: State = .none,
    /// An input was collatable but had no collation (a derived column
    /// whose inputs conflicted): with nothing else, the result has none.
    missing: bool = false,

    pub fn add(self: *Merge, oid: u32, state: State) types.Error!void {
        const rank = @intFromEnum(state);
        if (rank > @intFromEnum(State.explicit)) return;
        if (rank > @intFromEnum(self.state)) {
            self.oid = oid;
            self.state = state;
            return;
        }
        if (state != self.state) return;
        switch (state) {
            .implicit => if (oid != self.oid) {
                if (self.oid == default_oid) {
                    self.oid = oid;
                } else if (oid != default_oid) self.state = .conflict;
            },
            .explicit => if (oid != self.oid) return error.CollationMismatch,
            else => {},
        }
    }
};

// ---- CREATE COLLATION locales of the reference cluster ----------------------

/// glibc's version string of the reference cluster (collversion of libc
/// collations other than C / POSIX / C.*).
pub const glibc_version = "2.39";
/// The builtin provider's collversion.
pub const builtin_version = "1";

/// What a libc locale name denotes on the reference cluster (whose only
/// system locales are C, POSIX and C.utf8), or null when newlocale fails
/// there (22023). "C" and "POSIX" are the C locale; "" is the server's
/// environment (C.UTF-8); anything else is language "C" with an optional
/// territory and modifier and a codeset that is UTF-8 (glibc normalizes it
/// to utf8 to find C.utf8 and then compares it with the locale's codeset
/// through its aliases UTF-8 and UTF8, any case).
pub fn libcLocale(name: []const u8) ?Ctype {
    if (types.same(name, "C") or types.same(name, "POSIX")) return .c;
    if (name.len == 0) return .utf8;
    for (name) |byte| if (byte == '/' or byte == 0) return null;
    // language [_territory] [.codeset] [@modifier]
    var end: usize = 0;
    while (end < name.len and name[end] != '_' and name[end] != '.' and name[end] != '@') end += 1;
    if (!types.same(name[0..end], "C")) return null;
    var at = end;
    if (at < name.len and name[at] == '_') {
        at += 1;
        while (at < name.len and name[at] != '.' and name[at] != '@') at += 1;
    }
    if (at >= name.len or name[at] != '.') return null;
    at += 1;
    const start = at;
    while (at < name.len and name[at] != '@') at += 1;
    const codeset = name[start..at];
    if (!types.keyword(codeset, "utf-8") and !types.keyword(codeset, "utf8")) return null;
    return .utf8;
}

/// get_collation_actual_version for a libc collation: none for C, POSIX
/// and C.* (case-insensitively), else glibc's version.
pub fn libcVersion(collate: []const u8) ?[]const u8 {
    if (types.keyword(collate, "c")) return null;
    if (collate.len >= 2 and (collate[0] == 'c' or collate[0] == 'C') and collate[1] == '.') return null;
    if (collate.len >= 5 and types.keyword(collate[0..5], "posix")) return null;
    return glibc_version;
}

/// builtin_validate_locale: "C", "C.UTF-8" (or "C.UTF8", stored as
/// "C.UTF-8") or "PG_UNICODE_FAST" (exact). C.UTF-8 is pg_c_utf8: code
/// point order and Unicode simple case mapping; PG_UNICODE_FAST is
/// pg_unicode_fast: code point order and Unicode full case mapping
/// (unicode_full_case.sig).
pub const BuiltinLocale = enum { invalid, c, c_utf8, unicode_fast };

pub fn builtinLocale(name: []const u8) BuiltinLocale {
    if (types.same(name, "C")) return .c;
    if (types.same(name, "C.UTF-8") or types.same(name, "C.UTF8")) return .c_utf8;
    if (types.same(name, "PG_UNICODE_FAST")) return .unicode_fast;
    return .invalid;
}

/// collencoding of a builtin-provider collation: -1 for "C", else UTF8.
pub fn builtinEncoding(locale: []const u8) i32 {
    return if (types.same(locale, "C")) -1 else 6;
}

/// PostgreSQL's defGetBoolean over a CREATE COLLATION option value: a word
/// or string true / false / on / off (any case), or the integers 0 / 1.
pub fn optionBoolean(word: []const u8) ?bool {
    if (types.keyword(word, "true") or types.keyword(word, "on")) return true;
    if (types.keyword(word, "false") or types.keyword(word, "off")) return false;
    return null;
}

// ---- user collation catalog payload -----------------------------------------

/// catalog_objects kind 111 (collation): `flags` packs the provider (bits
/// 0-1: 1 libc, 2 builtin), the deterministic bit (2, always set), the
/// "any encoding" bit (3: collencoding -1, else UTF8) and the ctype (bits
/// 8-15). The text is four segments, each a length byte (0xff: NULL) and
/// its bytes: collcollate, collctype, colllocale, collversion.
pub const flag_libc: u32 = 1;
pub const flag_builtin: u32 = 2;
pub const flag_deterministic: u32 = 4;
pub const flag_any_encoding: u32 = 8;
pub const segment_null: u8 = 0xff;
/// The longest locale or version string a user collation stores.
pub const segment_bytes: usize = 254;

pub fn packFlags(provider_builtin: bool, any_encoding: bool, ctype: Ctype) u32 {
    return (if (provider_builtin) flag_builtin else flag_libc) | flag_deterministic |
        (if (any_encoding) flag_any_encoding else 0) | (@as(u32, @intFromEnum(ctype)) << 8);
}

pub fn flagsCtype(flags: u32) Ctype {
    const stored = (flags >> 8) & 0xff;
    if (stored == @intFromEnum(Ctype.c)) return .c;
    if (stored == @intFromEnum(Ctype.builtin_utf8)) return .builtin_utf8;
    if (stored == @intFromEnum(Ctype.unicode_fast)) return .unicode_fast;
    return .utf8;
}

/// Segment `index` (0 collcollate, 1 collctype, 2 colllocale, 3
/// collversion) of a validated payload; null for NULL.
pub fn segment(text: []const u8, index: usize) ?[]const u8 {
    var at: usize = 0;
    var current: usize = 0;
    while (at < text.len) {
        const len = text[at];
        at += 1;
        const size: usize = if (len == segment_null) 0 else len;
        if (current == index) return if (len == segment_null) null else text[at..][0..size];
        at += size;
        current += 1;
    }
    return null;
}

/// Writes the four segments into `out`; the payload length, or null when
/// `out` is too small.
pub fn encodeSegments(out: []u8, values: [4]?[]const u8) ?usize {
    var at: usize = 0;
    for (values) |item| {
        if (item) |bytes| {
            if (bytes.len > segment_bytes or bytes.len + 1 > out.len - at) return null;
            out[at] = @intCast(bytes.len);
            @memcpy(out[at + 1 ..][0..bytes.len], bytes);
            at += 1 + bytes.len;
        } else {
            if (at == out.len) return null;
            out[at] = segment_null;
            at += 1;
        }
    }
    return at;
}

/// Validates a decoded payload against its flags: four segments, no NUL
/// bytes, and the locales and ctype a CREATE COLLATION could have stored.
pub fn validPayload(flags: u32, text: []const u8) bool {
    if (flags & ~@as(u32, 0xff0f) != 0 or flags & flag_deterministic == 0) return false;
    const provider = flags & 3;
    if (provider != flag_libc and provider != flag_builtin) return false;
    switch ((flags >> 8) & 0xff) {
        @intFromEnum(Ctype.utf8), @intFromEnum(Ctype.c), @intFromEnum(Ctype.builtin_utf8), @intFromEnum(Ctype.unicode_fast) => {},
        else => return false,
    }
    var at: usize = 0;
    var count: usize = 0;
    while (at < text.len) : (count += 1) {
        if (count == 4) return false;
        const len = text[at];
        at += 1;
        if (len == segment_null) continue;
        if (len > segment_bytes or len > text.len - at) return false;
        for (text[at..][0..len]) |byte| if (byte == 0) return false;
        at += len;
    }
    if (count != 4) return false;
    const collate = segment(text, 0);
    const ctype_name = segment(text, 1);
    const locale = segment(text, 2);
    const ctype = flagsCtype(flags);
    if (provider == flag_libc) {
        const c = collate orelse return false;
        const t = ctype_name orelse return false;
        if (locale != null) return false;
        if (libcLocale(c) == null) return false;
        const kind = libcLocale(t) orelse return false;
        return kind == ctype;
    }
    if (collate != null or ctype_name != null) return false;
    const l = locale orelse return false;
    return switch (builtinLocale(l)) {
        .c => ctype == .c,
        .c_utf8 => ctype == .builtin_utf8 and types.same(l, "C.UTF-8"),
        .unicode_fast => ctype == .unicode_fast,

        else => false,
    };

}

/// quote_identifier into `out` (at least 2 * name.len + 2 bytes): unquoted
/// when the name is lower-case letters, digits and underscores not starting
/// with a digit and not a reserved word.
pub fn quoteName(name: []const u8, out: []u8) usize {
    const lexer = @import("lexer.sig");
    var safe = name.len != 0 and !types.digit(name[0]) and !lexer.reserved(lexer.classify(name));
    for (name) |byte| {
        if (!((byte >= 'a' and byte <= 'z') or types.digit(byte) or byte == '_')) safe = false;
    }
    if (safe) {
        @memcpy(out[0..name.len], name);
        return name.len;
    }
    var at: usize = 1;
    out[0] = '"';
    for (name) |byte| {
        out[at] = byte;
        at += 1;
        if (byte == '"') {
            out[at] = '"';
            at += 1;
        }
    }
    out[at] = '"';
    return at + 1;
}
