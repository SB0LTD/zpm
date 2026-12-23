//! Scalar type support functions of the types lane (Layer 0): the bit
//! string functions and operators of varbit.c (length, substring, overlay,
//! position, get_bit / set_bit, bit_count, & | # ~ << >> ||), the bytea
//! bit and byte accessors, float4send / float8send and the special
//! functions erf, erfc, gamma and lgamma (float_special.sig), the boolean
//! and money support functions (booleq ..., cashlarger, cashsmaller),
//! parse_ident and PostgreSQL's hash functions (hash_func.sig).
//!
//! The calls are functions_builtin.sig built-ins (`integer` bits 0-7 the
//! Fn); a hash call keeps its HashKind in bits 16-23 and bit 24 marks the
//! extended (seeded, int8) form. The binder (typeTypesBuiltin) types them.
const std = @import("std");
const types = @import("types.sig");
const ast = @import("ast.sig");
const value_module = @import("value.sig");
const builtin = @import("functions_builtin.sig");
const bit_string = @import("bit_string.sig");
const float_special = @import("float_special.sig");
const hash = @import("hash_func.sig");
const numeric = @import("numeric.sig");
const jsonb = @import("jsonb.sig");
const encoding = @import("encoding.sig");
const catalog = @import("catalog.sig");
const unicode = @import("unicode");
const Error = types.Error;
const Fn = builtin.Fn;
const none = ast.none;

/// The built-ins of this file by name (pg_catalog names).
const Entry = struct { name: []const u8, f: Fn };
const entries = [_]Entry{
    .{ .name = "get_bit", .f = .get_bit },           .{ .name = "set_bit", .f = .set_bit },
    .{ .name = "bit_count", .f = .bit_count },       .{ .name = "get_byte", .f = .get_byte },
    .{ .name = "set_byte", .f = .set_byte },         .{ .name = "float4send", .f = .float4send },
    .{ .name = "float8send", .f = .float8send },     .{ .name = "erf", .f = .erf },
    .{ .name = "erfc", .f = .erfc },                 .{ .name = "gamma", .f = .gamma },
    .{ .name = "lgamma", .f = .lgamma },             .{ .name = "booleq", .f = .booleq },
    .{ .name = "boolne", .f = .boolne },             .{ .name = "boollt", .f = .boollt },
    .{ .name = "boolgt", .f = .boolgt },             .{ .name = "boolle", .f = .boolle },
    .{ .name = "boolge", .f = .boolge },             .{ .name = "cashlarger", .f = .cashlarger },
    .{ .name = "cashsmaller", .f = .cashsmaller },   .{ .name = "parse_ident", .f = .parse_ident },
    .{ .name = "int2larger", .f = .int2larger },     .{ .name = "int2smaller", .f = .int2smaller },
    .{ .name = "int4larger", .f = .int4larger },     .{ .name = "int4smaller", .f = .int4smaller },
    .{ .name = "int8larger", .f = .int8larger },     .{ .name = "int8smaller", .f = .int8smaller },
    .{ .name = "to_bin", .f = .to_bin },             .{ .name = "to_oct", .f = .to_oct },
    .{ .name = "crc32", .f = .crc32 },               .{ .name = "crc32c", .f = .crc32c },
    .{ .name = "cash_words", .f = .cash_words },     .{ .name = "unistr", .f = .unistr },
    .{ .name = "unicode_assigned", .f = .unicode_assigned }, .{ .name = "unicode_version", .f = .unicode_version },
    .{ .name = "pg_lsn", .f = .pg_lsn_numeric },
    .{ .name = "convert_to", .f = .convert_to },    .{ .name = "convert_from", .f = .convert_from },
    .{ .name = "convert", .f = .convert_bytes },
};

pub fn lookup(name: []const u8) ?Fn {
    for (entries) |entry| if (types.same(name, entry.name)) return entry.f;
    if (hashLookup(name) != null) return .type_hash;
    return null;
}

/// Whether `f` is evaluated here.
pub fn owns(f: Fn) bool {
    return @intFromEnum(f) >= @intFromEnum(Fn.varbit_length) and @intFromEnum(f) <= @intFromEnum(Fn.type_hash);
}

// ---- hash functions --------------------------------------------------------

/// The argument type family of a hash function.
pub const HashKind = enum(u8) { int2, int4, int8, float4, float8, oid, char, name, text, bytea, bpchar, inet, macaddr, macaddr8, numeric, array, record, range, multirange, jsonb, uuid, time, timetz, interval, timestamp, pg_lsn, enumeration, aclitem, oidvector };

pub const HashSpec = struct { kind: HashKind, extended: bool };

const HashEntry = struct { name: []const u8, kind: HashKind, extended: []const u8 };
const hash_entries = [_]HashEntry{
    .{ .name = "hashint2", .kind = .int2, .extended = "hashint2extended" },
    .{ .name = "hashint4", .kind = .int4, .extended = "hashint4extended" },
    .{ .name = "hashint8", .kind = .int8, .extended = "hashint8extended" },
    .{ .name = "hashfloat4", .kind = .float4, .extended = "hashfloat4extended" },
    .{ .name = "hashfloat8", .kind = .float8, .extended = "hashfloat8extended" },
    .{ .name = "hashoid", .kind = .oid, .extended = "hashoidextended" },
    .{ .name = "hashchar", .kind = .char, .extended = "hashcharextended" },
    .{ .name = "hashname", .kind = .name, .extended = "hashnameextended" },
    .{ .name = "hashtext", .kind = .text, .extended = "hashtextextended" },
    .{ .name = "hashvarlena", .kind = .bytea, .extended = "hashvarlenaextended" },
    .{ .name = "hashbpchar", .kind = .bpchar, .extended = "hashbpcharextended" },
    .{ .name = "hashinet", .kind = .inet, .extended = "hashinetextended" },
    .{ .name = "hashmacaddr", .kind = .macaddr, .extended = "hashmacaddrextended" },
    .{ .name = "hashmacaddr8", .kind = .macaddr8, .extended = "hashmacaddr8extended" },
    .{ .name = "hash_numeric", .kind = .numeric, .extended = "hash_numeric_extended" },
    .{ .name = "hash_array", .kind = .array, .extended = "hash_array_extended" },
    .{ .name = "hash_record", .kind = .record, .extended = "hash_record_extended" },
    .{ .name = "hash_range", .kind = .range, .extended = "hash_range_extended" },
    .{ .name = "hash_multirange", .kind = .multirange, .extended = "hash_multirange_extended" },
    .{ .name = "jsonb_hash", .kind = .jsonb, .extended = "jsonb_hash_extended" },
    .{ .name = "uuid_hash", .kind = .uuid, .extended = "uuid_hash_extended" },
    .{ .name = "time_hash", .kind = .time, .extended = "time_hash_extended" },
    .{ .name = "timetz_hash", .kind = .timetz, .extended = "timetz_hash_extended" },
    .{ .name = "interval_hash", .kind = .interval, .extended = "interval_hash_extended" },
    .{ .name = "timestamp_hash", .kind = .timestamp, .extended = "timestamp_hash_extended" },
    .{ .name = "pg_lsn_hash", .kind = .pg_lsn, .extended = "pg_lsn_hash_extended" },
    .{ .name = "hashenum", .kind = .enumeration, .extended = "hashenumextended" },
    .{ .name = "hash_aclitem", .kind = .aclitem, .extended = "hash_aclitem_extended" },
    .{ .name = "hashoidvector", .kind = .oidvector, .extended = "hashoidvectorextended" },
};

pub fn hashLookup(name: []const u8) ?HashSpec {
    for (hash_entries) |entry| {
        if (types.same(name, entry.name)) return .{ .kind = entry.kind, .extended = false };
        if (types.same(name, entry.extended)) return .{ .kind = entry.kind, .extended = true };
    }
    return null;
}

pub fn hashSpecOf(n: *const ast.Node) HashSpec {
    const bits: u64 = @bitCast(n.integer);
    return .{ .kind = @enumFromInt(@as(u8, @truncate(bits >> 16))), .extended = (bits >> 24) & 1 != 0 };
}

pub fn hashBits(spec: HashSpec) i64 {
    return (@as(i64, @intFromEnum(spec.kind)) << 16) | (@as(i64, @intFromBool(spec.extended)) << 24);
}

/// The parameter type of a scalar hash family (null: polymorphic).
pub fn hashParameter(kind: HashKind) ?ast.Type {
    return switch (kind) {
        .int2 => .int2,
        .int4 => .int4,
        .int8 => .int8,
        .float4 => .float4,
        .float8 => .float8,
        .oid => .oid,
        .char => .pg_internal_char,
        .name => .name,
        .text => .text,
        .bytea => .bytea,
        .bpchar => .bpchar,
        .inet => .inet,
        .macaddr => .macaddr,
        .macaddr8 => .macaddr8,
        .numeric => .numeric,
        .jsonb => .jsonb,
        .uuid => .uuid,
        .time => .time,
        .timetz => .timetz,
        .interval => .interval,
        .timestamp => .timestamp,
        .pg_lsn => .pg_lsn,
        .aclitem => .aclitem,
        .oidvector => types.arrayType(.oid).?,
        .array, .record, .range, .multirange, .enumeration => null,
    };
}

// ---- bit string kernels ------------------------------------------------------

fn bitAt(b: anytype, index: usize) bool {
    return b.bytes[index / 8] & (@as(u8, 0x80) >> @intCast(index % 8)) != 0;
}

fn setBitAt(b: anytype, index: usize, on: bool) void {
    const mask = @as(u8, 0x80) >> @intCast(index % 8);
    if (on) b.bytes[index / 8] |= mask else b.bytes[index / 8] &= ~mask;
}

pub fn Eval(comptime config: types.Config, comptime E: type) type {
    const V = types.Values(config);
    const Io = value_module.Io(config);
    const Bits = V.BitString;
    return struct {
        fn node(ctx: *const E.Context, id: u16) *const ast.Node {
            return &ctx.pool.nodes[id];
        }

        fn describe(ctx: *const E.Context, err: Error, comptime format_text: []const u8, args: anytype) Error {
            if (ctx.session.report) |report| _ = report.begin(err).message(format_text, args);
            return err;
        }

        fn describeDetail(ctx: *const E.Context, err: Error, comptime format_text: []const u8, args: anytype, comptime detail_text: []const u8) Error {
            if (ctx.session.report) |report| _ = report.begin(err).message(format_text, args).detail(detail_text, .{});
            return err;
        }

        fn textOf(cell: *const V.Cell) []const u8 {
            return switch (cell.*) {
                .bpchar => |*value| value.slice(),
                .bytea => |*value| value.slice(),
                .text => |*value| value.slice(),
                else => "",
            };
        }

        /// The first bits of `source` from bit `start`, `count` bits long.
        fn slice(source: *const Bits, start: usize, count: usize) Bits {
            var out: Bits = .{ .len = count };
            for (0..count) |index| if (bitAt(source, start + index)) setBitAt(&out, index, true);
            return out;
        }

        fn concat(a: *const Bits, b: *const Bits) Error!Bits {
            if (a.len + b.len > Bits.max_bits) return error.TextCapacity;
            var out = a.*;
            out.len = a.len + b.len;
            for (0..b.len) |index| setBitAt(&out, a.len + index, bitAt(b, index));
            return out;
        }

        /// bitsubstring: 1-based start, an optional length.
        fn substring(ctx: *const E.Context, source: *const Bits, start: i64, length: ?i64) Error!Bits {
            const bitlen: i64 = @intCast(source.len);
            const s1 = @max(start, 1);
            var e1: i64 = undefined;
            if (length) |l| {
                if (l < 0) return describe(ctx, error.SubstringError, "negative substring length not allowed", .{});
                const sum = @addWithOverflow(@as(i32, @intCast(std.math.clamp(start, std.math.minInt(i32), std.math.maxInt(i32)))), @as(i32, @intCast(std.math.clamp(l, 0, std.math.maxInt(i32)))));
                e1 = if (sum[1] != 0) bitlen + 1 else @min(@as(i64, sum[0]), bitlen + 1);
            } else e1 = bitlen + 1;
            if (s1 > bitlen or e1 <= s1) return .{};
            return slice(source, @intCast(s1 - 1), @intCast(e1 - s1));
        }

        /// bytea_substring's byte range (1-based start, optional length).
        fn byteRange(ctx: *const E.Context, len: usize, start: i64, length: ?i64) Error!struct { start: usize, end: usize } {
            const total: i64 = @intCast(len);
            const s1 = @max(start, 1);
            var e1: i64 = total + 1;
            if (length) |l| {
                if (l < 0) return describe(ctx, error.SubstringError, "negative substring length not allowed", .{});
                const sum = start + l;
                if (sum <= std.math.maxInt(i32)) e1 = @min(sum, total + 1);
            }
            if (s1 > total or e1 <= s1) return .{ .start = 0, .end = 0 };
            return .{ .start = @intCast(s1 - 1), .end = @intCast(e1 - 1) };
        }

        fn sameLength(ctx: *const E.Context, a: *const Bits, b: *const Bits, comptime verb: []const u8) Error!void {
            if (a.len != b.len) return describe(ctx, error.StringDataLengthMismatch, "cannot " ++ verb ++ " bit strings of different sizes", .{});
        }

        fn shifted(source: *const Bits, amount_in: i64, left: bool) Bits {
            var amount = amount_in;
            var to_left = left;
            if (amount < 0) {
                amount = if (amount < -@as(i64, bit_string.max_length)) @as(i64, bit_string.max_length) else -amount;
                to_left = !to_left;
            }
            var out: Bits = .{ .len = source.len };
            const len: i64 = @intCast(source.len);
            if (amount >= len) return out;
            const shift: usize = @intCast(amount);
            if (to_left) {
                for (0..source.len - shift) |index| setBitAt(&out, index, bitAt(source, index + shift));
            } else {
                for (shift..source.len) |index| setBitAt(&out, index, bitAt(source, index - shift));
            }
            return out;
        }

        fn int32Of(cell: *const V.Cell) i64 {
            return cell.integer;
        }

        fn bytea(bytes: []const u8) Error!V.Cell {
            if (bytes.len > config.text_bytes) return error.TextCapacity;
            var text: V.Text = .{ .len = bytes.len };
            @memcpy(text.bytes[0..bytes.len], bytes);
            return .{ .bytea = text };
        }

        fn floatResult(ctx: *const E.Context, result: float_special.Result) Error!V.Cell {
            switch (result.failure) {
                .none => return .{ .float8 = result.value },
                .overflow => return describe(ctx, error.NumericValueOutOfRange, "value out of range: overflow", .{}),
                .underflow => return describe(ctx, error.NumericValueOutOfRange, "value out of range: underflow", .{}),
            }
        }

        pub noinline fn call(ctx: *const E.Context, n: *const ast.Node, f: Fn) Error!V.Cell {
            if (n.planned_null) return .null_value;
            var cells: [4]V.Cell = @splat(.null_value);
            var count: usize = 0;
            var item = n.b;
            while (item != none) : (item = node(ctx, item).next) {
                if (count == cells.len) return error.UndefinedFunction;
                cells[count] = try E.eval(ctx, item);
                count += 1;
            }
            for (cells[0..count]) |*cell| if (cell.* == .null_value) {
                // hash_record / hash_array of NULL is NULL too (strict).
                return .null_value;
            };
            switch (f) {
                // byteaoctetlen / bit_length(bytea): bytes, and bits.
                .varbit_length, .varbit_octet_length, .varbit_bit_length => if (cells[0] == .bytea) {
                    const bytes = cells[0].bytea.len;
                    return .{ .integer = @intCast(if (f == .varbit_bit_length) bytes * 8 else bytes) };
                },
                else => {},
            }
            switch (f) {
                .varbit_length, .varbit_bit_length => return .{ .integer = @intCast(cells[0].bits.len) },
                .varbit_octet_length => return .{ .integer = @intCast(bit_string.byteLength(cells[0].bits.len)) },

                .varbit_substring => return .{ .bits = try substring(ctx, &cells[0].bits, cells[1].integer, if (count == 3) cells[2].integer else null) },
                .varbit_overlay => {
                    const t1 = &cells[0].bits;
                    const t2 = &cells[1].bits;
                    const sp = cells[2].integer;
                    const sl: i64 = if (count == 4) cells[3].integer else @intCast(t2.len);
                    if (sp <= 0) return describe(ctx, error.SubstringError, "negative substring length not allowed", .{});
                    const end = sp + sl;
                    if (end > std.math.maxInt(i32) or end < std.math.minInt(i32)) return describe(ctx, error.NumericValueOutOfRange, "integer out of range", .{});
                    const s1 = try substring(ctx, t1, 1, sp - 1);
                    const s2 = try substring(ctx, t1, end, null);
                    const joined = try concat(&s1, t2);
                    return .{ .bits = try concat(&joined, &s2) };
                },
                .varbit_position => {
                    const str = &cells[0].bits;
                    const sub = &cells[1].bits;
                    if (str.len == 0 or sub.len > str.len) return .{ .integer = 0 };
                    if (sub.len == 0) return .{ .integer = 1 };
                    var start: usize = 0;
                    while (start + sub.len <= str.len) : (start += 1) {
                        var matched = true;
                        for (0..sub.len) |index| if (bitAt(str, start + index) != bitAt(sub, index)) {
                            matched = false;
                            break;
                        };
                        if (matched) return .{ .integer = @intCast(start + 1) };
                    }
                    return .{ .integer = 0 };
                },
                .get_bit => {
                    if (cells[0] == .bytea) {
                        const bytes = cells[0].bytea.slice();
                        const index = cells[1].integer;
                        const limit: i64 = @as(i64, @intCast(bytes.len)) * 8;
                        if (index < 0 or index >= limit) return describe(ctx, error.ArraySubscriptError, "index {d} out of valid range, 0..{d}", .{ index, limit - 1 });
                        const at: usize = @intCast(index);
                        return .{ .integer = (bytes[at / 8] >> @intCast(at % 8)) & 1 };
                    }
                    const bits = &cells[0].bits;
                    const index = cells[1].integer;
                    if (index < 0 or index >= bits.len) return describe(ctx, error.ArraySubscriptError, "bit index {d} out of valid range (0..{d})", .{ index, @as(i64, @intCast(bits.len)) - 1 });
                    return .{ .integer = @intFromBool(bitAt(bits, @intCast(index))) };
                },
                .set_bit => {
                    const new_bit = cells[2].integer;
                    if (cells[0] == .bytea) {
                        var out = cells[0].bytea;
                        const index = cells[1].integer;
                        const limit: i64 = @as(i64, @intCast(out.len)) * 8;
                        if (index < 0 or index >= limit) return describe(ctx, error.ArraySubscriptError, "index {d} out of valid range, 0..{d}", .{ index, limit - 1 });
                        if (new_bit != 0 and new_bit != 1) return describe(ctx, error.InvalidParameterValue, "new bit must be 0 or 1", .{});
                        const at: usize = @intCast(index);
                        var copy = try bytea(out.slice());
                        const mask = @as(u8, 1) << @intCast(at % 8);
                        if (new_bit == 1) copy.bytea.bytes[at / 8] |= mask else copy.bytea.bytes[at / 8] &= ~mask;
                        out = copy.bytea;
                        return .{ .bytea = out };
                    }
                    var bits = cells[0].bits;
                    const index = cells[1].integer;
                    if (index < 0 or index >= bits.len) return describe(ctx, error.ArraySubscriptError, "bit index {d} out of valid range (0..{d})", .{ index, @as(i64, @intCast(bits.len)) - 1 });
                    if (new_bit != 0 and new_bit != 1) return describe(ctx, error.InvalidParameterValue, "new bit must be 0 or 1", .{});
                    setBitAt(&bits, @intCast(index), new_bit == 1);
                    return .{ .bits = bits };
                },
                .bit_count => {
                    var total: i64 = 0;
                    const bytes = if (cells[0] == .bytea) cells[0].bytea.slice() else cells[0].bits.slice();
                    for (bytes) |byte| total += @popCount(byte);
                    return .{ .integer = total };
                },
                .get_byte => {
                    const bytes = cells[0].bytea.slice();
                    const index = cells[1].integer;
                    if (index < 0 or index >= bytes.len) return describe(ctx, error.ArraySubscriptError, "index {d} out of valid range, 0..{d}", .{ index, @as(i64, @intCast(bytes.len)) - 1 });
                    return .{ .integer = bytes[@intCast(index)] };
                },
                .set_byte => {
                    const bytes = cells[0].bytea.slice();
                    const index = cells[1].integer;
                    if (index < 0 or index >= bytes.len) return describe(ctx, error.ArraySubscriptError, "index {d} out of valid range, 0..{d}", .{ index, @as(i64, @intCast(bytes.len)) - 1 });
                    var copy = try bytea(bytes);
                    copy.bytea.bytes[@intCast(index)] = @truncate(@as(u64, @bitCast(cells[2].integer)));
                    return copy;
                },
                .varbit_and, .varbit_or, .varbit_xor => {
                    const a = &cells[0].bits;
                    const b = &cells[1].bits;
                    switch (f) {
                        .varbit_and => try sameLength(ctx, a, b, "AND"),
                        .varbit_or => try sameLength(ctx, a, b, "OR"),
                        else => try sameLength(ctx, a, b, "XOR"),
                    }
                    var out = a.*;
                    for (out.bytes[0..bit_string.byteLength(a.len)], b.bytes[0..bit_string.byteLength(a.len)]) |*x, y| x.* = switch (f) {
                        .varbit_and => x.* & y,
                        .varbit_or => x.* | y,
                        else => x.* ^ y,
                    };
                    return .{ .bits = out };
                },
                .varbit_not => {
                    var out = cells[0].bits;
                    for (out.bytes[0..bit_string.byteLength(out.len)]) |*x| x.* = ~x.*;
                    // VARBIT_PAD: the unused low bits stay zero.
                    if (out.len % 8 != 0) out.bytes[out.len / 8] &= @as(u8, 0xff) << @intCast(8 - out.len % 8);
                    return .{ .bits = out };
                },
                .varbit_shift_left, .varbit_shift_right => return .{ .bits = shifted(&cells[0].bits, cells[1].integer, f == .varbit_shift_left) },
                .varbit_concat => return .{ .bits = try concat(&cells[0].bits, &cells[1].bits) },
                .float4send => {
                    var buffer: [4]u8 = undefined;
                    std.mem.writeInt(u32, &buffer, @bitCast(cells[0].float4), .big);
                    return bytea(&buffer);
                },
                .float8send => {
                    var buffer: [8]u8 = undefined;
                    std.mem.writeInt(u64, &buffer, @bitCast(cells[0].float8), .big);
                    return bytea(&buffer);
                },
                .erf => return .{ .float8 = float_special.erf(cells[0].float8) },
                .erfc => return .{ .float8 = float_special.erfc(cells[0].float8) },
                .gamma => return floatResult(ctx, float_special.gamma(cells[0].float8)),
                .lgamma => return floatResult(ctx, float_special.lgamma(cells[0].float8)),
                .booleq, .boolne, .boollt, .boolgt, .boolle, .boolge => {
                    const a: u1 = @intFromBool(cells[0].boolean);
                    const b: u1 = @intFromBool(cells[1].boolean);
                    return .{ .boolean = switch (f) {
                        .booleq => a == b,
                        .boolne => a != b,
                        .boollt => a < b,
                        .boolgt => a > b,
                        .boolle => a <= b,
                        else => a >= b,
                    } };
                },
                .cashlarger => return if (cells[0].money > cells[1].money) cells[0] else cells[1],
                .cashsmaller => return if (cells[0].money < cells[1].money) cells[0] else cells[1],
                // int2/int4/int8 larger and smaller (int.c, int8.c).
                .int2larger, .int4larger, .int8larger => return if (cells[0].integer > cells[1].integer) cells[0] else cells[1],
                .int2smaller, .int4smaller, .int8smaller => return if (cells[0].integer < cells[1].integer) cells[0] else cells[1],
                .parse_ident => return parseIdent(ctx, textOf(&cells[0]), if (count == 2) cells[1].boolean else true),
                // A function-style cast: the argument is already converted.
                .type_cast => return cells[0],
                .cash_words => return cashWords(cells[0].money),
                .unistr => return unistr(ctx, textOf(&cells[0])),
                .unicode_assigned => {
                    const text = textOf(&cells[0]);
                    var at: usize = 0;
                    while (at < text.len) {
                        if (unicode.generalCategory(unicode.decode(text, &at)) == .Cn) return .{ .boolean = false };
                    }
                    return .{ .boolean = true };
                },
                .unicode_version => {
                    // PG_UNICODE_VERSION: major.minor.
                    const version = unicode.version;
                    const end = std.mem.lastIndexOfScalar(u8, version, '.') orelse version.len;
                    return E.textCell(version[0..end]);
                },
                .bytea_reverse => {
                    var copy = try bytea(cells[0].bytea.slice());
                    std.mem.reverse(u8, copy.bytea.bytes[0..copy.bytea.len]);
                    return copy;
                },
                .bytea_position => {
                    const str = cells[0].bytea.slice();
                    const pattern = cells[1].bytea.slice();
                    if (pattern.len == 0) return .{ .integer = 1 };
                    const found = std.mem.indexOf(u8, str, pattern) orelse return .{ .integer = 0 };
                    return .{ .integer = @intCast(found + 1) };
                },
                .bytea_substring => {
                    const bytes = cells[0].bytea.slice();
                    const range = try byteRange(ctx, bytes.len, cells[1].integer, if (count == 3) cells[2].integer else null);
                    return bytea(bytes[range.start..range.end]);
                },
                .bytea_overlay => {
                    const t1 = cells[0].bytea.slice();
                    const t2 = cells[1].bytea.slice();
                    const sp = cells[2].integer;
                    const sl: i64 = if (count == 4) cells[3].integer else @intCast(t2.len);
                    if (sp <= 0) return describe(ctx, error.SubstringError, "negative substring length not allowed", .{});
                    const end = sp + sl;
                    if (end > std.math.maxInt(i32) or end < std.math.minInt(i32)) return describe(ctx, error.NumericValueOutOfRange, "integer out of range", .{});
                    const head = try byteRange(ctx, t1.len, 1, sp - 1);
                    const tail = try byteRange(ctx, t1.len, end, null);
                    const total = (head.end - head.start) + t2.len + (tail.end - tail.start);
                    if (total > config.text_bytes) return error.TextCapacity;
                    var text: V.Text = .{ .len = total };
                    var at: usize = 0;
                    for ([_][]const u8{ t1[head.start..head.end], t2, t1[tail.start..tail.end] }) |piece| {
                        @memcpy(text.bytes[at..][0..piece.len], piece);
                        at += piece.len;
                    }
                    return .{ .bytea = text };
                },
                .bytea_btrim, .bytea_ltrim, .bytea_rtrim => {
                    var bytes = cells[0].bytea.slice();
                    const set = cells[1].bytea.slice();
                    if (f != .bytea_rtrim) while (bytes.len != 0 and std.mem.indexOfScalar(u8, set, bytes[0]) != null) {
                        bytes = bytes[1..];
                    };
                    if (f != .bytea_ltrim) while (bytes.len != 0 and std.mem.indexOfScalar(u8, set, bytes[bytes.len - 1]) != null) {
                        bytes = bytes[0 .. bytes.len - 1];
                    };
                    return bytea(bytes);
                },
                .to_bin, .to_oct => {
                    const wide = node(ctx, n.b).ty == .int8;
                    const raw: u64 = if (wide) @bitCast(cells[0].integer) else @as(u32, @truncate(@as(u64, @bitCast(cells[0].integer))));
                    var buffer: [64]u8 = undefined;
                    var at: usize = buffer.len;
                    var rest = raw;
                    const shift: u6 = if (f == .to_bin) 1 else 3;
                    const mask: u64 = if (f == .to_bin) 1 else 7;
                    while (true) {
                        at -= 1;
                        buffer[at] = '0' + @as(u8, @intCast(rest & mask));
                        rest >>= shift;
                        if (rest == 0) break;
                    }
                    return E.textCell(buffer[at..]);
                },
                .crc32, .crc32c => {
                    const polynomial: u32 = if (f == .crc32) 0xEDB88320 else 0x82F63B78;
                    var crc: u32 = 0xffffffff;
                    for (textOf(&cells[0])) |byte| {
                        crc ^= byte;
                        for (0..8) |_| crc = if (crc & 1 != 0) (crc >> 1) ^ polynomial else crc >> 1;
                    }
                    return .{ .integer = ~crc };
                },
                .type_hash => return hashCall(ctx, n, &cells[0], if (count == 2) @bitCast(cells[1].integer) else 0),
                .convert_to, .convert_from, .convert_bytes => return convertCall(ctx, f, &cells),
                .pg_lsn_numeric => {
                    // numeric_pg_lsn: rounded to an integer, 0 .. 2^64-1.
                    const x = &cells[0].numeric;
                    switch (x.special) {
                        .finite => {},
                        .nan => return describe(ctx, error.UnsupportedStatement, "cannot convert NaN to pg_lsn", .{}),
                        else => return describe(ctx, error.UnsupportedStatement, "cannot convert infinity to pg_lsn", .{}),
                    }
                    const rounded = numeric.Ops(config.numeric_digits).round(x, 0) catch return describe(ctx, error.NumericValueOutOfRange, "pg_lsn out of range", .{});
                    if (rounded.long) return describe(ctx, error.NumericValueOutOfRange, "pg_lsn out of range", .{});
                    const raw = rounded.coef();
                    if ((rounded.negative and raw != 0) or raw > 0xffffffffffffffff) return describe(ctx, error.NumericValueOutOfRange, "pg_lsn out of range", .{});
                    return .{ .pg_lsn = @intCast(raw) };
                },
                else => return error.UnsupportedStatement,
            }
        }

        // ---- unistr ------------------------------------------------------------

        fn hexRun(text: []const u8, at: usize, count: usize) ?u32 {
            if (at + count > text.len) return null;
            var value: u32 = 0;
            for (text[at..][0..count]) |byte| {
                const digit = std.fmt.charToDigit(byte, 16) catch return null;
                value = value * 16 + digit;
            }
            return value;
        }

        fn invalidPair(ctx: *const E.Context) Error {
            return describe(ctx, error.Syntax, "invalid Unicode surrogate pair", .{});
        }

        /// unistr (varlena.c): \XXXX, \+XXXXXX, \uXXXX and \UXXXXXXXX
        /// escapes (UTF-16 surrogate pairs joined) and \\.
        fn unistr(ctx: *const E.Context, text: []const u8) Error!V.Cell {
            var result: Io.Growing = undefined;
            result.init(ctx.session);
            var pair_first: u32 = 0;
            var at: usize = 0;
            while (at < text.len) {
                if (text[at] != '\\') {
                    if (pair_first != 0) {
                        result.discard();
                        return invalidPair(ctx);
                    }
                    result.out.byte(text[at]) catch |err| return result.failure(err);
                    at += 1;
                    continue;
                }
                if (at + 1 < text.len and text[at + 1] == '\\') {
                    result.out.byte('\\') catch |err| return result.failure(err);
                    at += 2;
                    continue;
                }
                var code: u32 = undefined;
                var width: usize = undefined;
                if (hexRun(text, at + 1, 4)) |value| {
                    code = value;
                    width = 5;
                } else if (at + 1 < text.len and text[at + 1] == 'u' and hexRun(text, at + 2, 4) != null) {
                    code = hexRun(text, at + 2, 4).?;
                    width = 6;
                } else if (at + 1 < text.len and text[at + 1] == '+' and hexRun(text, at + 2, 6) != null) {
                    code = hexRun(text, at + 2, 6).?;
                    width = 8;
                } else if (at + 1 < text.len and text[at + 1] == 'U' and hexRun(text, at + 2, 8) != null) {
                    code = hexRun(text, at + 2, 8).?;
                    width = 10;
                } else {
                    result.discard();
                    if (ctx.session.report) |report| _ = report.begin(error.Syntax).message("invalid Unicode escape", .{}).hint("Unicode escapes must be \\XXXX, \\+XXXXXX, \\uXXXX, or \\UXXXXXXXX.", .{});
                    return error.Syntax;
                }
                if (code == 0 or code > 0x10FFFF) {
                    result.discard();
                    return describe(ctx, error.InvalidParameterValue, "invalid Unicode code point: {X:0>4}", .{code});
                }
                const second = code >= 0xDC00 and code <= 0xDFFF;
                if (pair_first != 0) {
                    if (!second) {
                        result.discard();
                        return invalidPair(ctx);
                    }
                    code = 0x10000 + ((pair_first & 0x3FF) << 10) + (code & 0x3FF);
                    pair_first = 0;
                } else if (second) {
                    result.discard();
                    return invalidPair(ctx);
                }
                if (code >= 0xD800 and code <= 0xDBFF) {
                    pair_first = code;
                } else {
                    var buffer: [4]u8 = undefined;
                    const length = unicode.encode(@intCast(code), &buffer);
                    result.out.append(buffer[0..length]) catch |err| return result.failure(err);
                }
                at += width;
            }
            if (pair_first != 0) {
                result.discard();
                return invalidPair(ctx);
            }
            return .{ .text = try result.finish(ctx.session) };
        }

        // ---- cash_words --------------------------------------------------------

        const small_words = [_][]const u8{
            "zero",    "one",     "two",       "three",    "four",     "five",    "six",       "seven",
            "eight",   "nine",    "ten",       "eleven",   "twelve",   "thirteen", "fourteen", "fifteen",
            "sixteen", "seventeen", "eighteen", "nineteen", "twenty",  "thirty",  "forty",     "fifty",
            "sixty",   "seventy", "eighty",    "ninety",
        };

        fn tens(n: u64) []const u8 {
            return small_words[18 + n];
        }

        const Words = struct {
            bytes: [256]u8 = undefined,
            len: usize = 0,
            fn add(self: *Words, text: []const u8) void {
                @memcpy(self.bytes[self.len..][0..text.len], text);
                self.len += text.len;
            }
        };

        /// cash.c append_num_word: 0 .. 999 in words.
        fn numWord(out: *Words, value: u64) void {
            const tu = value % 100;
            if (value <= 20) return out.add(small_words[value]);
            if (tu == 0) {
                out.add(small_words[value / 100]);
                return out.add(" hundred");
            }
            if (value > 99) {
                out.add(small_words[value / 100]);
                out.add(" hundred ");
                if (tu < 20 and !(value % 10 == 0 and tu > 10)) out.add("and ");
            }
            if (value % 10 == 0 and tu > 10) {
                out.add(tens(tu / 10));
            } else if (tu < 20) {
                out.add(small_words[tu]);
            } else {
                out.add(tens(tu / 10));
                out.add(" ");
                out.add(small_words[tu % 10]);
            }
        }

        /// cash_words: the amount in English words, capitalized.
        fn cashWords(value: i64) Error!V.Cell {
            var out: Words = .{};
            if (value < 0) out.add("minus ");
            const magnitude: u64 = @abs(value);
            const dollars = magnitude / 100;
            const groups = [_]struct { divisor: u64, word: []const u8 }{
                .{ .divisor = 100000000000000000, .word = " quadrillion " },
                .{ .divisor = 100000000000000, .word = " trillion " },
                .{ .divisor = 100000000000, .word = " billion " },
                .{ .divisor = 100000000, .word = " million " },
                .{ .divisor = 100000, .word = " thousand " },
            };
            for (groups) |group| {
                const part = (magnitude / group.divisor) % 1000;
                if (part == 0) continue;
                numWord(&out, part);
                out.add(group.word);
            }
            const hundreds = dollars % 1000;
            if (hundreds != 0) numWord(&out, hundreds);
            if (dollars == 0) out.add("zero");
            out.add(if (dollars == 1) " dollar and " else " dollars and ");
            const cents = magnitude % 100;
            numWord(&out, cents);
            out.add(if (cents == 1) " cent" else " cents");
            out.bytes[0] = std.ascii.toUpper(out.bytes[0]);
            return E.textCell(out.bytes[0..out.len]);
        }

        // ---- parse_ident -----------------------------------------------------

        fn identStart(c: u8) bool {
            return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_' or c >= 0x80;
        }

        fn identCont(c: u8) bool {
            return identStart(c) or (c >= '0' and c <= '9') or c == '$';
        }

        fn scannerSpace(c: u8) bool {
            return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == '\x0c' or c == '\x0b';
        }

        fn invalidIdent(ctx: *const E.Context, input: []const u8, comptime detail: ?[]const u8) Error {
            const report = ctx.session.report orelse return error.InvalidParameterValue;
            const builder = report.begin(error.InvalidParameterValue).message("string is not a valid identifier: \"{s}\"", .{input});
            if (detail) |text| _ = builder.detail(text, .{});
            return error.InvalidParameterValue;
        }

        /// parse_ident (misc.c): the dot-separated parts of a qualified
        /// name, unquoted parts folded to lower case.
        fn parseIdent(ctx: *const E.Context, input: []const u8, strict: bool) Error!V.Cell {
            var parts: [64][]const u8 = undefined;
            var quoted: [64]bool = undefined;
            var count: usize = 0;
            var at: usize = 0;
            var after_dot = false;
            // An embedded NUL ends the C string.
            const end = std.mem.indexOfScalar(u8, input, 0) orelse input.len;
            const text = input[0..end];
            while (at < text.len and scannerSpace(text[at])) at += 1;
            while (true) {
                var missing = true;
                if (at < text.len and text[at] == '"') {
                    const start = at + 1;
                    var scan = start;
                    while (true) {
                        const close = std.mem.indexOfScalarPos(u8, text, scan, '"') orelse return invalidIdent(ctx, input, "String has unclosed double quotes.");
                        if (close + 1 < text.len and text[close + 1] == '"') {
                            scan = close + 2;
                            continue;
                        }
                        scan = close;
                        break;
                    }
                    if (scan == start) return invalidIdent(ctx, input, "Quoted identifier must not be empty.");
                    if (count == parts.len) return error.TextCapacity;
                    parts[count] = text[start..scan];
                    quoted[count] = true;
                    count += 1;
                    at = scan + 1;
                    missing = false;
                } else if (at < text.len and identStart(text[at])) {
                    const start = at;
                    at += 1;
                    while (at < text.len and identCont(text[at])) at += 1;
                    if (count == parts.len) return error.TextCapacity;
                    parts[count] = text[start..at];
                    quoted[count] = false;
                    count += 1;
                    missing = false;
                }
                if (missing) {
                    if (at < text.len and text[at] == '.') return invalidIdent(ctx, input, "No valid identifier before \".\".");
                    if (after_dot) return invalidIdent(ctx, input, "No valid identifier after \".\".");
                    return invalidIdent(ctx, input, null);
                }
                while (at < text.len and scannerSpace(text[at])) at += 1;
                if (at < text.len and text[at] == '.') {
                    after_dot = true;
                    at += 1;
                    while (at < text.len and scannerSpace(text[at])) at += 1;
                } else if (at >= text.len) {
                    break;
                } else {
                    if (strict) return invalidIdent(ctx, input, null);
                    break;
                }
            }
            var result: V.Text = .{};
            var writer = try Io.arrayWriter(&result, &.{ .element = .text, .ndim = 1, .dims = .{ @intCast(count), 0, 0, 0, 0, 0 } }, ctx.session);
            var buffer: [1024]u8 = undefined;
            for (parts[0..count], quoted[0..count]) |part, is_quoted| {
                var length: usize = 0;
                var index: usize = 0;
                while (index < part.len) : (index += 1) {
                    if (length == buffer.len) return error.TextCapacity;
                    var c = part[index];
                    if (is_quoted) {
                        // A doubled quote stands for one.
                        if (c == '"') index += 1;
                    } else if (c >= 'A' and c <= 'Z') c += 'a' - 'A';
                    buffer[length] = c;
                    length += 1;
                }
                // A part longer than a cell is copied from the buffer.
                const cell: V.Cell = .{ .text = V.Text.fromValueBytes(buffer[0..length]) };
                try writer.append(&cell);
            }
            try Io.finishArray(&writer, ctx.session);
            return .{ .array = result };
        }

        // ---- hashing ---------------------------------------------------------

        fn unhashable(ctx: *const E.Context, ty: types.Type, extended: bool) Error {
            const name = types.sqlTypeName(types.dataTypeOf(ty));
            if (extended) return describe(ctx, error.UndefinedFunction, "could not identify an extended hash function for type {s}", .{name});
            return describe(ctx, error.UndefinedFunction, "could not identify a hash function for type {s}", .{name});
        }

        fn hashCall(ctx: *const E.Context, n: *const ast.Node, cell: *const V.Cell, seed: u64) Error!V.Cell {
            const spec = hashSpecOf(n);
            const ty = node(ctx, n.b).ty;
            const value = if (spec.kind == .oidvector) try oidvectorHash(cell, seed) else try hashValue(ctx, cell, ty, seed, spec.extended);
            if (spec.extended) return .{ .integer = @bitCast(value) };
            return .{ .integer = @as(i32, @bitCast(@as(u32, @truncate(value)))) };
        }

        /// pg_convert behind convert_to(text, name), convert_from(bytea,
        /// name) and convert(bytea, name, name); the server encoding is
        /// UTF8.
        fn convertCall(ctx: *const E.Context, f: Fn, cells: []const V.Cell) Error!V.Cell {
            const source: u8 = switch (f) {
                .convert_to => encoding.utf8,
                else => catalog.encodingId(textOf(&cells[1])) orelse return describe(ctx, error.InvalidParameterValue, "invalid source encoding name \"{s}\"", .{textOf(&cells[1])}),
            };
            const target: u8 = switch (f) {
                .convert_to => catalog.encodingId(textOf(&cells[1])) orelse return describe(ctx, error.InvalidParameterValue, "invalid destination encoding name \"{s}\"", .{textOf(&cells[1])}),
                .convert_from => encoding.utf8,
                else => catalog.encodingId(textOf(&cells[2])) orelse return describe(ctx, error.InvalidParameterValue, "invalid destination encoding name \"{s}\"", .{textOf(&cells[2])}),
            };
            const input = textOf(&cells[0]);
            var buffer: [config.text_bytes]u8 = undefined;
            switch (encoding.convert(source, target, input, &buffer)) {
                .bytes => |bytes| return if (f == .convert_from) E.textCell(bytes) else bytea(bytes),
                .failure => |failure| {
                    var list: [64]u8 = undefined;
                    const names = catalog.encoding_names;
                    return switch (failure.kind) {
                        .invalid => describe(ctx, error.CharacterNotInRepertoire, "invalid byte sequence for encoding \"{s}\": {s}", .{ names[failure.encoding], encoding.byteList(input[failure.at..][0..failure.len], &list) }),
                        .untranslatable => describe(ctx, error.UntranslatableCharacter, "character with byte sequence {s} in encoding \"{s}\" has no equivalent in encoding \"{s}\"", .{ encoding.byteList(input[failure.at..][0..failure.len], &list), names[failure.encoding], names[failure.target] }),
                        .no_conversion => describe(ctx, error.UndefinedFunction, "default conversion function for encoding \"{s}\" to \"{s}\" does not exist", .{ names[failure.encoding], names[failure.target] }),
                        .unsupported => describe(ctx, error.UnsupportedStatement, "conversion from {s} to {s} is not supported", .{ names[failure.encoding], names[failure.target] }),
                        .capacity => error.TextCapacity,
                    };
                },
            }
        }

        /// JB_FARRAY / JB_FOBJECT as jsonb_hash (32-bit) or
        /// jsonb_hash_extended (both halves) folds them.
        fn jsonbContainerFlag(tag: jsonb.Tag, extended: bool) u64 {
            const flag: u64 = if (tag == .array) 0x40000000 else 0x20000000;
            return if (extended) (flag << 32) | flag else flag;
        }

        /// JsonbHashScalarValue[Extended] over every scalar, key and
        /// container start of the value at `at`.
        fn jsonbHashValue(ctx: *const E.Context, bytes: []const u8, at: usize, state: *u64, seed: u64, extended: bool) Error!void {
            const tag: jsonb.Tag = @enumFromInt(bytes[at]);
            switch (tag) {
                .array, .object => {
                    state.* ^= jsonbContainerFlag(tag, extended);
                    var members = jsonb.Members.init(bytes, at);
                    while (members.next()) |member| {
                        if (tag == .object) jsonbFold(state, if (extended) hash.bytesExtended(member.key, seed) else hash.bytesExtended(member.key, 0), extended);
                        try jsonbHashValue(ctx, bytes, member.value, state, seed, extended);
                    }
                },
                .null_value => jsonbFold(state, if (extended) seed +% 1 else 1, extended),
                .true_value, .false_value => {
                    const flag: u32 = if (tag == .true_value) 0x02 else 0x04;
                    jsonbFold(state, if (extended and seed != 0) hash.uint32Extended(flag, seed) else flag, extended);
                },
                .string => jsonbFold(state, hash.bytesExtended(jsonb.stringAt(bytes, at), if (extended) seed else 0), extended),
                .number => {
                    const cell: V.Cell = .{ .numeric = jsonb.numberAt(bytes, at) };
                    var buffer: [Io.format_bytes]u8 = undefined;
                    const text = try Io.format(&cell, false, ctx.session, &buffer);
                    jsonbFold(state, hash.numericExtended(text, if (extended) seed else 0), extended);
                },
            }
        }

        /// pg_rotate_left32 (or ROTATE_HIGH_AND_LOW_32BITS) then xor.
        fn jsonbFold(state: *u64, value: u64, extended: bool) void {
            if (extended) {
                state.* = ((state.* << 1) & 0xfffffffefffffffe) | ((state.* >> 31) & 0x100000001);
                state.* ^= value;
            } else {
                const low: u32 = @truncate(state.*);
                state.* = std.math.rotl(u32, low, 1) ^ @as(u32, @truncate(value));
            }
        }

        /// The extended hash of `cell` (a value of `ty`) under `seed`; its
        /// low 32 bits under seed 0 are the standard hash.
        /// hashoidvector[extended]: hash_any over the vector's OIDs.
        fn oidvectorHash(cell: *const V.Cell, seed: u64) Error!u64 {
            if (cell.* == .null_value) return 0;
            var buffer: [config.text_bytes]u8 = undefined;
            var len: usize = 0;
            var reader = V.Arrays.Reader.init(cell.array.slice());
            var element: V.Cell = undefined;
            while (reader.next(&element)) {
                if (len + 4 > buffer.len) return error.TextCapacity;
                const oid: u32 = if (element == .integer) @truncate(@as(u64, @bitCast(element.integer))) else 0;
                std.mem.writeInt(u32, buffer[len..][0..4], oid, .little);
                len += 4;
            }
            return hash.bytesExtended(buffer[0..len], seed);
        }

        fn hashValue(ctx: *const E.Context, cell: *const V.Cell, ty: types.Type, seed: u64, extended: bool) Error!u64 {
            try ctx.session.checkpoint();
            switch (cell.*) {
                .null_value => return 0,
                .integer => |v| return switch (ty) {
                    .int8 => hash.int8Extended(v, seed),
                    else => hash.uint32Extended(@truncate(@as(u64, @bitCast(v))), seed),
                },
                // hashenum: the label's pg_enum OID (hash_uint32).
                .enum_value => |v| {
                    const hook = ctx.session.domains orelse return error.UnsupportedStatement;
                    const label_oid = hook.enum_oid orelse return error.UnsupportedStatement;
                    return hash.uint32Extended(try label_oid(hook.ptr, v.type_oid, v.key), seed);
                },
                .boolean => |v| return hash.uint32Extended(@intFromBool(v), seed),
                .pg_internal_char => |v| return hash.uint32Extended(@bitCast(@as(i32, @as(i8, @bitCast(v)))), seed),
                .float4 => |v| return hash.float8Extended(v, seed),
                .float8 => |v| return hash.float8Extended(v, seed),
                .date => |v| return hash.uint32Extended(@bitCast(v), seed),
                .time, .timestamp, .timestamptz, .money => |v| return hash.int8Extended(v, seed),
                .pg_lsn, .xid8, .tid => |v| return hash.int8Extended(@bitCast(v), seed),
                .timetz => |v| return hash.int8Extended(v.us, seed) ^ hash.uint32Extended(@bitCast(v.zone), seed),
                .interval => |v| {
                    const span: i128 = @as(i128, v.us) + @as(i128, v.days) * 86400000000 + @as(i128, v.months) * 30 * 86400000000;
                    return hash.int8Extended(@truncate(span), seed);
                },
                .uuid => |*v| return hash.bytesExtended(v, seed),
                .macaddr => |*v| return hash.bytesExtended(v, seed),
                .macaddr8 => |*v| return hash.bytesExtended(v, seed),
                .inet => |*v| {
                    var buffer: [18]u8 = undefined;
                    // inet_struct: family (PGSQL_AF_INET 2 / PGSQL_AF_INET6 3), bits, address.
                    buffer[0] = if (v.family == 4) 2 else 3;
                    buffer[1] = v.bits;
                    const size: usize = if (v.family == 4) 4 else 16;
                    @memcpy(buffer[2..][0..size], v.address[0..size]);
                    return hash.bytesExtended(buffer[0 .. size + 2], seed);
                },
                .text, .bytea, .xml => |*v| return hash.bytesExtended(v.slice(), seed),
                .bpchar => |*v| {
                    var bytes = v.slice();
                    while (bytes.len != 0 and bytes[bytes.len - 1] == ' ') bytes = bytes[0 .. bytes.len - 1];
                    return hash.bytesExtended(bytes, seed);
                },
                .numeric => {
                    var buffer: [Io.format_bytes]u8 = undefined;
                    const text = try Io.format(cell, false, ctx.session, &buffer);
                    return hash.numericExtended(text, seed);
                },
                .jsonb => |*v| {
                    // jsonb_hash / jsonb_hash_extended: the iterator's tokens
                    // folded in document order (an empty root container: 0).
                    const bytes = v.slice();
                    if (bytes.len == 0) return 0;
                    const tag = jsonb.tagOf(bytes);
                    if ((tag == .array or tag == .object) and jsonb.countAt(bytes, 0) == 0) return 0;
                    var state: u64 = 0;
                    // A top-level scalar is a one-element raw scalar array.
                    if (tag != .array and tag != .object) state ^= jsonbContainerFlag(.array, extended);
                    try jsonbHashValue(ctx, bytes, 0, &state, seed, extended);
                    return state;
                },
                .array => |*v| {
                    var reader = V.Arrays.Reader.init(v.slice());
                    const element_ty = types.typeOfData(reader.element);
                    if (!hashable(element_ty)) return unhashable(ctx, element_ty, extended);
                    var result: u64 = 1;
                    var element: V.Cell = undefined;
                    while (reader.next(&element)) {
                        const element_hash = if (element == .null_value) 0 else try hashValue(ctx, &element, element_ty, seed, extended);
                        result = (result << 5) -% result +% element_hash;
                    }
                    return if (extended) result else result & 0xffffffff;
                },
                .record => |*v| {
                    var reader = V.Records.Reader.init(v.slice());
                    var field: V.Records.Field = .{};
                    var result: u64 = 0;
                    while (reader.next(&field)) {
                        const field_ty = types.typeOfData(field.data_type);
                        if (!hashable(field_ty)) return unhashable(ctx, field_ty, extended);
                        const field_hash = if (field.cell == .null_value) 0 else try hashValue(ctx, &field.cell, field_ty, seed, extended);
                        result = (result << 5) -% result +% field_hash;
                    }
                    return if (extended) result else result & 0xffffffff;
                },
                .range => |*v| return hashRange(ctx, v.slice(), seed, extended),
                .multirange => |*v| {
                    var it = V.Multiranges.iterate(v.slice());
                    var result: u64 = 1;
                    while (it.nextBytes()) |raw| {
                        const range_hash = try hashRange(ctx, raw, seed, extended);
                        result = (result << 5) -% result +% range_hash;
                    }
                    return if (extended) result else result & 0xffffffff;
                },
                else => return unhashable(ctx, ty, extended),
            }
        }

        fn hashable(ty: types.Type) bool {
            return switch (ty) {
                .bit, .varbit, .point, .box, .xml, .json, .tsvector, .tsquery, .unknown => false,
                else => true,
            };
        }

        /// hash_range_extended: the flags, then the bounds (ROTATE).
        fn hashRange(ctx: *const E.Context, raw: []const u8, seed: u64, extended: bool) Error!u64 {
            const range = V.Ranges.decode(raw);
            const flags: u32 = raw[1];
            const subtype = types.typeOfData(range.subtype);
            const lower: u64 = if (range.empty or range.lower.infinite) 0 else try hashValue(ctx, &range.lower.value, subtype, seed, extended);
            const upper: u64 = if (range.empty or range.upper.infinite) 0 else try hashValue(ctx, &range.upper.value, subtype, seed, extended);
            if (extended) {
                var result = hash.uint32Extended(flags, seed);
                result ^= lower;
                result = hash.rotateHalves(result);
                result ^= upper;
                return result;
            }
            var result: u32 = hash.uint32(flags);
            result ^= @truncate(lower);
            result = std.math.rotl(u32, result, 1);
            result ^= @truncate(upper);
            return result;
        }
    };
}
