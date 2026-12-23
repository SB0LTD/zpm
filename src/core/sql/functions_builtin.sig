//! Built-in functions of B11 wave 7 (functions lane, Layer 0): the
//! everyday application functions PostgreSQL 18 ships that earlier waves
//! left out (production-readiness finding U-08):
//!
//!   md5(text | bytea), sha224 / sha256 / sha384 / sha512(bytea),
//!   encode(bytea, text) / decode(text, text) (hex, base64, escape),
//!   format(text [, VARIADIC "any"]) (%s %I %L, positions, widths, -),
//!   make_interval(...) (named notation), num_nulls / num_nonnulls,
//!   quote_nullable, array_to_json, json_typeof, json_array_length,
//!   json[b]_extract_path[_text], random() / random(min, max) /
//!   random_normal() / setseed() (pg_prng.sig, bit for bit), gen_random_uuid
//!   / uuidv4 / uuidv7, uuid_extract_version / uuid_extract_timestamp,
//!   pg_sleep / pg_sleep_for / pg_sleep_until, txid_current[_if_assigned]
//!   and pg_current_xact_id[_if_assigned].
//!
//! A call is a `function` node whose `func` is builtin_immutable,
//! builtin_stable or builtin_volatile (pg_proc.provolatile, which the
//! planner's folding and index-expression rules read) and whose `integer`
//! holds the Fn below in bits 0-7; bit 8 marks a VARIADIC array argument
//! (the last argument is the array). The binder (binder.sig,
//! typeBuiltinScalar) types the arguments; evaluation is here.
const std = @import("std");
const types = @import("types.sig");
const ast = @import("ast.sig");
const value_module = @import("value.sig");
const strings = @import("functions_string.sig");
const temporal = @import("temporal.sig");
const numeric = @import("numeric.sig");
const json_build = @import("json_build.sig");
const pg_prng = @import("pg_prng.sig");
const uuid_module = @import("uuid.sig");
const array_module = @import("array.sig");
const pgcrypto = @import("ext_pgcrypto.sig");
const uuid_ossp = @import("ext_uuid_ossp.sig");
const pg_trgm = @import("ext_pg_trgm.sig");
const text_search_rank = @import("text_search_rank.sig");
const sequence_data = @import("sequence_data.sig");
const Error = types.Error;
const none = ast.none;

pub const Fn = enum(u8) {
    md5, sha224, sha256, sha384, sha512, encode, decode, format, make_interval,
    num_nulls, num_nonnulls, quote_nullable, array_to_json, json_typeof, json_array_length,
    jsonb_extract_path, jsonb_extract_path_text, json_extract_path, json_extract_path_text,
    random, random_normal, setseed, gen_random_uuid, uuidv7, uuid_extract_version, uuid_extract_timestamp,
    pg_sleep, pg_sleep_for, pg_sleep_until, txid_current, txid_current_if_assigned, pg_current_xact_id, pg_current_xact_id_if_assigned,
    // Extension functions (extensions.sig): pgcrypto (ext_pgcrypto.sig),
    // uuid-ossp (ext_uuid_ossp.sig) and pg_trgm (ext_pg_trgm.sig). They
    // resolve only while their extension is installed.
    digest, hmac, gen_random_bytes, crypt, gen_salt,
    uuid_nil, uuid_ns_dns, uuid_ns_url, uuid_ns_oid, uuid_ns_x500, uuid_generate_v1, uuid_generate_v1mc, uuid_generate_v3, uuid_generate_v4, uuid_generate_v5,
    similarity, show_trgm, show_limit, set_limit, similarity_op, similarity_dist,
    // Text search ranking and web-search queries (U-30;
    // text_search_rank.sig, text_search.sig webQuery).
    ts_rank, ts_rank_cd, websearch_to_tsquery,
    // pg_get_sequence_data(regclass) -> record (PostgreSQL 18; pg_dump 18
    // reads sequence state with it; sequence_data.sig).
    pg_get_sequence_data,
    _,
};

/// `integer` bit 8: the last argument is a VARIADIC array.
pub const variadic_flag: i64 = 0x100;

const Entry = struct { name: []const u8, f: Fn };
const entries = [_]Entry{
    .{ .name = "md5", .f = .md5 },                         .{ .name = "sha224", .f = .sha224 },
    .{ .name = "sha256", .f = .sha256 },                   .{ .name = "sha384", .f = .sha384 },
    .{ .name = "sha512", .f = .sha512 },                   .{ .name = "encode", .f = .encode },
    .{ .name = "decode", .f = .decode },                   .{ .name = "format", .f = .format },
    .{ .name = "make_interval", .f = .make_interval },     .{ .name = "num_nulls", .f = .num_nulls },
    .{ .name = "num_nonnulls", .f = .num_nonnulls },       .{ .name = "quote_nullable", .f = .quote_nullable },
    .{ .name = "array_to_json", .f = .array_to_json },     .{ .name = "json_typeof", .f = .json_typeof },
    .{ .name = "json_array_length", .f = .json_array_length },
    .{ .name = "jsonb_extract_path", .f = .jsonb_extract_path }, .{ .name = "jsonb_extract_path_text", .f = .jsonb_extract_path_text },
    .{ .name = "json_extract_path", .f = .json_extract_path }, .{ .name = "json_extract_path_text", .f = .json_extract_path_text },
    .{ .name = "random", .f = .random },                   .{ .name = "random_normal", .f = .random_normal },
    .{ .name = "setseed", .f = .setseed },                 .{ .name = "gen_random_uuid", .f = .gen_random_uuid },
    .{ .name = "uuidv4", .f = .gen_random_uuid },          .{ .name = "uuidv7", .f = .uuidv7 },
    .{ .name = "uuid_extract_version", .f = .uuid_extract_version }, .{ .name = "uuid_extract_timestamp", .f = .uuid_extract_timestamp },
    .{ .name = "pg_sleep", .f = .pg_sleep },               .{ .name = "pg_sleep_for", .f = .pg_sleep_for },
    .{ .name = "pg_sleep_until", .f = .pg_sleep_until },   .{ .name = "txid_current", .f = .txid_current },
    .{ .name = "txid_current_if_assigned", .f = .txid_current_if_assigned },
    .{ .name = "pg_current_xact_id", .f = .pg_current_xact_id },
    .{ .name = "pg_current_xact_id_if_assigned", .f = .pg_current_xact_id_if_assigned },
    .{ .name = "ts_rank", .f = .ts_rank },                 .{ .name = "ts_rank_cd", .f = .ts_rank_cd },
    .{ .name = "websearch_to_tsquery", .f = .websearch_to_tsquery },
    .{ .name = "pg_get_sequence_data", .f = .pg_get_sequence_data },
};

/// The built-in of an (unqualified or pg_catalog-qualified) call name.
pub fn lookup(name: []const u8) ?Fn {
    for (entries) |entry| if (types.same(name, entry.name)) return entry.f;
    return null;
}

/// The Fn of a bound call node.
pub fn of(n: *const ast.Node) Fn {
    return @enumFromInt(@as(u8, @truncate(@as(u64, @bitCast(n.integer)))));
}

/// pg_proc.provolatile of each built-in ('i', 's', 'v'); quote_nullable
/// is 's' over anything but text (binder).
pub fn volatility(f: Fn) u8 {
    return switch (f) {
        .format, .array_to_json, .txid_current, .txid_current_if_assigned, .pg_current_xact_id, .pg_current_xact_id_if_assigned => 's',
        .random, .random_normal, .setseed, .gen_random_uuid, .uuidv7, .pg_sleep, .pg_sleep_for, .pg_sleep_until => 'v',
        .gen_random_bytes, .gen_salt, .uuid_generate_v1, .uuid_generate_v1mc, .uuid_generate_v4, .set_limit => 'v',
        .show_limit, .similarity_op => 's',
        .pg_get_sequence_data => 'v',
        else => 'i',
    };
}

pub fn funcOf(volatility_code: u8) ast.Func {
    return switch (volatility_code) {
        'i' => .builtin_immutable,
        's' => .builtin_stable,
        else => .builtin_volatile,
    };
}

// ---- pure kernels -------------------------------------------------------

/// Appends to a caller-owned buffer (TextCapacity beyond).
pub const Out = strings.Out;

const hex_digits = "0123456789abcdef";

pub fn hexEncode(bytes: []const u8, out: *Out) Error!void {
    for (bytes) |byte| {
        try out.byte(hex_digits[byte >> 4]);
        try out.byte(hex_digits[byte & 15]);
    }
}

const base64_chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

/// pg_base64_encode: a newline after every 76 output characters.
pub fn base64Encode(bytes: []const u8, out: *Out) Error!void {
    var buf: u32 = 0;
    var pos: i32 = 2;
    var line: usize = 0;
    for (bytes) |byte| {
        buf |= @as(u32, byte) << @intCast(pos * 8);
        pos -= 1;
        if (pos < 0) {
            try out.byte(base64_chars[(buf >> 18) & 0x3f]);
            try out.byte(base64_chars[(buf >> 12) & 0x3f]);
            try out.byte(base64_chars[(buf >> 6) & 0x3f]);
            try out.byte(base64_chars[buf & 0x3f]);
            line += 4;
            pos = 2;
            buf = 0;
        }
        if (line >= 76) {
            try out.byte('\n');
            line = 0;
        }
    }
    if (pos != 2) {
        try out.byte(base64_chars[(buf >> 18) & 0x3f]);
        try out.byte(base64_chars[(buf >> 12) & 0x3f]);
        try out.byte(if (pos == 0) base64_chars[(buf >> 6) & 0x3f] else '=');
        try out.byte('=');
    }
}

/// esc_encode: \ooo for NUL and high-bit bytes, \\ for a backslash.
pub fn escapeEncode(bytes: []const u8, out: *Out) Error!void {
    for (bytes) |c| {
        if (c == 0 or c >= 0x80) {
            try out.byte('\\');
            try out.byte('0' + (c >> 6));
            try out.byte('0' + ((c >> 3) & 7));
            try out.byte('0' + (c & 7));
        } else if (c == '\\') {
            try out.append("\\\\");
        } else try out.byte(c);
    }
}

/// Why a decode failed (the binder-independent message of each case).
pub const DecodeFailure = union(enum) {
    none,
    hex_digit: u8,
    hex_odd,
    base64_symbol: u8,
    base64_equals,
    base64_end,
    escape,
};

fn hexValue(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn space(c: u8) bool {
    return c == ' ' or c == '\n' or c == '\t' or c == '\r';
}

/// hex_decode_safe.
pub fn hexDecode(text: []const u8, out: *Out, failure: *DecodeFailure) Error!void {
    var at: usize = 0;
    while (at < text.len) {
        if (space(text[at])) {
            at += 1;
            continue;
        }
        const high = hexValue(text[at]) orelse {
            failure.* = .{ .hex_digit = text[at] };
            return error.InvalidParameterValue;
        };
        at += 1;
        if (at >= text.len) {
            failure.* = .hex_odd;
            return error.InvalidParameterValue;
        }
        const low = hexValue(text[at]) orelse {
            failure.* = .{ .hex_digit = text[at] };
            return error.InvalidParameterValue;
        };
        at += 1;
        try out.byte((high << 4) | low);
    }
}

fn base64Value(c: u8) ?u8 {
    return switch (c) {
        'A'...'Z' => c - 'A',
        'a'...'z' => c - 'a' + 26,
        '0'...'9' => c - '0' + 52,
        '+' => 62,
        '/' => 63,
        else => null,
    };
}

/// pg_base64_decode.
pub fn base64Decode(text: []const u8, out: *Out, failure: *DecodeFailure) Error!void {
    var buf: u32 = 0;
    var pos: u8 = 0;
    var end: u8 = 0;
    for (text) |c| {
        if (space(c)) continue;
        var b: u32 = 0;
        if (c == '=') {
            if (end == 0) {
                if (pos == 2) {
                    end = 1;
                } else if (pos == 3) {
                    end = 2;
                } else {
                    failure.* = .base64_equals;
                    return error.InvalidParameterValue;
                }
            }
        } else {
            b = base64Value(c) orelse {
                failure.* = .{ .base64_symbol = c };
                return error.InvalidParameterValue;
            };
        }
        buf = (buf << 6) +% b;
        pos += 1;
        if (pos == 4) {
            try out.byte(@truncate(buf >> 16));
            if (end == 0 or end > 1) try out.byte(@truncate(buf >> 8));
            if (end == 0 or end > 2) try out.byte(@truncate(buf));
            buf = 0;
            pos = 0;
        }
    }
    if (pos != 0) {
        failure.* = .base64_end;
        return error.InvalidParameterValue;
    }
}

/// esc_decode.
pub fn escapeDecode(text: []const u8, out: *Out, failure: *DecodeFailure) Error!void {
    var at: usize = 0;
    while (at < text.len) {
        if (text[at] != '\\') {
            try out.byte(text[at]);
            at += 1;
        } else if (at + 3 < text.len and text[at + 1] >= '0' and text[at + 1] <= '3' and
            text[at + 2] >= '0' and text[at + 2] <= '7' and text[at + 3] >= '0' and text[at + 3] <= '7')
        {
            try out.byte(((text[at + 1] - '0') << 6) | ((text[at + 2] - '0') << 3) | (text[at + 3] - '0'));
            at += 4;
        } else if (at + 1 < text.len and text[at + 1] == '\\') {
            try out.byte('\\');
            at += 2;
        } else {
            failure.* = .escape;
            return error.InvalidTextRepresentation;
        }
    }
}

pub const Encoding = enum { hex, base64, escape };

/// pg_find_encoding (case-insensitive names).
pub fn encodingOf(name: []const u8) ?Encoding {
    if (types.keyword(name, "hex")) return .hex;
    if (types.keyword(name, "base64")) return .base64;
    if (types.keyword(name, "escape")) return .escape;
    return null;
}

pub const HashKind = enum { md5, sha224, sha256, sha384, sha512 };

/// The digest of `bytes` into `out` (its length).
pub fn digest(kind: HashKind, bytes: []const u8, out: *[64]u8) usize {
    const hash = std.crypto.hash;
    switch (kind) {
        .md5 => {
            hash.Md5.hash(bytes, out[0..16], .{});
            return 16;
        },
        .sha224 => {
            hash.sha2.Sha224.hash(bytes, out[0..28], .{});
            return 28;
        },
        .sha256 => {
            hash.sha2.Sha256.hash(bytes, out[0..32], .{});
            return 32;
        },
        .sha384 => {
            hash.sha2.Sha384.hash(bytes, out[0..48], .{});
            return 48;
        },
        .sha512 => {
            hash.sha2.Sha512.hash(bytes, out[0..64], .{});
            return 64;
        },
    }
}

/// Days between the Gregorian (1582-10-15) and PostgreSQL (2000-01-01)
/// epochs, and between the Unix and PostgreSQL epochs.
const gregorian_days: i64 = 2451545 - 2299161;
const unix_days: i64 = 2451545 - 2440588;
const usecs_per_day: i64 = 86400 * 1000000;

/// uuid_extract_version: the version of an RFC 9562 variant UUID.
pub fn uuidVersion(id: *const [16]u8) ?i64 {
    if (id[8] & 0xc0 != 0x80) return null;
    return id[6] >> 4;
}

/// uuid_extract_timestamp: versions 1 and 7 (PostgreSQL-epoch us).
pub fn uuidTimestamp(id: *const [16]u8) ?i64 {
    if (id[8] & 0xc0 != 0x80) return null;
    switch (id[6] >> 4) {
        1 => {
            const tms: u64 = (@as(u64, id[0]) << 24) + (@as(u64, id[1]) << 16) + (@as(u64, id[2]) << 8) + @as(u64, id[3]) +
                (@as(u64, id[4]) << 40) + (@as(u64, id[5]) << 32) + (@as(u64, id[6] & 0xf) << 56) + (@as(u64, id[7]) << 48);
            return @as(i64, @intCast(tms / 10)) - gregorian_days * usecs_per_day;
        },
        7 => {
            var tms: u64 = 0;
            for (id[0..6]) |byte| tms = (tms << 8) | byte;
            return @as(i64, @intCast(tms * 1000)) - unix_days * usecs_per_day;
        },
        else => return null,
    }
}

/// generate_uuidv7 at `ns` nanoseconds since the Unix epoch, with the
/// 12-bit sub-millisecond fraction (RFC 9562 method 3) and 64 random bits.
pub fn uuidV7(ns: i64, random_tail: *const [8]u8) [16]u8 {
    var id: [16]u8 = undefined;
    const ms: u64 = @bitCast(@divFloor(ns, 1000000));
    for (0..6) |index| id[index] = @truncate(ms >> @intCast(8 * (5 - index)));
    const fraction: u32 = @intCast(@divFloor(@mod(ns, 1000000) * 4096, 1000000));
    id[6] = @truncate(fraction >> 8);
    id[7] = @truncate(fraction);
    @memcpy(id[8..16], random_tail);
    id[6] = (id[6] & 0x0f) | 0x70;
    id[8] = (id[8] & 0x3f) | 0x80;
    return id;
}

/// gen_random_uuid: version 4 over 16 random bytes.
pub fn uuidV4(random_bytes: *const [16]u8) [16]u8 {
    var id = random_bytes.*;
    id[6] = (id[6] & 0x0f) | 0x40;
    id[8] = (id[8] & 0x3f) | 0x80;
    return id;
}

/// Minimum step of uuidv7's monotonic clock (SUBMS_MINIMAL_STEP_NS with
/// 12 sub-millisecond bits).
pub const uuidv7_step_ns: i64 = 1000000 / 4096;

/// One format() conversion: %[n$][-][width | * | *n$](s|I|L).
pub const Spec = struct {
    argpos: i32 = -1,
    widthpos: i32 = -1,
    minus: bool = false,
    width: i32 = 0,
    conversion: u8 = 's',
    /// Bytes consumed after the '%'.
    len: usize = 0,
};

pub const FormatFailure = enum { none, unterminated, argument_zero, width_dollar, number_range, specifier };

fn parseDigits(text: []const u8, at: *usize, value: *i32, failure: *FormatFailure) Error!bool {
    var found = false;
    var number: i32 = 0;
    while (at.* < text.len and text[at.*] >= '0' and text[at.*] <= '9') {
        const digit: i32 = text[at.*] - '0';
        const scaled = @mulWithOverflow(number, 10);
        const summed = @addWithOverflow(scaled[0], digit);
        if (scaled[1] != 0 or summed[1] != 0) {
            failure.* = .number_range;
            return error.NumericValueOutOfRange;
        }
        number = summed[0];
        try advance(text, at, failure);
        found = true;
    }
    value.* = number;
    return found;
}

fn advance(text: []const u8, at: *usize, failure: *FormatFailure) Error!void {
    at.* += 1;
    if (at.* >= text.len) {
        failure.* = .unterminated;
        return error.InvalidParameterValue;
    }
}

/// text_format_parse_format plus the conversion character check; `text`
/// starts just after the '%' (not "%%").
pub fn parseSpec(text: []const u8, failure: *FormatFailure) Error!Spec {
    var spec: Spec = .{};
    var at: usize = 0;
    var number: i32 = 0;
    const done = blk: {
        if (try parseDigits(text, &at, &number, failure)) {
            if (text[at] != '$') {
                spec.width = number;
                break :blk true;
            }
            spec.argpos = number;
            if (number == 0) {
                failure.* = .argument_zero;
                return error.InvalidParameterValue;
            }
            try advance(text, &at, failure);
        }
        break :blk false;
    };
    if (!done) {
        while (text[at] == '-') {
            spec.minus = true;
            try advance(text, &at, failure);
        }
        if (text[at] == '*') {
            try advance(text, &at, failure);
            if (try parseDigits(text, &at, &number, failure)) {
                if (text[at] != '$') {
                    failure.* = .width_dollar;
                    return error.InvalidParameterValue;
                }
                spec.widthpos = number;
                if (number == 0) {
                    failure.* = .argument_zero;
                    return error.InvalidParameterValue;
                }
                try advance(text, &at, failure);
            } else spec.widthpos = 0;
        } else if (try parseDigits(text, &at, &number, failure)) spec.width = number;
    }
    spec.conversion = text[at];
    if (spec.conversion != 's' and spec.conversion != 'I' and spec.conversion != 'L') {
        failure.* = .specifier;
        return error.InvalidParameterValue;
    }
    spec.len = at + 1;
    return spec;
}

/// text_format_append_string: pads to `width` characters.
pub fn appendPadded(out: *Out, text: []const u8, minus: bool, width_in: i32) Error!void {
    if (width_in == 0) return out.append(text);
    var width: i64 = width_in;
    var left = minus;
    if (width < 0) {
        left = true;
        if (width_in == std.math.minInt(i32)) return error.NumericValueOutOfRange;
        width = -width;
    }
    var length: i64 = 0;
    for (text) |byte| {
        if (byte & 0xc0 != 0x80) length += 1;
    }
    if (left) try out.append(text);
    var pad = width - length;
    while (pad > 0) : (pad -= 1) try out.byte(' ');
    if (!left) try out.append(text);
}

/// The 22P02 / 22003 of pg_strtoint32 over a width argument's text.
pub fn parseWidth(text: []const u8) Error!i32 {
    var at: usize = 0;
    while (at < text.len and space(text[at])) at += 1;
    var negative = false;
    if (at < text.len and (text[at] == '-' or text[at] == '+')) {
        negative = text[at] == '-';
        at += 1;
    }
    if (at == text.len or text[at] < '0' or text[at] > '9') return error.InvalidTextRepresentation;
    var number: i64 = 0;
    while (at < text.len and text[at] >= '0' and text[at] <= '9') : (at += 1) {
        number = number * 10 + (text[at] - '0');
        if (number > 2147483648) return error.NumericValueOutOfRange;
    }
    while (at < text.len and space(text[at])) at += 1;
    if (at != text.len) return error.InvalidTextRepresentation;
    if (negative) number = -number;
    if (number > std.math.maxInt(i32) or number < std.math.minInt(i32)) return error.NumericValueOutOfRange;
    return @intCast(number);
}

/// C's "%g" (six significant digits, trailing zeros removed, an exponent
/// below 1e-4 or from 1e6), for messages that print a double that way.
pub fn formatG(value: f64, out: *[32]u8) []const u8 {
    if (value != value) return "nan";
    if (std.math.isInf(value)) return if (value < 0) "-inf" else "inf";
    if (value == 0) return if (std.math.signbit(value)) "-0" else "0";
    var scientific: [32]u8 = undefined;
    const text = std.fmt.bufPrint(&scientific, "{e:.5}", .{value}) catch return "?";
    const e_at = std.mem.indexOfScalar(u8, text, 'e') orelse return "?";
    const exponent = std.fmt.parseInt(i32, text[e_at + 1 ..], 10) catch return "?";
    if (exponent < -4 or exponent >= 6) {
        var mantissa = text[0..e_at];
        if (std.mem.indexOfScalar(u8, mantissa, '.') != null) {
            while (mantissa[mantissa.len - 1] == '0') mantissa = mantissa[0 .. mantissa.len - 1];
            if (mantissa[mantissa.len - 1] == '.') mantissa = mantissa[0 .. mantissa.len - 1];
        }
        const sign: u8 = if (exponent < 0) '-' else '+';
        return std.fmt.bufPrint(out, "{s}e{c}{d:0>2}", .{ mantissa, sign, @abs(exponent) }) catch "?";
    }
    const decimals: usize = @intCast(@max(0, 5 - exponent));
    const fixed = (switch (decimals) {
        0 => std.fmt.bufPrint(out, "{d:.0}", .{value}),
        1 => std.fmt.bufPrint(out, "{d:.1}", .{value}),
        2 => std.fmt.bufPrint(out, "{d:.2}", .{value}),
        3 => std.fmt.bufPrint(out, "{d:.3}", .{value}),
        4 => std.fmt.bufPrint(out, "{d:.4}", .{value}),
        5 => std.fmt.bufPrint(out, "{d:.5}", .{value}),
        6 => std.fmt.bufPrint(out, "{d:.6}", .{value}),
        7 => std.fmt.bufPrint(out, "{d:.7}", .{value}),
        8 => std.fmt.bufPrint(out, "{d:.8}", .{value}),
        else => std.fmt.bufPrint(out, "{d:.9}", .{value}),
    }) catch return "?";
    var len = fixed.len;
    if (std.mem.indexOfScalar(u8, fixed, '.') != null) {
        while (out[len - 1] == '0') len -= 1;
        if (out[len - 1] == '.') len -= 1;
    }
    return out[0..len];
}

/// array_to_json(anyarray, true): a line feed and a space after every
/// separator of the outermost dimension (array_dim_to_json).
pub fn prettyArray(json: []const u8, out: *Out) Error!void {
    var depth: usize = 0;
    var quoted = false;
    var escaped = false;
    for (json) |c| {
        try out.byte(c);
        if (quoted) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') quoted = false;
            continue;
        }
        switch (c) {
            '"' => quoted = true,
            '[', '{' => depth += 1,
            ']', '}' => depth -|= 1,
            ',' => if (depth == 1) try out.append("\n "),
            else => {},
        }
    }
}

// ---- evaluation -----------------------------------------------------------

pub fn Eval(comptime config: types.Config, comptime E: type) type {
    const V = types.Values(config);
    const Io = value_module.Io(config);
    const J = Io.Documents;
    const JB = json_build.JsonBuild(config);
    const NOps = numeric.Ops(config.numeric_digits);
    return struct {
        fn node(ctx: *const E.Context, id: u16) *const ast.Node {
            return &ctx.pool.nodes[id];
        }

        fn textOf(cell: *const V.Cell) []const u8 {
            return switch (cell.*) {
                .bpchar => |*value| value.slice(),
                .bytea => |*value| value.slice(),
                // boolout (format's %s / %L of a boolean argument).
                .boolean => |flag| if (flag) "t" else "f",
                else => cell.text.slice(),
            };
        }

        fn textResult(out: *const Out) V.Cell {
            var text: V.Text = .{ .len = out.len };
            @memcpy(text.bytes[0..out.len], out.bytes[0..out.len]);
            return .{ .text = text };
        }

        fn byteaResult(out: *const Out) V.Cell {
            var text: V.Text = .{ .len = out.len };
            @memcpy(text.bytes[0..out.len], out.bytes[0..out.len]);
            return .{ .bytea = text };
        }

        /// void_out's empty text.
        fn voidCell() V.Cell {
            return .{ .text = .{} };
        }

        fn describe(ctx: *const E.Context, err: Error, comptime format_text: []const u8, args: anytype) Error {
            if (ctx.session.report) |report| _ = report.begin(err).message(format_text, args);
            return err;
        }

        fn describeHint(ctx: *const E.Context, err: Error, comptime format_text: []const u8, args: anytype, comptime hint_text: []const u8) Error {
            if (ctx.session.report) |report| _ = report.begin(err).message(format_text, args).hint(hint_text, .{});
            return err;
        }

        /// Evaluates every argument (strict: any NULL makes the result NULL).
        fn arguments(ctx: *const E.Context, n: *const ast.Node, cells: []V.Cell) Error!struct { count: usize, any_null: bool } {
            var count: usize = 0;
            var any_null = false;
            var item = n.b;
            while (item != none) : (item = node(ctx, item).next) {
                if (count == cells.len) return error.UndefinedFunction;
                cells[count] = try E.eval(ctx, item);
                if (cells[count] == .null_value) any_null = true;
                count += 1;
            }
            return .{ .count = count, .any_null = any_null };
        }

        pub noinline fn call(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            // A strict call with a syntactic NULL argument (binder).
            if (n.planned_null) return .null_value;
            const f = of(n);
            switch (f) {
                .format => return format(ctx, n),
                .num_nulls, .num_nonnulls => return countNulls(ctx, n, f == .num_nulls),
                .quote_nullable => return quoteNullable(ctx, n),
                .jsonb_extract_path, .jsonb_extract_path_text, .json_extract_path, .json_extract_path_text => return extractPath(ctx, n, f),
                .random, .random_normal, .setseed => return randomCall(ctx, n, f),
                .gen_random_uuid, .uuidv7 => return uuidCall(ctx, n, f),
                .pg_sleep, .pg_sleep_for, .pg_sleep_until => return sleepCall(ctx, n, f),
                .txid_current, .txid_current_if_assigned, .pg_current_xact_id, .pg_current_xact_id_if_assigned => return xactCall(ctx, n, f),
                .array_to_json => return arrayToJson(ctx, n),
                .digest, .hmac, .gen_random_bytes, .crypt, .gen_salt, .uuid_nil, .uuid_ns_dns, .uuid_ns_url, .uuid_ns_oid, .uuid_ns_x500,
                .uuid_generate_v1, .uuid_generate_v1mc, .uuid_generate_v3, .uuid_generate_v4, .uuid_generate_v5 => return extensionCall(ctx, n, f),
                .similarity, .show_trgm, .show_limit, .set_limit, .similarity_op, .similarity_dist => return trigramCall(ctx, n, f),
                .ts_rank, .ts_rank_cd => return rankCall(ctx, n, f),
                .websearch_to_tsquery => return webSearchCall(ctx, n),
                .pg_get_sequence_data => return sequence_data.Eval(config, E).call(ctx, n),
                else => {},
            }
            var cells: [7]V.Cell = undefined;
            const evaluated = try arguments(ctx, n, &cells);
            if (evaluated.any_null) return .null_value;
            const control = ctx.session.control;
            switch (f) {
                .md5, .sha224, .sha256, .sha384, .sha512 => {
                    var buffer: [64]u8 = undefined;
                    const kind: HashKind = switch (f) {
                        .md5 => .md5,
                        .sha224 => .sha224,
                        .sha256 => .sha256,
                        .sha384 => .sha384,
                        else => .sha512,
                    };
                    const length = digest(kind, textOf(&cells[0]), &buffer);
                    if (f != .md5) {
                        var text: V.Text = .{ .len = length };
                        @memcpy(text.bytes[0..length], buffer[0..length]);
                        return .{ .bytea = text };
                    }
                    var result: V.Text = .{};
                    var out: Out = .{ .bytes = &result.bytes };
                    try hexEncode(buffer[0..length], &out);
                    result.len = out.len;
                    return .{ .text = result };
                },
                .encode, .decode => return encoding(ctx, f, textOf(&cells[0]), cells[1].text.slice()),
                .make_interval => return makeInterval(&cells, evaluated.count),
                .json_typeof => {
                    const inspected = try J.inspectJson(cells[0].text.slice(), control);
                    return E.textCell(switch (inspected.tag) {
                        .null_value => "null",
                        .false_value, .true_value => "boolean",
                        .number => "number",
                        .string => "string",
                        .array => "array",
                        .object => "object",
                    });
                },
                .json_array_length => {
                    var scalar_root = false;
                    const length = (try J.jsonArrayLength(cells[0].text.slice(), control, &scalar_root)) orelse
                        return describe(ctx, error.InvalidParameterValue, "cannot get array length of a {s}", .{if (scalar_root) "scalar" else "non-array"});
                    return .{ .integer = length };
                },
                .uuid_extract_version => return if (uuidVersion(&cells[0].uuid)) |version| .{ .integer = version } else .null_value,
                .uuid_extract_timestamp => return if (uuidTimestamp(&cells[0].uuid)) |us| .{ .timestamptz = us } else .null_value,
                else => return error.UnsupportedStatement,
            }
        }

        noinline fn encoding(ctx: *const E.Context, f: Fn, input: []const u8, name: []const u8) Error!V.Cell {
            const kind = encodingOf(name) orelse return describe(ctx, error.InvalidParameterValue, "unrecognized encoding: \"{s}\"", .{name});
            if (f == .encode) {
                // Text longer than a cell is out of line (Io.Growing).
                var text: Io.Growing = undefined;
                text.init(ctx.session);
                (switch (kind) {
                    .hex => hexEncode(input, &text.out),
                    .base64 => base64Encode(input, &text.out),
                    .escape => escapeEncode(input, &text.out),
                }) catch |err| return text.failure(err);
                return .{ .text = try text.finish(ctx.session) };
            }
            var result: Io.Growing = undefined;
            result.init(ctx.session);
            const out = &result.out;
            var failure: DecodeFailure = .none;
            (switch (kind) {
                .hex => hexDecode(input, out, &failure),
                .base64 => base64Decode(input, out, &failure),
                .escape => escapeDecode(input, out, &failure),
            }) catch |err| return switch (failure) {
                .none => result.failure(err),
                .hex_digit => |c| describe(ctx, err, "invalid hexadecimal digit: \"{s}\"", .{charAt(input, c)}),
                .hex_odd => describe(ctx, err, "invalid hexadecimal data: odd number of digits", .{}),
                .base64_symbol => |c| describe(ctx, err, "invalid symbol \"{s}\" found while decoding base64 sequence", .{charAt(input, c)}),
                .base64_equals => describe(ctx, err, "unexpected \"=\" while decoding base64 sequence", .{}),
                .base64_end => describeHint(ctx, err, "invalid base64 end sequence", .{}, "Input data is missing padding, is truncated, or is otherwise corrupted."),
                .escape => describe(ctx, err, "invalid input syntax for type bytea", .{}),
            };
            return .{ .bytea = try result.finish(ctx.session) };
        }

        /// The whole (UTF-8) character starting with byte `c` in `text`.
        fn charAt(text: []const u8, c: u8) []const u8 {
            const at = std.mem.indexOfScalar(u8, text, c) orelse return text[0..0];
            const width = @min(strings.leadWidth(c), text.len - at);
            return text[at..][0..width];
        }

        fn makeInterval(cells: *const [7]V.Cell, count: usize) Error!V.Cell {
            if (count != 7) return error.UndefinedFunction;
            const secs = cells[6].float8;
            if (secs != secs or std.math.isInf(secs)) return error.DatetimeFieldOverflow;
            const years: i32 = @intCast(cells[0].integer);
            const months: i32 = @intCast(cells[1].integer);
            const weeks: i32 = @intCast(cells[2].integer);
            const days: i32 = @intCast(cells[3].integer);
            const total_months = @mulWithOverflow(years, 12);
            if (total_months[1] != 0) return error.DatetimeFieldOverflow;
            const month_sum = @addWithOverflow(total_months[0], months);
            if (month_sum[1] != 0) return error.DatetimeFieldOverflow;
            const week_days = @mulWithOverflow(weeks, 7);
            if (week_days[1] != 0) return error.DatetimeFieldOverflow;
            const day_sum = @addWithOverflow(week_days[0], days);
            if (day_sum[1] != 0) return error.DatetimeFieldOverflow;
            const time: i64 = cells[4].integer * 3600 * 1000000 + cells[5].integer * 60 * 1000000;
            const scaled = secs * 1000000.0;
            if (std.math.isInf(scaled)) return error.NumericValueOutOfRange;
            const micros = @round(scaled);
            // FLOAT8_FITS_IN_INT64.
            if (!(micros >= -9223372036854775808.0 and micros < 9223372036854775808.0)) return error.DatetimeFieldOverflow;
            const sum = @addWithOverflow(time, @as(i64, @intFromFloat(micros)));
            if (sum[1] != 0) return error.DatetimeFieldOverflow;
            // INTERVAL_NOT_FINITE: PostgreSQL's infinity encodings.
            const result: temporal.Interval = .{ .months = month_sum[0], .days = day_sum[0], .us = sum[0] };
            if ((result.months == std.math.maxInt(i32) and result.days == std.math.maxInt(i32) and result.us == std.math.maxInt(i64)) or
                (result.months == std.math.minInt(i32) and result.days == std.math.minInt(i32) and result.us == std.math.minInt(i64))) return error.DatetimeFieldOverflow;
            return .{ .interval = result };
        }

        /// The variadic values of a call: its arguments after `skip`, or the
        /// elements of its VARIADIC array (null: a NULL array).
        const Variadic = struct {
            ctx: *const E.Context,
            /// The first variadic argument node (list form).
            first: u16 = none,
            array: ?V.Cell = null,
            is_array: bool = false,

            fn count(self: *const Variadic) usize {
                if (self.is_array) {
                    const cell = self.array orelse return 0;
                    return V.Arrays.Reader.init(cell.array.slice()).total;
                }
                var total: usize = 0;
                var item = self.first;
                while (item != none) : (item = node(self.ctx, item).next) total += 1;
                return total;
            }

            /// Value `index` (0-based).
            fn get(self: *const Variadic, index: usize) Error!V.Cell {
                if (self.is_array) {
                    const cell = self.array orelse return .null_value;
                    var reader = V.Arrays.Reader.init(cell.array.slice());
                    var element: V.Cell = .null_value;
                    var position: usize = 0;
                    while (reader.next(&element)) : (position += 1) if (position == index) return element;
                    return .null_value;
                }
                var item = self.first;
                var position: usize = 0;
                while (item != none) : (item = node(self.ctx, item).next) {
                    if (position == index) return E.eval(self.ctx, item);
                    position += 1;
                }
                return .null_value;
            }
        };

        /// The variadic part of a call after its first `skip` arguments.
        fn variadicOf(ctx: *const E.Context, n: *const ast.Node, skip: usize) Error!Variadic {
            var item = n.b;
            for (0..skip) |_| {
                if (item == none) break;
                item = node(ctx, item).next;
            }
            var out: Variadic = .{ .ctx = ctx, .first = item };
            if (n.integer & variadic_flag != 0) {
                out.is_array = true;
                if (item != none) {
                    const cell = try E.eval(ctx, item);
                    out.array = if (cell == .null_value) null else cell;
                }
            }
            return out;
        }

        noinline fn countNulls(ctx: *const E.Context, n: *const ast.Node, nulls: bool) Error!V.Cell {
            const values = try variadicOf(ctx, n, 0);
            if (values.is_array and values.array == null) return .null_value;
            var total: i64 = 0;
            var matched: i64 = 0;
            if (values.is_array) {
                var reader = V.Arrays.Reader.init(values.array.?.array.slice());
                var element: V.Cell = .null_value;
                while (reader.next(&element)) {
                    total += 1;
                    if (element == .null_value) matched += 1;
                }
            } else {
                var item = n.b;
                while (item != none) : (item = node(ctx, item).next) {
                    total += 1;
                    if (try E.eval(ctx, item) == .null_value) matched += 1;
                }
            }
            return .{ .integer = if (nulls) matched else total - matched };
        }

        noinline fn quoteNullable(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            const argument = try E.eval(ctx, n.b);
            if (argument == .null_value) return E.textCell("NULL");
            var result: Io.Growing = undefined;
            result.init(ctx.session);
            strings.quoteSql(textOf(&argument), false, false, &result.out, ctx.session.control) catch |err| return result.failure(err);
            return .{ .text = try result.finish(ctx.session) };
        }

        noinline fn arrayToJson(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            const array = try E.eval(ctx, n.b);
            const pretty_id = node(ctx, n.b).next;
            const pretty: V.Cell = if (pretty_id == none) .{ .boolean = false } else try E.eval(ctx, pretty_id);
            if (array == .null_value or pretty == .null_value) return .null_value;
            // A result longer than a cell is out of line (Io.Growing).
            var result: Io.Growing = undefined;
            result.init(ctx.session);
            JB.append(&result.out, &array, node(ctx, n.b).ty, false, false, ctx.session) catch |err| return result.failure(err);
            if (!pretty.boolean) return .{ .text = try result.finish(ctx.session) };
            // The pretty form follows the compact one, then moves down.
            const compact = result.out;
            const rest = compact.bytes[compact.len..];
            var pretty_out: Out = .{ .bytes = rest };
            prettyArray(compact.slice(), &pretty_out) catch |err| {
                result.out.full = pretty_out.full;
                return result.failure(err);
            };
            for (compact.bytes[0..pretty_out.len], pretty_out.slice()) |*target, byte| target.* = byte;
            result.out.len = pretty_out.len;
            return .{ .text = try result.finish(ctx.session) };
        }

        noinline fn extractPath(ctx: *const E.Context, n: *const ast.Node, f: Fn) Error!V.Cell {
            const document = try E.eval(ctx, n.b);
            if (document == .null_value) return .null_value;
            const values = try variadicOf(ctx, n, 1);
            if (values.is_array and values.array == null) return .null_value;
            var step_cells: [J.max_path]V.Cell = undefined;
            var steps: [J.max_path]?[]const u8 = undefined;
            const count = values.count();
            // A path longer than any document's depth selects nothing (each
            // step still has to be evaluated; a NULL one is NULL).
            var any_null = false;
            var deep = false;
            for (0..count) |index| {
                const cell = try values.get(index);
                if (cell == .null_value) any_null = true;
                if (index >= step_cells.len) {
                    deep = true;
                    continue;
                }
                step_cells[index] = cell;
            }
            if (any_null) return .null_value;
            if (deep) return .null_value;
            for (0..count) |index| steps[index] = step_cells[index].text.slice();
            const as_text = f == .jsonb_extract_path_text or f == .json_extract_path_text;
            if (f == .json_extract_path or f == .json_extract_path_text) {
                var out: J.Buffer = .{};
                if (!try J.extractJsonSteps(document.text.slice(), steps[0..count], as_text, &out, ctx.session.control)) return .null_value;
                return E.textCell(out.bytes[0..out.len]);
            }
            const bytes = document.jsonb.slice();
            const at = J.pathSteps(bytes, steps[0..count]) orelse return .null_value;
            if (as_text) {
                // Text longer than a cell renders out of line (Io.Growing).
                var result: Io.Growing = undefined;
                result.init(ctx.session);
                var out: J.Text = .{ .bytes = result.out.bytes };
                const present = J.renderText(bytes, at, &out) catch |err| {
                    result.out.full = err == error.TextCapacity;
                    return result.failure(err);
                };
                if (!present) {
                    result.discard();
                    return .null_value;
                }
                result.out.len = out.len;
                return .{ .text = try result.finish(ctx.session) };
            }
            // A sub-document longer than a cell is copied out of line.
            const size = @import("jsonb.sig").sizeAt(bytes, at);
            if (size > config.text_bytes) return .{ .jsonb = try Io.textIn(bytes[at..][0..size], ctx.session) };
            var text: V.Text = .{};
            text.len = J.copyValue(bytes, at, &text.bytes).len;
            return .{ .jsonb = text };
        }

        /// format(): text_format over arguments the binder cast to text. A
        /// result longer than a cell is out of line (Io.Growing).
        noinline fn format(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            const format_cell = try E.eval(ctx, n.b);
            if (format_cell == .null_value) return .null_value;
            const text = format_cell.text.slice();
            const values = try variadicOf(ctx, n, 1);
            var result: Io.Growing = undefined;
            result.init(ctx.session);
            var evaluating = false;
            formatInto(ctx, text, &values, &result, &evaluating) catch |err| {
                // Out of room writing (not evaluating): a full region.
                if (evaluating) {
                    result.discard();
                    return err;
                }
                return result.failure(err);
            };
            return .{ .text = try result.finish(ctx.session) };
        }

        fn formatInto(ctx: *const E.Context, text: []const u8, values: *const Variadic, result: *Io.Growing, evaluating: *bool) Error!void {
            const out = &result.out;
            const nargs = values.count() + 1;
            const control = ctx.session.control;
            var arg: usize = 1;
            var at: usize = 0;
            while (at < text.len) : (at += 1) {
                if (control) |active| try active.checkpoint();
                if (text[at] != '%') {
                    try out.byte(text[at]);
                    continue;
                }
                if (at + 1 >= text.len) return formatFailure(ctx, .unterminated, "");
                at += 1;
                if (text[at] == '%') {
                    try out.byte('%');
                    continue;
                }
                var failure: FormatFailure = .none;
                const spec = parseSpec(text[at..], &failure) catch |err| return if (failure == .none) err else formatFailure(ctx, failure, text[at..]);
                var width = spec.width;
                if (spec.widthpos >= 0) {
                    if (spec.widthpos > 0) arg = @intCast(spec.widthpos);
                    if (arg >= nargs) return describe(ctx, error.InvalidParameterValue, "too few arguments for format()", .{});
                    const width_cell = try argumentOf(values, arg - 1, result, evaluating);
                    arg += 1;
                    width = if (width_cell == .null_value) 0 else try parseWidth(width_cell.text.slice());
                }
                if (spec.argpos > 0) arg = @intCast(spec.argpos);
                if (arg >= nargs) return describe(ctx, error.InvalidParameterValue, "too few arguments for format()", .{});
                const cell = try argumentOf(values, arg - 1, result, evaluating);
                arg += 1;
                if (cell == .null_value) {
                    switch (spec.conversion) {
                        's' => try appendPadded(out, "", spec.minus, width),
                        'L' => try appendPadded(out, "NULL", spec.minus, width),
                        else => return describe(ctx, error.NullValueNotAllowed, "null values cannot be formatted as an SQL identifier", .{}),
                    }
                } else if (spec.conversion == 's') {
                    try appendPadded(out, textOf(&cell), spec.minus, width);
                } else {
                    try quotePadded(out, textOf(&cell), spec.conversion == 'I', ctx.session.quote_all_identifiers and spec.conversion == 'I', spec.minus, width, control);
                }
                at += spec.len - 1;
            }
        }

        /// An argument of format(), evaluated with the result so far held
        /// (it may spill into the statement value region itself).
        fn argumentOf(values: *const Variadic, index: usize, result: *Io.Growing, evaluating: *bool) Error!V.Cell {
            result.hold();
            evaluating.* = true;
            const cell = try values.get(index);
            evaluating.* = false;
            try result.rejoin();
            return cell;
        }

        /// %I / %L: the quoted text written in place, then padded to
        /// `width_in` characters as appendPadded does.
        fn quotePadded(out: *Out, text: []const u8, identifier: bool, quote_all: bool, minus: bool, width_in: i32, control: strings.Control) Error!void {
            var width: i64 = width_in;
            var left = minus;
            if (width < 0) {
                left = true;
                if (width_in == std.math.minInt(i32)) return error.NumericValueOutOfRange;
                width = -width;
            }
            const begin = out.len;
            try strings.quoteSql(text, identifier, quote_all, out, control);
            var length: i64 = 0;
            for (out.bytes[begin..out.len]) |byte| {
                if (byte & 0xc0 != 0x80) length += 1;
            }
            if (width <= length) return;
            const pad: usize = @intCast(width - length);
            if (pad > out.bytes.len - out.len) return out.overflow();
            if (!left) {
                std.mem.copyBackwards(u8, out.bytes[begin + pad .. out.len + pad], out.bytes[begin..out.len]);
                @memset(out.bytes[begin..][0..pad], ' ');
            } else @memset(out.bytes[out.len..][0..pad], ' ');
            out.len += pad;
        }

        fn formatFailure(ctx: *const E.Context, failure: FormatFailure, rest: []const u8) Error {
            return switch (failure) {
                .none => error.InvalidParameterValue,
                .unterminated => describeHint(ctx, error.InvalidParameterValue, "unterminated format() type specifier", .{}, "For a single \"%\" use \"%%\"."),
                .argument_zero => describe(ctx, error.InvalidParameterValue, "format specifies argument 0, but arguments are numbered from 1", .{}),
                .width_dollar => describe(ctx, error.InvalidParameterValue, "width argument position must be ended by \"$\"", .{}),
                .number_range => describe(ctx, error.NumericValueOutOfRange, "number is out of range", .{}),
                .specifier => blk: {
                    // The character at the end of the parsed prefix.
                    var at: usize = 0;
                    while (at < rest.len and ((rest[at] >= '0' and rest[at] <= '9') or rest[at] == '$' or rest[at] == '-' or rest[at] == '*')) at += 1;
                    const width = if (at < rest.len) @min(strings.leadWidth(rest[at]), rest.len - at) else 0;
                    break :blk describeHint(ctx, error.InvalidParameterValue, "unrecognized format() type specifier \"{s}\"", .{rest[at..][0..width]}, "For a single \"%\" use \"%%\".");
                },
            };
        }

        fn prngOf(ctx: *const E.Context) Error!*pg_prng.State {
            const state = ctx.session.prng orelse return error.UnsupportedStatement;
            if (!state.seeded) {
                // pg_prng_strong_seed, falling back to the clock.
                var seed_bytes: [16]u8 = undefined;
                const strong = if (ctx.session.entropy) |fill| fill(&seed_bytes) else false;
                if (strong) {
                    state.s0 = std.mem.readInt(u64, seed_bytes[0..8], .little);
                    state.s1 = std.mem.readInt(u64, seed_bytes[8..16], .little);
                    if (state.s0 == 0 and state.s1 == 0) state.seed(0);
                    state.seeded = true;
                } else {
                    const now: i64 = if (ctx.session.clock) |clock| clock() orelse 0 else 0;
                    state.seed(@bitCast(now));
                }
            }
            return state;
        }

        noinline fn randomCall(ctx: *const E.Context, n: *const ast.Node, f: Fn) Error!V.Cell {
            var cells: [2]V.Cell = undefined;
            const evaluated = try arguments(ctx, n, &cells);
            if (evaluated.any_null) return .null_value;
            switch (f) {
                .setseed => {
                    const seed = cells[0].float8;
                    if (seed < -1 or seed > 1 or seed != seed) {
                        var shown: [32]u8 = undefined;
                        return describe(ctx, error.InvalidParameterValue, "setseed parameter {s} is out of allowed range [-1,1]", .{formatG(seed, &shown)});
                    }
                    const state = ctx.session.prng orelse return error.UnsupportedStatement;
                    state.seedFloat(seed);
                    return voidCell();
                },
                .random_normal => {
                    const mean = if (evaluated.count > 0) cells[0].float8 else 0;
                    const stddev = if (evaluated.count > 1) cells[1].float8 else 1;
                    const state = try prngOf(ctx);
                    return .{ .float8 = stddev * state.doubleNormal() + mean };
                },
                else => {},
            }
            if (evaluated.count == 0) return .{ .float8 = (try prngOf(ctx)).double() };
            if (n.ty == .numeric) return randomNumeric(ctx, &cells[0].numeric, &cells[1].numeric);
            const low = cells[0].integer;
            const high = cells[1].integer;
            if (low > high) return describe(ctx, error.InvalidParameterValue, "lower bound must be less than or equal to upper bound", .{});
            return .{ .integer = (try prngOf(ctx)).intRange(low, high) };
        }

        /// numeric.c random_var over base-10000 digits.
        noinline fn randomNumeric(ctx: *const E.Context, rmin: *const numeric.Numeric, rmax: *const numeric.Numeric) Error!V.Cell {
            if (rmin.special != .finite) return describe(ctx, error.InvalidParameterValue, "lower bound cannot be {s}", .{if (rmin.special == .nan) "NaN" else "infinity"});
            if (rmax.special != .finite) return describe(ctx, error.InvalidParameterValue, "upper bound cannot be {s}", .{if (rmax.special == .nan) "NaN" else "infinity"});
            const rscale: u16 = @max(rmin.dscale, rmax.dscale);
            const rlen = try NOps.sub(rmax, rmin);
            if (rlen.negative and !rlen.isZero()) return describe(ctx, error.InvalidParameterValue, "lower bound must be less than or equal to upper bound", .{});
            const state = try prngOf(ctx);
            if (rlen.isZero()) {
                var result = rmin.*;
                const scaled = try NOps.round(&result, rscale);
                return .{ .numeric = scaled };
            }
            const base = NOps.toBase10000(&rlen);
            const scale_digits: i32 = @divTrunc(@as(i32, rscale) + 3, 4);
            const res_ndigits_signed: i32 = @as(i32, base.weight) + 1 + scale_digits;
            if (res_ndigits_signed <= 0 or res_ndigits_signed > 40) return error.NumericCapacity;
            const res_ndigits: usize = @intCast(res_ndigits_signed);
            const n_pad: u32 = @intCast(scale_digits * 4 - @as(i32, rscale));
            var pow10: u64 = 1;
            for (0..n_pad) |_| pow10 *= 10;
            var rlen64: u64 = base.digits[0];
            var rlen64_ndigits: usize = 1;
            while (rlen64_ndigits < res_ndigits and rlen64_ndigits < 4) {
                rlen64 *= 10000;
                if (rlen64_ndigits < base.ndigits) rlen64 += base.digits[rlen64_ndigits];
                rlen64_ndigits += 1;
            }
            var digits: [40]u16 = undefined;
            while (true) {
                if (ctx.session.control) |active| try active.checkpoint();
                var rand: u64 = if (rlen64_ndigits == res_ndigits and pow10 != 1)
                    state.uintRange(0, rlen64 / pow10) * pow10
                else
                    state.uintRange(0, rlen64);
                var index = rlen64_ndigits;
                while (index > 0) {
                    index -= 1;
                    digits[index] = @intCast(rand % 10000);
                    rand /= 10000;
                }
                var whole_ndigits = res_ndigits;
                if (pow10 != 1) whole_ndigits -= 1;
                var i = rlen64_ndigits;
                while (i + 3 < whole_ndigits) {
                    var chunk = state.uintRange(0, 10000 * 10000 * 10000 * 10000 - 1);
                    for (0..4) |_| {
                        digits[i] = @intCast(chunk % 10000);
                        chunk /= 10000;
                        i += 1;
                    }
                }
                while (i < whole_ndigits) : (i += 1) digits[i] = @intCast(state.uintRange(0, 9999));
                if (i < res_ndigits) digits[i] = @intCast(state.uintRange(0, 10000 / pow10 - 1) * pow10);
                const candidate = try NOps.fromBase10000(digits[0..res_ndigits], base.weight, false, rscale);
                if (numeric.compareValues(&candidate, &rlen) <= 0) {
                    // add_var: the result keeps the larger scale, rscale.
                    return .{ .numeric = try NOps.add(&candidate, rmin) };
                }
            }
        }

        fn strongRandom(ctx: *const E.Context, out: []u8) Error!void {
            const fill = ctx.session.entropy orelse return describe(ctx, error.InternalError, "could not generate random values", .{});
            if (!fill(out)) return describe(ctx, error.InternalError, "could not generate random values", .{});
        }

        /// The wall clock in nanoseconds since the Unix epoch.
        fn clockNs(ctx: *const E.Context) Error!i64 {
            const clock = ctx.session.clock orelse return error.ClockUnavailable;
            const us = clock() orelse return error.ClockUnavailable;
            return (us + unix_days * usecs_per_day) * 1000;
        }

        noinline fn uuidCall(ctx: *const E.Context, n: *const ast.Node, f: Fn) Error!V.Cell {
            if (f == .gen_random_uuid) {
                var random_bytes: [16]u8 = undefined;
                try strongRandom(ctx, &random_bytes);
                return .{ .uuid = uuidV4(&random_bytes) };
            }
            var shift: ?temporal.Interval = null;
            if (n.b != none) {
                const cell = try E.eval(ctx, n.b);
                if (cell == .null_value) return .null_value;
                shift = cell.interval;
            }
            // get_real_time_ns_ascending: per-session monotonic steps.
            var ns = try clockNs(ctx);
            if (ctx.session.prng) |state| {
                if (state.previous_ns + uuidv7_step_ns >= ns) ns = state.previous_ns + uuidv7_step_ns;
                state.previous_ns = ns;
            }
            if (shift) |span| {
                const us = @divFloor(ns, 1000) - unix_days * usecs_per_day;
                const moved = try temporal.timestamptzPlus(us, span, &ctx.session.zone);
                ns = (moved + unix_days * usecs_per_day) * 1000 + @mod(ns, 1000);
            }
            var tail: [8]u8 = undefined;
            try strongRandom(ctx, &tail);
            return .{ .uuid = uuidV7(ns, &tail) };
        }

        noinline fn sleepCall(ctx: *const E.Context, n: *const ast.Node, f: Fn) Error!V.Cell {
            const argument = try E.eval(ctx, n.b);
            if (argument == .null_value) return voidCell();
            const clock = ctx.session.clock orelse return error.ClockUnavailable;
            const start = clock() orelse return error.ClockUnavailable;
            const deadline: i64 = switch (f) {
                .pg_sleep => blk: {
                    const secs = argument.float8;
                    if (!(secs > 0)) return voidCell();
                    const span = secs * 1000000.0;
                    break :blk if (span >= 9.0e18) std.math.maxInt(i64) else start +| @as(i64, @intFromFloat(@ceil(span)));
                },
                .pg_sleep_for => try temporal.timestamptzPlus(start, argument.interval, &ctx.session.zone),
                else => argument.timestamptz,
            };
            // Relative sleeps measure elapsed time, so wall-clock corrections
            // cannot shorten or extend them. Absolute sleep_until retains its
            // wall-time deadline. Avoid duration*1000 overflow for huge delays.
            const monotonic = if (f == .pg_sleep_until) null else ctx.session.monotonic_clock;
            const origin = if (monotonic) |read| read() else start;
            const duration = deadline -| start;
            // Sleep in steps of at most 10 ms, polling for cancellation
            // (statement_timeout, cancel requests) between them; without a
            // sleep hook, wait on the clock and poll once a millisecond.
            var polled: i64 = 0;
            while (true) {
                const elapsed = if (monotonic) |read| @divFloor(read() -| origin, 1000) else
                    (clock() orelse return error.ClockUnavailable) -| origin;
                if (elapsed >= duration) break;
                if (ctx.session.sleep != null or elapsed -| polled >= 1000) {
                    if (ctx.session.control) |active| try active.checkpoint();
                    polled = elapsed;
                }
                const remaining: u64 = @intCast(duration -| elapsed);
                if (ctx.session.sleep) |pause| pause(@min(remaining, 10000));
            }
            return voidCell();
        }

        fn byteaBytes(bytes: []const u8) Error!V.Cell {
            if (bytes.len > config.text_bytes) return error.TextCapacity;
            var text: V.Text = .{ .len = bytes.len };
            @memcpy(text.bytes[0..bytes.len], bytes);
            return .{ .bytea = text };
        }

        /// pgcrypto and uuid-ossp (all strict).
        noinline fn extensionCall(ctx: *const E.Context, n: *const ast.Node, f: Fn) Error!V.Cell {
            var cells: [3]V.Cell = undefined;
            const evaluated = try arguments(ctx, n, &cells);
            if (evaluated.any_null) return .null_value;
            switch (f) {
                .digest, .hmac => {
                    const name = cells[evaluated.count - 1].text.slice();
                    const algorithm = pgcrypto.algorithmOf(name) orelse return describe(ctx, error.InvalidParameterValue, "Cannot use \"{s}\": No such hash algorithm", .{name});
                    var out: [64]u8 = undefined;
                    const length = if (f == .digest) pgcrypto.digest(algorithm, textOf(&cells[0]), &out) else pgcrypto.hmac(algorithm, textOf(&cells[0]), textOf(&cells[1]), &out);
                    return byteaBytes(out[0..length]);
                },
                .gen_random_bytes => {
                    const count = cells[0].integer;
                    if (count < 1 or count > 1024) {
                        if (ctx.session.report) |report| _ = report.begin(error.InvalidParameterValue).message("Length not in range", .{}).state("39000");
                        return error.InvalidParameterValue;
                    }
                    if (count > config.text_bytes) return error.TextCapacity;
                    var text: V.Text = .{ .len = @intCast(count) };
                    try strongRandom(ctx, text.bytes[0..text.len]);
                    return .{ .bytea = text };
                },
                .crypt => {
                    var out: [pgcrypto.crypt_bytes]u8 = undefined;
                    var failure: pgcrypto.CryptFailure = .none;
                    const result = pgcrypto.crypt(textOf(&cells[0]), textOf(&cells[1]), &out, &failure) catch |err| return switch (failure) {
                        .invalid_salt => describe(ctx, err, "invalid salt", .{}),
                        .unsupported_salt => describe(ctx, err, "crypt() with a DES or extended DES salt is not supported", .{}),
                        .none => err,
                    };
                    return E.textCell(result);
                },
                .gen_salt => {
                    var random_bytes: [16]u8 = undefined;
                    try strongRandom(ctx, &random_bytes);
                    var out: [32]u8 = undefined;
                    var failure: pgcrypto.SaltFailure = .none;
                    const rounds: ?i64 = if (evaluated.count == 2) cells[1].integer else null;
                    const salt = pgcrypto.genSalt(textOf(&cells[0]), rounds, &random_bytes, &out, &failure) catch |err| return switch (failure) {
                        .unknown => describe(ctx, err, "gen_salt: Unknown salt algorithm", .{}),
                        .rounds => describe(ctx, err, "gen_salt: Incorrect number of rounds", .{}),
                        .unsupported => describe(ctx, err, "gen_salt: DES and extended DES salts are not supported", .{}),
                        .none => err,
                    };
                    return E.textCell(salt);
                },
                .uuid_nil => return .{ .uuid = uuid_ossp.nil },
                .uuid_ns_dns => return .{ .uuid = uuid_ossp.ns_dns },
                .uuid_ns_url => return .{ .uuid = uuid_ossp.ns_url },
                .uuid_ns_oid => return .{ .uuid = uuid_ossp.ns_oid },
                .uuid_ns_x500 => return .{ .uuid = uuid_ossp.ns_x500 },
                .uuid_generate_v3, .uuid_generate_v5 => return .{ .uuid = uuid_ossp.nameBased(&cells[0].uuid, textOf(&cells[1]), f == .uuid_generate_v5) },
                .uuid_generate_v4 => {
                    var random_bytes: [16]u8 = undefined;
                    try strongRandom(ctx, &random_bytes);
                    return .{ .uuid = uuid_ossp.random(&random_bytes) };
                },
                .uuid_generate_v1, .uuid_generate_v1mc => {
                    var random_bytes: [8]u8 = undefined;
                    try strongRandom(ctx, &random_bytes);
                    const ns = try clockNs(ctx);
                    return .{ .uuid = uuid_ossp.timeBased(@divFloor(ns, 1000), &random_bytes) };
                },
                else => return error.UnsupportedStatement,
            }
        }

        /// pg_trgm.similarity_threshold (a custom setting; 0.3 unset).
        fn trigramThreshold(ctx: *const E.Context) f64 {
            const hook = ctx.session.engine orelse return pg_trgm.default_threshold;
            var out: [64]u8 = undefined;
            const reply = hook.call(hook.ptr, .current_setting, "pg_trgm.similarity_threshold", "", 0, 0, 1, &out) catch return pg_trgm.default_threshold;
            if (reply.null_value or reply.len == 0) return pg_trgm.default_threshold;
            return std.fmt.parseFloat(f64, out[0..reply.len]) catch pg_trgm.default_threshold;
        }

        /// pg_trgm (all strict).
        noinline fn trigramCall(ctx: *const E.Context, n: *const ast.Node, f: Fn) Error!V.Cell {
            var cells: [2]V.Cell = undefined;
            const evaluated = try arguments(ctx, n, &cells);
            if (evaluated.any_null) return .null_value;
            const control = ctx.session.control;
            switch (f) {
                .show_limit => return .{ .float4 = @floatCast(trigramThreshold(ctx)) },
                .set_limit => {
                    const limit = cells[0].float4;
                    if (!(limit >= 0 and limit <= 1)) return describe(ctx, error.InternalError, "wrong limit, should be between 0 and 1", .{});
                    const hook = ctx.session.engine orelse return error.UnsupportedStatement;
                    var shown: [32]u8 = undefined;
                    const text = std.fmt.bufPrint(&shown, "{d}", .{limit}) catch return error.TextCapacity;
                    var out: [64]u8 = undefined;
                    _ = try hook.call(hook.ptr, .set_config, "pg_trgm.similarity_threshold", text, 0, 0, 0, &out);
                    return .{ .float4 = limit };
                },
                .show_trgm => {
                    var trigrams: [pg_trgm.max_trigrams]pg_trgm.Trigram = undefined;
                    const count = try pg_trgm.generate(textOf(&cells[0]), &trigrams, control);
                    var shape: array_module.Shape = .{ .element = .text, .ndim = if (count == 0) 0 else 1 };
                    shape.dims[0] = @intCast(count);
                    var out: V.Text = .{};
                    var writer = try V.Arrays.Writer.begin(&out, &shape);
                    for (trigrams[0..count]) |*trigram| {
                        var shown: [8]u8 = undefined;
                        const element = try E.textCell(pg_trgm.showText(trigram, &shown));
                        try writer.append(&element);
                    }
                    return .{ .array = out };
                },
                else => {},
            }
            var left: [pg_trgm.max_trigrams]pg_trgm.Trigram = undefined;
            var right: [pg_trgm.max_trigrams]pg_trgm.Trigram = undefined;
            const left_count = try pg_trgm.generate(textOf(&cells[0]), &left, control);
            const right_count = try pg_trgm.generate(textOf(&cells[1]), &right, control);
            const result = pg_trgm.similarity(left[0..left_count], right[0..right_count]);
            return switch (f) {
                .similarity => .{ .float4 = result },
                .similarity_dist => .{ .float4 = 1.0 - result },
                else => .{ .boolean = @as(f64, result) >= trigramThreshold(ctx) },
            };
        }

        /// getWeights: a one-dimensional float4[] of at least four
        /// weights {D, C, B, A}, no NULLs; a negative weight takes the
        /// default, one above 1 is out of range.
        fn rankWeights(ctx: *const E.Context, cell: *const V.Cell, weights: *[4]f32) Error!void {
            const bytes = cell.array.slice();
            const layout = V.Arrays.shape(bytes);
            if (layout.ndim != 1) return describe(ctx, error.ArraySubscriptError, "array of weight must be one-dimensional", .{});
            if (layout.count() < 4) return describe(ctx, error.ArraySubscriptError, "array of weight is too short", .{});
            if (layout.has_nulls) return describe(ctx, error.NullValueNotAllowed, "array of weight must not contain nulls", .{});
            var reader = V.Arrays.Reader.init(bytes);
            var element: V.Cell = .null_value;
            for (weights, text_search_rank.default_weights) |*weight, default| {
                if (!reader.next(&element)) return error.ArraySubscriptError;
                const given: f32 = switch (element) {
                    .float4 => |value| value,
                    .float8 => |value| @floatCast(value),
                    .null_value => return describe(ctx, error.NullValueNotAllowed, "array of weight must not contain nulls", .{}),
                    else => return error.TypeMismatch,
                };
                weight.* = if (given >= 0) given else default;
                if (weight.* > 1.0) return describe(ctx, error.InvalidParameterValue, "weight out of range", .{});
            }
        }

        /// ts_rank / ts_rank_cd ([weights,] vector, query [, normalization]).
        noinline fn rankCall(ctx: *const E.Context, n: *const ast.Node, f: Fn) Error!V.Cell {
            const TS = Io.TextSearch;
            const R = text_search_rank.Rank(TS);
            var cells: [4]V.Cell = undefined;
            const evaluated = try arguments(ctx, n, &cells);
            if (evaluated.any_null) return .null_value;
            const weighted = cells[0] == .array;
            var weights = text_search_rank.default_weights;
            if (weighted) try rankWeights(ctx, &cells[0], &weights);
            const first: usize = if (weighted) 1 else 0;
            if (evaluated.count < first + 2) return error.UndefinedFunction;
            const method: i64 = if (evaluated.count > first + 2) cells[first + 2].integer else 0;
            var vector: TS.Vector = undefined;
            try TS.readVector(cells[first].tsvector.slice(), &vector);
            var query: TS.Query = .{};
            try TS.readQuery(cells[first + 1].tsquery.slice(), &query, .as_is);
            const result = if (f == .ts_rank) try R.rank(&weights, &vector, &query, method) else try R.rankCd(&weights, &vector, &query, method, ctx.session.control);
            return .{ .float4 = result };
        }

        /// websearch_to_tsquery([config,] text): one argument uses
        /// default_text_search_config.
        noinline fn webSearchCall(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            const TS = Io.TextSearch;
            var cells: [2]V.Cell = undefined;
            const evaluated = try arguments(ctx, n, &cells);
            if (evaluated.any_null) return .null_value;
            const default_config = evaluated.count == 1;
            const ts_config: TS.Configuration = if (default_config)
                (if (ctx.session.text_search_config == 0) .simple else .english)
            else
                try TS.configByName(cells[0].text.slice());
            var out: TS.Out = .{};
            try TS.webQuery(cells[if (default_config) 0 else 1].text.slice(), ts_config, &out);
            var text: V.Text = .{ .len = out.len };
            @memcpy(text.bytes[0..out.len], out.slice());
            return .{ .tsquery = text };
        }

        noinline fn xactCall(ctx: *const E.Context, n: *const ast.Node, f: Fn) Error!V.Cell {
            _ = n;
            const hook = ctx.session.engine orelse return error.UnsupportedStatement;
            var scratch: [1]u8 = undefined;
            const only_assigned = f == .txid_current_if_assigned or f == .pg_current_xact_id_if_assigned;
            const reply = try hook.call(hook.ptr, .xact_id, "", "", 0, 0, if (only_assigned) 1 else 0, &scratch);
            if (reply.null_value) return .null_value;
            if (f == .pg_current_xact_id or f == .pg_current_xact_id_if_assigned) return .{ .xid8 = @bitCast(reply.integer) };
            return .{ .integer = reply.integer };
        }
    };
}
