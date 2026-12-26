//! Type modifiers of user base types (round 22, limits lane; Layer 0).
//!
//! `widget(42,13)` runs the type's typmod_in function over the constants
//! written after its name (parse_type.c typenameTypeMod) and format_type
//! prints the stored modifier through typmod_out. A base type may borrow
//! the modifier functions of numeric, varchar and bpchar (CREATE TYPE
//! resolves them by OID): those are here, with PostgreSQL's limits and
//! messages (numeric.c, varchar.c anychar_typmodin, arrayutils.c
//! ArrayGetIntegerTypmods). A modifier function of the user's own cannot
//! be called: it takes cstring[].
const std = @import("std");
const types = @import("types.sig");
const lexer = @import("lexer.sig");
const Error = types.Error;

/// Message of a refused modifier; empty when the error's own text serves.
pub const Failure = struct {
    bytes: [128]u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const Failure) []const u8 {
        return self.bytes[0..self.len];
    }

    fn set(self: *Failure, err: Error, comptime format: []const u8, args: anytype) Error {
        const written = std.fmt.bufPrint(&self.bytes, format, args) catch return err;
        self.len = written.len;
        return err;
    }
};

const numeric_in = 2917;
const numeric_out = 2918;
const varchar_in = 2915;
const varchar_out = 2916;
const bpchar_in = 2913;
const bpchar_out = 2914;
const header_bytes = 4;
const max_attribute_bytes = 10 * 1024 * 1024;

/// typmod_in `function` of the list whose `(` is at `at` in `source`.
pub fn parse(function: u32, source: []const u8, at: usize, failure: *Failure) Error!i32 {
    var values: [3]i32 = undefined;
    var count: usize = 0;
    var tokens: lexer.Tokenizer = .{ .source = source, .position = at + 1, .text_limit = source.len };
    while (true) {
        var token = try tokens.next();
        var negative = false;
        if (token.kind == .symbol and token.symbol == .minus) {
            negative = true;
            token = try tokens.next();
        }
        const written = switch (token.kind) {
            .integer, .decimal, .word, .string => source[token.start..token.end],
            else => return failure.set(error.Syntax, "type modifiers must be simple constants or identifiers", .{}),
        };
        const separator = try tokens.next();
        const last = separator.kind == .symbol and separator.symbol == .rparen;
        if (!last and !(separator.kind == .symbol and separator.symbol == .comma)) return failure.set(error.Syntax, "type modifiers must be simple constants or identifiers", .{});
        var digits: [64]u8 = undefined;
        const text_value = std.fmt.bufPrint(&digits, "{s}{s}", .{ if (negative) "-" else "", written }) catch return error.InvalidTextRepresentation;
        const value = std.fmt.parseInt(i64, std.mem.trim(u8, text_value, " "), 10) catch
            return failure.set(error.InvalidTextRepresentation, "invalid input syntax for type integer: \"{s}\"", .{text_value});
        const narrow = std.math.cast(i32, value) orelse
            return failure.set(error.NumericValueOutOfRange, "value \"{s}\" is out of range for type integer", .{text_value});
        if (count < values.len) values[count] = narrow;
        count += 1;
        if (last) break;
    }
    return switch (function) {
        numeric_in => numeric(values[0..@min(count, values.len)], failure),
        varchar_in => character("varchar", values[0..@min(count, values.len)], failure),
        bpchar_in => character("char", values[0..@min(count, values.len)], failure),
        else => error.UnsupportedStatement,
    };
}

fn numeric(values: []const i32, failure: *Failure) Error!i32 {
    if (values.len == 0 or values.len > 2) return failure.set(error.InvalidParameterValue, "invalid NUMERIC type modifier", .{});
    const precision = values[0];
    const scale = if (values.len == 2) values[1] else 0;
    if (precision < 1 or precision > 1000) return failure.set(error.InvalidParameterValue, "NUMERIC precision {d} must be between 1 and 1000", .{precision});
    if (scale < -1000 or scale > 1000) return failure.set(error.InvalidParameterValue, "NUMERIC scale {d} must be between -1000 and 1000", .{scale});
    return ((precision << 16) | (scale & 0x7ff)) + header_bytes;
}

fn character(comptime name: []const u8, values: []const i32, failure: *Failure) Error!i32 {
    if (values.len != 1) return failure.set(error.InvalidParameterValue, "invalid type modifier", .{});
    if (values[0] < 1) return failure.set(error.InvalidParameterValue, "length for type " ++ name ++ " must be at least 1", .{});
    if (values[0] > max_attribute_bytes) return failure.set(error.InvalidParameterValue, "length for type " ++ name ++ " cannot exceed {d}", .{max_attribute_bytes});
    return values[0] + header_bytes;
}

/// typmod_out `function` of `typmod` into `out` (format_type.c
/// printTypmod): `(n)` without a function; null for one not here.
pub fn text(function: u32, typmod: i32, out: []u8) Error!?usize {
    const written = switch (function) {
        0 => std.fmt.bufPrint(out, "({d})", .{typmod}),
        numeric_out => if (typmod >= header_bytes) std.fmt.bufPrint(out, "({d},{d})", .{ ((typmod - header_bytes) >> 16) & 0xffff, (((typmod - header_bytes) & 0x7ff) ^ 1024) - 1024 }) else return 0,
        varchar_out, bpchar_out => if (typmod > header_bytes) std.fmt.bufPrint(out, "({d})", .{typmod - header_bytes}) else return 0,
        else => return null,
    } catch return error.TextCapacity;
    return written.len;
}
