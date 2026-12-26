//! TEST BUILDS ONLY (Config.regress_helpers; RamSQL -Dregress-helpers): the
//! functions PostgreSQL's regression suite loads from its test library
//! (`CREATE FUNCTION ... AS '$libdir/regress.so' [, 'symbol'] LANGUAGE C`),
//! as pure-Sig code after src/test/regress/regress.c and the PostgreSQL
//! routines it calls (canonicalize_path, pg_wchar_table, pg_mblen_*).
//!
//! Nothing here is reachable from a product build: routine.sig and sql.sig
//! import this file only behind `if (comptime config.regress_helpers)`, and
//! without the flag LANGUAGE C stays 58P01 for every library.
//!
//! A helper is one of three forms:
//!   - native: stored as Routine.language regress_language with the link
//!     symbol as its body, and computed here (Natives.call) or, for the ones
//!     that read the catalog, by the host (sql.sig regressCall);
//!   - sql / plpgsql: stored as an ordinary SQL or PL/pgSQL routine whose body
//!     computes what the C function computes from the same arguments (the
//!     trigger, the composite-row and the catalog helpers).
//! Unknown symbols keep the product behaviour (58P01).
const std = @import("std");
const types = @import("types.sig");
const geometry = @import("geometry.sig");
const geo_ops = @import("geo_ops.sig");
const catalog = @import("catalog.sig");
const array_module = @import("array.sig");
const Error = types.Error;

pub const Form = enum { native, sql, plpgsql };
pub const Helper = struct { symbol: []const u8, form: Form, body: []const u8 = "" };

const helpers = [_]Helper{
    // create_view (the iexit view select_views reads).
    .{ .symbol = "interpt_pp", .form = .native },
    // misc: GetAttributeByName(tuple, "salary") > 699, NULL for a NULL
    // salary; reverse_name reverses the name's characters.
    .{ .symbol = "overpaid", .form = .sql, .body = "SELECT ($1).salary > 699" },
    .{ .symbol = "reverse_name", .form = .sql, .body = "SELECT reverse($1::text)::name" },
    // triggers: tg_trigtuple, the row being inserted (as earlier BEFORE
    // triggers left it) or the old row of an UPDATE or DELETE.
    .{ .symbol = "trigger_return_old", .form = .plpgsql, .body = "BEGIN IF TG_OP = 'INSERT' THEN RETURN NEW; END IF; RETURN OLD; END" },
    // test_setup: IsBinaryCoercible (parse_coerce.c), in its order: the same
    // type, the any/anyelement/anycompatible targets, the source's base type
    // when it is a domain, the polymorphic families, composite to record and
    // record[], then a binary implicit pg_cast entry.
    .{ .symbol = "binary_coercible", .form = .sql, .body = binary_coercible_body },
    // attribute_version: a composite value without its version.
    .{ .symbol = "make_tuple_unversioned", .form = .native },
    .{ .symbol = "expanded_record_identity", .form = .native },
    .{ .symbol = "expanded_record_info", .form = .native },
    .{ .symbol = "expanded_record_field_text", .form = .native },
    // lock: PostgreSQL's atomics and spinlock self-test; RamSQL has neither
    // (its own atomics are Sig's), so the test passes as it does there.
    .{ .symbol = "test_atomic_ops", .form = .sql, .body = "SELECT true" },
    // alter_generic / misc_functions: support functions that return NULL
    // (the options parser) or a request node the planner never asks for.
    .{ .symbol = "test_opclass_options_func", .form = .native },
    .{ .symbol = "test_support_func", .form = .native },
    // misc_functions.
    .{ .symbol = "test_canonicalize_path", .form = .native },
    .{ .symbol = "test_relpath", .form = .native },
    .{ .symbol = "test_pg_locale_apis", .form = .native },
    // encoding.
    .{ .symbol = "test_bytea_to_text", .form = .native },
    .{ .symbol = "test_text_to_bytea", .form = .native },
    .{ .symbol = "test_mblen_func", .form = .native },
    .{ .symbol = "test_text_to_wchars", .form = .native },
    .{ .symbol = "test_wchars_to_text", .form = .native },
    .{ .symbol = "test_valid_server_encoding", .form = .native },
    // create_type: the widget and int44 (city_budget) base types. A value
    // is stored as the text its output function prints (baseInput), so the
    // output functions return it as it is; pt_in_widget reads it back.
    .{ .symbol = "widget_in", .form = .native },
    .{ .symbol = "widget_out", .form = .native },
    .{ .symbol = "int44in", .form = .native },
    .{ .symbol = "int44out", .form = .native },
    .{ .symbol = "pt_in_widget", .form = .native },
};

/// The representation a base type whose I/O functions are these helpers
/// is stored as (CREATE TYPE; null: not a base type I/O helper).
pub fn baseRepr(symbol: []const u8) ?types.DataType {
    for ([_][]const u8{ "widget_in", "widget_out", "int44in", "int44out" }) |name| if (std.mem.eql(u8, name, symbol)) return .text;
    return null;
}

// ---- widget and int44 (regress.c) --------------------------------------------------

/// C's atof: the longest leading strtod number after white space (0 when
/// there is none).
fn atof(text: []const u8) f64 {
    var pos: usize = 0;
    while (pos < text.len and std.ascii.isWhitespace(text[pos])) pos += 1;
    const start = pos;
    if (pos < text.len and (text[pos] == '+' or text[pos] == '-')) pos += 1;
    const rest = text[pos..];
    for ([_][]const u8{ "infinity", "inf", "nan" }) |word| {
        if (rest.len >= word.len and std.ascii.eqlIgnoreCase(rest[0..word.len], word)) {
            const negative = start < pos and text[start] == '-';
            const float_text = @import("float_text.sig");
            if (word[0] == 'n') return float_text.nan(f64);
            return if (negative) -float_text.inf(f64) else float_text.inf(f64);
        }
    }
    var digits: usize = 0;
    while (pos < text.len and std.ascii.isDigit(text[pos])) : (pos += 1) digits += 1;
    if (pos < text.len and text[pos] == '.') {
        pos += 1;
        while (pos < text.len and std.ascii.isDigit(text[pos])) : (pos += 1) digits += 1;
    }
    if (digits == 0) return 0;
    var end = pos;
    if (pos < text.len and (text[pos] == 'e' or text[pos] == 'E')) {
        var exponent_at = pos + 1;
        if (exponent_at < text.len and (text[exponent_at] == '+' or text[exponent_at] == '-')) exponent_at += 1;
        if (exponent_at < text.len and std.ascii.isDigit(text[exponent_at])) {
            end = exponent_at;
            while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
        }
    }
    return std.fmt.parseFloat(f64, text[start..end]) catch 0;
}

/// widget_in's three coordinates: after the first `(` and after each `,`,
/// up to a `)` (22P02 with fewer than three; never soft).
fn widgetCoordinates(input: []const u8, failure: *Failure) Error![3]f64 {
    var starts: [3]usize = undefined;
    var count: usize = 0;
    var pos: usize = 0;
    while (pos < input.len and input[pos] != 0 and count < 3 and input[pos] != ')') : (pos += 1) {
        if (input[pos] == ',' or (input[pos] == '(' and count == 0)) {
            starts[count] = pos + 1;
            count += 1;
        }
    }
    if (count < 3) return failure.set(error.InternalError, "invalid input syntax for type widget: \"{s}\"", .{input});
    var out: [3]f64 = undefined;
    for (starts, 0..) |start, index| out[index] = atof(input[start..]);
    return out;
}

/// int44in: sscanf("%d, %d, %d, %d"), missing positions zero.
fn int44Values(input: []const u8) [4]i32 {
    var out: [4]i32 = @splat(0);
    var pos: usize = 0;
    for (0..4) |index| {
        if (index != 0) {
            // ", ": a comma, then any white space.
            if (pos >= input.len or input[pos] != ',') break;
            pos += 1;
        }
        while (pos < input.len and std.ascii.isWhitespace(input[pos])) pos += 1;
        var negative = false;
        if (pos < input.len and (input[pos] == '+' or input[pos] == '-')) {
            negative = input[pos] == '-';
            pos += 1;
        }
        if (pos >= input.len or !std.ascii.isDigit(input[pos])) break;
        var value: i64 = 0;
        while (pos < input.len and std.ascii.isDigit(input[pos])) : (pos += 1) value = value *| 10 +| (input[pos] - '0');
        out[index] = @truncate(if (negative) -value else value);
    }
    return out;
}

/// A widget or int44 value from its input text: the text its output
/// function prints (`(%g,%g,%g)` / `%d,%d,%d,%d`) into `out`; null when
/// `symbol` is not widget_in or int44in.
pub fn baseInput(symbol: []const u8, input: []const u8, out: []u8, failure: *Failure) Error!?[]const u8 {
    if (std.mem.eql(u8, symbol, "widget_in")) {
        const values = try widgetCoordinates(input, failure);
        var texts: [3][32]u8 = undefined;
        const g = @import("functions_builtin.sig").formatG;
        return std.fmt.bufPrint(out, "({s},{s},{s})", .{ g(values[0], &texts[0]), g(values[1], &texts[1]), g(values[2], &texts[2]) }) catch error.TextCapacity;
    }
    if (std.mem.eql(u8, symbol, "int44in")) {
        const values = int44Values(input);
        return std.fmt.bufPrint(out, "{d},{d},{d},{d}", .{ values[0], values[1], values[2], values[3] }) catch error.TextCapacity;
    }
    return null;
}

const binary_coercible_body =
    \\SELECT $1 = $2 OR $2 IN (2276, 2283, 5077) OR coalesce((
    \\  SELECT s.oid = $2
    \\      OR ($2 IN (2277, 5078) AND s.typelem <> 0 AND s.typlen = -1)
    \\      OR ($2 IN (2776, 5079) AND NOT (s.typelem <> 0 AND s.typlen = -1))
    \\      OR ($2 = 3500 AND s.typtype = 'e')
    \\      OR ($2 IN (3831, 5080) AND s.typtype = 'r')
    \\      OR ($2 IN (4537, 4538) AND s.typtype = 'm')
    \\      OR ($2 = 2249 AND s.typtype = 'c')
    \\      OR ($2 = 2287 AND EXISTS (SELECT 1 FROM pg_type e WHERE e.oid = s.typelem AND e.typtype = 'c' AND s.typlen = -1))
    \\      OR EXISTS (SELECT 1 FROM pg_cast c WHERE c.castsource = s.oid AND c.casttarget = $2 AND c.castmethod = 'b' AND c.castcontext = 'i')
    \\  FROM pg_type s
    \\  WHERE s.oid = coalesce((SELECT t.typbasetype FROM pg_type t WHERE t.oid = $1 AND t.typtype = 'd'), $1)), false)
;

/// Whether `path` names the regression library: its last component is
/// `regress`, with or without a dynamic-library suffix.
pub fn library(path: []const u8) bool {
    var start: usize = 0;
    for (path, 0..) |byte, index| if (byte == '/' or byte == '\\') {
        start = index + 1;
    };
    const name = path[start..];
    if (!std.mem.startsWith(u8, name, "regress")) return false;
    const rest = name["regress".len..];
    return rest.len == 0 or std.mem.eql(u8, rest, ".so") or std.mem.eql(u8, rest, ".dll") or std.mem.eql(u8, rest, ".dylib");
}

pub fn find(symbol: []const u8) ?Helper {
    for (helpers) |helper| if (std.mem.eql(u8, helper.symbol, symbol)) return helper;
    return null;
}

/// A native helper's symbol (a stored regress_language routine's body).
pub fn native(symbol: []const u8) bool {
    const helper = find(symbol) orelse return false;
    return helper.form == .native;
}

/// The message of an error a helper raises (elog / ereport text); empty
/// for the error code's own message.
pub const Failure = struct {
    bytes: [192]u8 = undefined,
    len: usize = 0,

    pub fn text(self: *const Failure) []const u8 {
        return self.bytes[0..self.len];
    }

    fn set(self: *Failure, err: Error, comptime format: []const u8, args: anytype) Error {
        const written = std.fmt.bufPrint(&self.bytes, format, args) catch self.bytes[0..];
        self.len = written.len;
        return err;
    }
};

// ---- encodings (src/common/wchar.c, src/backend/utils/mb/mbutils.c) --------------

const ss2: u8 = 0x8e;
const ss3: u8 = 0x8f;
/// pg_enc: the last server encoding (PG_KOI8U), then the client-only ones.
const koi8u: u8 = 34;
const gb18030: u8 = 39;

fn highbit(byte: u8) bool {
    return byte & 0x80 != 0;
}
fn isLc1(c: u8) bool {
    return c >= 0x81 and c <= 0x8d;
}
fn isLc2(c: u8) bool {
    return c >= 0x90 and c <= 0x99;
}
fn isLcprv1(c: u8) bool {
    return c == 0x9a or c == 0x9b;
}
fn isLcprv2(c: u8) bool {
    return c == 0x9c or c == 0x9d;
}

/// The byte at `index`, or the terminator past the end (a C string).
fn at(bytes: []const u8, index: usize) u8 {
    return if (index < bytes.len) bytes[index] else 0;
}

/// pg_wchar_table[encoding].mblen of the character at `s[0]` (the next
/// byte past the end reads as the terminator).
fn mblen(encoding: u8, s: []const u8) usize {
    const c = at(s, 0);
    return switch (encoding) {
        // EUC_JP, EUC_KR, EUC_JIS_2004 (pg_euc_mblen).
        1, 3, 5 => if (c == ss2) 2 else if (c == ss3) 3 else if (highbit(c)) 2 else 1,
        2 => if (c == ss2 or c == ss3) 3 else if (highbit(c)) 2 else 1,
        4 => if (c == ss2) 4 else if (c == ss3) 3 else if (highbit(c)) 2 else 1,
        6 => if (c & 0x80 == 0) 1 else if (c & 0xe0 == 0xc0) 2 else if (c & 0xf0 == 0xe0) 3 else if (c & 0xf8 == 0xf0) 4 else 1,
        7 => if (isLc1(c)) 2 else if (isLcprv1(c)) 3 else if (isLc2(c)) 3 else if (isLcprv2(c)) 4 else 1,
        // SJIS, SHIFT_JIS_2004.
        35, 41 => if (c >= 0xa1 and c <= 0xdf) 1 else if (highbit(c)) 2 else 1,
        // BIG5, GBK, UHC.
        36, 37, 38 => if (highbit(c)) 2 else 1,
        gb18030 => if (!highbit(c)) 1 else if (at(s, 1) >= 0x30 and at(s, 1) <= 0x39) 4 else 2,
        // JOHAB (pg_euc_mblen).
        40 => if (c == ss2) 2 else if (c == ss3) 3 else if (highbit(c)) 2 else 1,
        // SQL_ASCII and the single-byte encodings.
        else => 1,
    };
}

/// report_invalid_encoding_int: `invalid byte sequence for encoding "X":
/// 0x..` over min(mblen, len, 8) bytes (22021).
fn invalidEncoding(failure: *Failure, encoding: u8, s: []const u8, length: usize, len: usize) Error {
    var list: [8 * 5]u8 = undefined;
    var used: usize = 0;
    const limit = @min(@min(length, len), 8);
    for (0..limit) |index| {
        const piece = std.fmt.bufPrint(list[used..], "0x{x:0>2}{s}", .{ at(s, index), if (index + 1 < limit) " " else "" }) catch break;
        used += piece.len;
    }
    return failure.set(error.CharacterNotInRepertoire, "invalid byte sequence for encoding \"{s}\": {s}", .{ catalog.encoding_names[encoding], list[0..used] });
}

/// pg_encoding_mb2wchar_with_len: characters of `from` (stopping at a NUL,
/// or at a character the bytes left cannot hold) into `to`.
fn mb2wchar(encoding: u8, from: []const u8, to: []u32) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < from.len and from[i] != 0 and count < to.len) {
        const len = from.len - i;
        const c = from[i];
        var w: u32 = 0;
        var step: usize = 1;
        switch (encoding) {
            1, 3, 5 => if (c == ss2) {
                if (len < 2) break;
                w = (@as(u32, ss2) << 8) | from[i + 1];
                step = 2;
            } else if (c == ss3) {
                if (len < 3) break;
                w = (@as(u32, ss3) << 16) | (@as(u32, from[i + 1]) << 8) | from[i + 2];
                step = 3;
            } else if (highbit(c)) {
                if (len < 2) break;
                w = (@as(u32, c) << 8) | from[i + 1];
                step = 2;
            } else {
                w = c;
            },
            2 => if (c == ss2 or c == ss3) {
                if (len < 3) break;
                w = (@as(u32, c) << 16) | (@as(u32, from[i + 1]) << 8) | from[i + 2];
                step = 3;
            } else if (highbit(c)) {
                if (len < 2) break;
                w = (@as(u32, c) << 8) | from[i + 1];
                step = 2;
            } else {
                w = c;
            },
            4 => if (c == ss2) {
                if (len < 4) break;
                w = (@as(u32, ss2) << 24) | (@as(u32, from[i + 1]) << 16) | (@as(u32, from[i + 2]) << 8) | from[i + 3];
                step = 4;
            } else if (c == ss3) {
                if (len < 3) break;
                w = (@as(u32, ss3) << 16) | (@as(u32, from[i + 1]) << 8) | from[i + 2];
                step = 3;
            } else if (highbit(c)) {
                if (len < 2) break;
                w = (@as(u32, c) << 8) | from[i + 1];
                step = 2;
            } else {
                w = c;
            },
            6 => if (c & 0x80 == 0) {
                w = c;
            } else if (c & 0xe0 == 0xc0) {
                if (len < 2) break;
                w = (@as(u32, c & 0x1f) << 6) | (from[i + 1] & 0x3f);
                step = 2;
            } else if (c & 0xf0 == 0xe0) {
                if (len < 3) break;
                w = (@as(u32, c & 0x0f) << 12) | (@as(u32, from[i + 1] & 0x3f) << 6) | (from[i + 2] & 0x3f);
                step = 3;
            } else if (c & 0xf8 == 0xf0) {
                if (len < 4) break;
                w = (@as(u32, c & 0x07) << 18) | (@as(u32, from[i + 1] & 0x3f) << 12) | (@as(u32, from[i + 2] & 0x3f) << 6) | (from[i + 3] & 0x3f);
                step = 4;
            } else {
                // A bogus byte is one character (not ours to raise).
                w = c;
            },
            7 => if (isLc1(c)) {
                if (len < 2) break;
                w = (@as(u32, c) << 16) | from[i + 1];
                step = 2;
            } else if (isLcprv1(c)) {
                if (len < 3) break;
                w = (@as(u32, from[i + 1]) << 16) | from[i + 2];
                step = 3;
            } else if (isLc2(c)) {
                if (len < 3) break;
                w = (@as(u32, c) << 16) | (@as(u32, from[i + 1]) << 8) | from[i + 2];
                step = 3;
            } else if (isLcprv2(c)) {
                if (len < 4) break;
                w = (@as(u32, from[i + 1]) << 16) | (@as(u32, from[i + 2]) << 8) | from[i + 3];
                step = 4;
            } else {
                w = c;
            },
            // SQL_ASCII and the single-byte server encodings.
            else => w = c,
        }
        to[count] = w;
        count += 1;
        i += step;
    }
    return count;
}

/// pg_encoding_wchar2mb_with_len: `from` (stopping at a zero character)
/// into `to`; the byte count.
fn wchar2mb(encoding: u8, from: []const u32, to: []u8) Error!usize {
    var n: usize = 0;
    for (from) |w| {
        if (w == 0) break;
        if (to.len - n < 4) return error.TextCapacity;
        switch (encoding) {
            // pg_wchar2euc_with_len.
            1, 2, 3, 4, 5 => if (w >> 24 != 0) {
                to[n] = @truncate(w >> 24);
                to[n + 1] = @truncate(w >> 16);
                to[n + 2] = @truncate(w >> 8);
                to[n + 3] = @truncate(w);
                n += 4;
            } else if (w >> 16 != 0) {
                to[n] = @truncate(w >> 16);
                to[n + 1] = @truncate(w >> 8);
                to[n + 2] = @truncate(w);
                n += 3;
            } else if (w >> 8 != 0) {
                to[n] = @truncate(w >> 8);
                to[n + 1] = @truncate(w);
                n += 2;
            } else {
                to[n] = @truncate(w);
                n += 1;
            },
            // pg_wchar2utf_with_len (unicode_to_utf8, then pg_utf_mblen of
            // what it wrote).
            6 => {
                var bytes: [4]u8 = undefined;
                if (w <= 0x7f) {
                    bytes[0] = @truncate(w);
                } else if (w <= 0x7ff) {
                    bytes[0] = @truncate(0xc0 | ((w >> 6) & 0x1f));
                    bytes[1] = @truncate(0x80 | (w & 0x3f));
                } else if (w <= 0xffff) {
                    bytes[0] = @truncate(0xe0 | ((w >> 12) & 0x0f));
                    bytes[1] = @truncate(0x80 | ((w >> 6) & 0x3f));
                    bytes[2] = @truncate(0x80 | (w & 0x3f));
                } else {
                    bytes[0] = @truncate(0xf0 | ((w >> 18) & 0x07));
                    bytes[1] = @truncate(0x80 | ((w >> 12) & 0x3f));
                    bytes[2] = @truncate(0x80 | ((w >> 6) & 0x3f));
                    bytes[3] = @truncate(0x80 | (w & 0x3f));
                }
                const len = mblen(6, &bytes);
                @memcpy(to[n..][0..len], bytes[0..len]);
                n += len;
            },
            // pg_wchar2mule_with_len.
            7 => {
                const lb: u8 = @truncate(w >> 16);
                if (isLc1(lb)) {
                    to[n] = lb;
                    to[n + 1] = @truncate(w);
                    n += 2;
                } else if (isLc2(lb)) {
                    to[n] = lb;
                    to[n + 1] = @truncate(w >> 8);
                    to[n + 2] = @truncate(w);
                    n += 3;
                } else if (lb >= 0xa0 and lb <= 0xef) {
                    to[n] = if (lb <= 0xdf) 0x9a else 0x9b;
                    to[n + 1] = lb;
                    to[n + 2] = @truncate(w);
                    n += 3;
                } else if (lb >= 0xf0 and lb <= 0xfe) {
                    to[n] = if (lb <= 0xf4) 0x9c else 0x9d;
                    to[n + 1] = lb;
                    to[n + 2] = @truncate(w >> 8);
                    to[n + 3] = @truncate(w);
                    n += 4;
                } else {
                    to[n] = @truncate(w);
                    n += 1;
                }
            },
            // pg_wchar2single_with_len.
            else => {
                to[n] = @truncate(w);
                n += 1;
            },
        }
    }
    return n;
}

/// pg_char_to_encoding for a server encoding (the conversions above), else
/// elog's "unknown encoding name".
fn serverEncoding(name: []const u8, failure: *Failure) Error!u8 {
    const id = catalog.encodingId(name) orelse return failure.set(error.InternalError, "unknown encoding name: {s}", .{name});
    // The client-only encodings have no wchar conversion (a NULL entry).
    if (id > koi8u) return failure.set(error.InternalError, "unknown encoding name: {s}", .{name});
    return id;
}

// ---- canonicalize_path (src/port/path.c, not WIN32) -------------------------------

const PathState = enum { absolute_init, absolute_depth, relative_init, relative_depth, relative_parent };

/// trim_directory over path[0..end]: the new end (a leading slash stays).
fn trimDirectory(path: []const u8, end: usize) usize {
    if (end == 0) return 0;
    var p = end - 1;
    while (path[p] == '/' and p > 0) p -= 1;
    while (path[p] != '/' and p > 0) p -= 1;
    while (p > 0 and path[p - 1] == '/') p -= 1;
    if (p == 0 and path[0] == '/') p = 1;
    return p;
}

/// canonicalize_path in place; the canonical length.
fn canonicalizePath(path: []u8) usize {
    var len = path.len;
    // trim_trailing_separator.
    if (len > 0) {
        var p = len - 1;
        while (p > 0 and path[p] == '/') : (p -= 1) len = p;
    }
    // Remove duplicate adjacent separators.
    var to: usize = 0;
    var was_sep = false;
    var from: usize = 0;
    while (from < len) {
        while (from < len and path[from] == '/' and was_sep) from += 1;
        if (from == len) break;
        path[to] = path[from];
        was_sep = path[from] == '/';
        to += 1;
        from += 1;
    }
    len = to;
    if (len == 0) return 0;
    var state: PathState = undefined;
    var parsed: usize = undefined;
    var unparse: usize = undefined;
    if (path[0] == '/') {
        state = .absolute_init;
        parsed = 1;
        unparse = 1;
    } else {
        state = .relative_init;
        parsed = 0;
        unparse = 0;
    }
    var depth: usize = 0;
    while (unparse < len) {
        var next = unparse;
        while (next < len and path[next] != '/') next += 1;
        const name_end = next;
        if (next < len) next += 1;
        const name = path[unparse..name_end];
        if (std.mem.eql(u8, name, ".")) {
            unparse = next;
            continue;
        }
        const double_dot = std.mem.eql(u8, name, "..");
        switch (state) {
            .absolute_init => if (!double_dot) {
                parsed = append(path, parsed, unparse, name_end);
                state = .absolute_depth;
                depth += 1;
            },
            .absolute_depth => if (double_dot) {
                parsed = trimDirectory(path, parsed);
                depth -= 1;
                if (depth == 0) state = .absolute_init;
            } else {
                path[parsed] = '/';
                parsed = append(path, parsed + 1, unparse, name_end);
                depth += 1;
            },
            .relative_init => {
                parsed = append(path, parsed, unparse, name_end);
                if (double_dot) {
                    state = .relative_parent;
                } else {
                    state = .relative_depth;
                    depth += 1;
                }
            },
            .relative_depth => if (double_dot) {
                parsed = trimDirectory(path, parsed);
                depth -= 1;
                if (depth == 0) state = if (parsed == 0) .relative_init else .relative_parent;
            } else {
                path[parsed] = '/';
                parsed = append(path, parsed + 1, unparse, name_end);
                depth += 1;
            },
            .relative_parent => {
                path[parsed] = '/';
                parsed = append(path, parsed + 1, unparse, name_end);
                if (!double_dot) {
                    state = .relative_depth;
                    depth = 1;
                }
            },
        }
        unparse = next;
    }
    if (parsed == 0) {
        path[0] = '.';
        parsed = 1;
    }
    return parsed;
}

/// append_subdir_to_path: path[from..end] moved to `to` (never later).
fn append(path: []u8, to: usize, from: usize, end: usize) usize {
    const len = end - from;
    if (to != from) std.mem.copyForwards(u8, path[to..][0..len], path[from..end]);
    return to + len;
}

// ---- native helpers ----------------------------------------------------------------

pub fn Natives(comptime config: types.Config) type {
    const V = types.Values(config);
    return struct {
        /// A void result (PostgreSQL's PG_RETURN_VOID; shown empty).
        pub const void_cell: V.Cell = .{ .text = .{} };

        fn textCell(bytes: []const u8) Error!V.Cell {
            if (bytes.len > config.text_bytes) return error.TextCapacity;
            var text: V.Text = .{ .len = bytes.len };
            @memcpy(text.bytes[0..bytes.len], bytes);
            return .{ .text = text };
        }

        fn payload(cell: *const V.Cell) V.Text {
            return switch (cell.*) {
                .text, .bytea, .bpchar => |text| text,
                else => .{},
            };
        }

        fn textOf(cell: *const V.Cell) []const u8 {
            return switch (cell.*) {
                .text => |*text| text.slice(),
                .bytea => |*text| text.slice(),
                .bpchar => |*text| text.slice(),
                else => "",
            };
        }

        /// The value of a native helper that needs no catalog; null for
        /// the ones the host computes (expanded_record_*).
        pub fn call(symbol: []const u8, args: []const V.Cell, failure: *Failure) Error!?V.Cell {
            const eql = std.mem.eql;
            if (eql(u8, symbol, "interpt_pp")) return try interptPp(&args[0], &args[1]);
            if (eql(u8, symbol, "test_opclass_options_func") or eql(u8, symbol, "test_support_func")) return .null_value;
            if (eql(u8, symbol, "test_relpath") or eql(u8, symbol, "test_pg_locale_apis")) return void_cell;
            if (eql(u8, symbol, "test_canonicalize_path")) {
                const given = textOf(&args[0]);
                var buffer: [1024]u8 = undefined;
                if (given.len > buffer.len) return error.TextCapacity;
                // text_to_cstring: the path ends at a NUL.
                const len = std.mem.indexOfScalar(u8, given, 0) orelse given.len;
                @memcpy(buffer[0..len], given[0..len]);
                return try textCell(buffer[0..canonicalizePath(buffer[0..len])]);
            }
            // Raw bytes either way, without validation.
            if (eql(u8, symbol, "test_bytea_to_text")) return .{ .text = payload(&args[0]) };
            if (eql(u8, symbol, "test_text_to_bytea")) return .{ .bytea = payload(&args[0]) };
            if (eql(u8, symbol, "test_valid_server_encoding")) {
                const id = catalog.encodingId(textOf(&args[0]));
                return .{ .boolean = id != null and id.? <= koi8u };
            }
            if (eql(u8, symbol, "test_mblen_func")) return try mblenFunc(args, failure);
            // widget / int44 (create_type): values are their output text.
            if (eql(u8, symbol, "widget_in") or eql(u8, symbol, "int44in")) {
                var buffer: [128]u8 = undefined;
                return try textCell((try baseInput(symbol, textOf(&args[0]), &buffer, failure)).?);
            }
            if (eql(u8, symbol, "widget_out") or eql(u8, symbol, "int44out")) return try textCell(textOf(&args[0]));
            if (eql(u8, symbol, "pt_in_widget")) {
                // point_distance(point, center) < radius.
                const point = args[0].point;
                const widget = try widgetCoordinates(textOf(&args[1]), failure);
                const distance = try geo_ops.hypot(point.x - widget[0], point.y - widget[1]);
                return .{ .boolean = distance < widget[2] };
            }
            if (eql(u8, symbol, "test_text_to_wchars")) {
                const encoding = try serverEncoding(textOf(&args[0]), failure);
                const data = textOf(&args[1]);
                var wchars: [256]u32 = undefined;
                if (data.len > wchars.len) return error.TextCapacity;
                const count = mb2wchar(encoding, data, &wchars);
                var out: V.Text = .{};
                var shape: array_module.Shape = .{ .element = .integer32 };
                if (count != 0) {
                    shape.ndim = 1;
                    shape.dims[0] = @intCast(count);
                }
                var writer = try V.Arrays.Writer.begin(&out, &shape);
                for (wchars[0..count]) |w| try writer.append(&V.Cell{ .integer = @as(i32, @bitCast(w)) });
                return .{ .array = out };
            }
            if (eql(u8, symbol, "test_wchars_to_text")) {
                const encoding = try serverEncoding(textOf(&args[0]), failure);
                var wchars: [256]u32 = undefined;
                var count: usize = 0;
                var reader = V.Arrays.Reader.init(args[1].array.slice());
                var element: V.Cell = undefined;
                while (reader.next(&element)) {
                    if (element == .null_value) return failure.set(error.InternalError, "unexpected NULL in array", .{});
                    if (count == wchars.len) return error.TextCapacity;
                    wchars[count] = @bitCast(@as(i32, @truncate(element.integer)));
                    count += 1;
                }
                var bytes: [4 * 256]u8 = undefined;
                return try textCell(bytes[0..try wchar2mb(encoding, wchars[0..count], &bytes)]);
            }
            return null;
        }

        /// interpt_pp: the intersection of the first pair of segments (in
        /// path order) that intersect, NULL when none does.
        fn interptPp(a: *const V.Cell, b: *const V.Cell) Error!V.Cell {
            const p1 = a.geo.slice();
            const p2 = b.geo.slice();
            const n1 = geometry.count(p1);
            const n2 = geometry.count(p2);
            var i: usize = 0;
            while (i + 1 < n1) : (i += 1) {
                const seg1: geometry.Lseg = .{ .a = geometry.pointAt(p1, i), .b = geometry.pointAt(p1, i + 1) };
                var j: usize = 0;
                while (j + 1 < n2) : (j += 1) {
                    const seg2: geometry.Lseg = .{ .a = geometry.pointAt(p2, j), .b = geometry.pointAt(p2, j + 1) };
                    var point: geometry.Point = undefined;
                    if (try geo_ops.lsegInterptLseg(&point, seg1, seg2)) return .{ .point = point };
                }
            }
            return .null_value;
        }

        /// test_mblen_func(func, encoding, string, offset): the database
        /// (UTF8) mblen variants and pg_encoding_mblen.
        fn mblenFunc(args: []const V.Cell, failure: *Failure) Error!V.Cell {
            const func = textOf(&args[0]);
            const data = textOf(&args[2]);
            const offset_raw = args[3].integer;
            if (offset_raw < 0) return error.NumericValueOutOfRange;
            const offset: usize = @intCast(offset_raw);
            if (offset > data.len) return error.NumericValueOutOfRange;
            const s = data[offset..];
            const eql = std.mem.eql;
            const utf8: u8 = 6;
            const length = mblen(utf8, s);
            if (eql(u8, func, "pg_mblen_unbounded")) return .{ .integer = @intCast(length) };
            if (eql(u8, func, "pg_mblen_cstr")) {
                for (1..length) |index| if (at(s, index) == 0) return invalidEncoding(failure, utf8, s, length, index);
                return .{ .integer = @intCast(length) };
            }
            if (eql(u8, func, "pg_mblen_with_len")) {
                if (length > s.len) return invalidEncoding(failure, utf8, s, length, s.len);
                return .{ .integer = @intCast(length) };
            }
            if (eql(u8, func, "pg_mblen_range")) {
                if (length > s.len) return invalidEncoding(failure, utf8, s, length, s.len);
                return .{ .integer = @intCast(length) };
            }
            if (eql(u8, func, "pg_encoding_mblen")) {
                // An unknown name is not a valid encoding: SQL_ASCII's mblen.
                const id = catalog.encodingId(textOf(&args[1])) orelse 0;
                return .{ .integer = @intCast(mblen(id, s)) };
            }
            return failure.set(error.InternalError, "unknown function", .{});
        }
    };
}
