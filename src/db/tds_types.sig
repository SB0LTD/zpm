//! TDS parameter and bulk-load values: TYPE_INFO, every value encoding of
//! TDS 7.2-7.4 (fixed, byte, short and long lengths, PLP, SQL_VARIANT) and
//! their SQL and text forms.
//!
//! A value reaches the engine as SQL text (rpc parameters) or as a COPY
//! field (bulk load); this file is the only place that names engine types.
//! Values never lose digits silently except where SQL Server's type is
//! finer than RAMSQL's: DATETIME2(7), TIME(7) and DATETIMEOFFSET(7) keep
//! 100 ns and RAMSQL microseconds; they round half up.
//! Source: Microsoft [MS-TDS], sections 2.2.5.4-2.2.5.6.
const std = @import("std");
const wire = @import("tds_wire.sig");
const Error = wire.Error;
const Cursor = wire.Cursor;

/// Days from 0001-01-01 to 1900-01-01 and to 2000-01-01.
const days_1900: i32 = 693595;
pub const days_2000: i32 = 730119;
const last_day: i32 = 3652058;
const ticks_per_second: u64 = 10000000;
const ticks_per_day: u64 = 86400 * ticks_per_second;

pub const max_precision = 38;

pub const Token = struct {
    pub const null_type = 0x1f;
    pub const guid = 0x24;
    pub const intn = 0x26;
    pub const date = 0x28;
    pub const time = 0x29;
    pub const datetime2 = 0x2a;
    pub const datetimeoffset = 0x2b;
    pub const int1 = 0x30;
    pub const bit = 0x32;
    pub const int2 = 0x34;
    pub const int4 = 0x38;
    pub const smalldatetime = 0x3a;
    pub const flt4 = 0x3b;
    pub const money = 0x3c;
    pub const datetime = 0x3d;
    pub const flt8 = 0x3e;
    pub const bitn = 0x68;
    pub const decimaln = 0x6a;
    pub const numericn = 0x6c;
    pub const fltn = 0x6d;
    pub const moneyn = 0x6e;
    pub const datetimn = 0x6f;
    pub const smallmoney = 0x7a;
    pub const int8 = 0x7f;
    pub const variant = 0x62;
    pub const image = 0x22;
    pub const text = 0x23;
    pub const ntext = 0x63;
    pub const varbinary = 0xa5;
    pub const varchar = 0xa7;
    pub const binary = 0xad;
    pub const char = 0xaf;
    pub const nvarchar = 0xe7;
    pub const nchar = 0xef;
    pub const xml = 0xf1;
    pub const table = 0xf3;
};

const LengthKind = enum { none, fixed, byte, short, long, plp };

pub const Type = struct {
    token: u8 = Token.null_type,
    length: LengthKind = .none,
    /// Fixed size, or the declared maximum of a variable one.
    size: u32 = 0,
    precision: u8 = 0,
    scale: u8 = 0,
    /// The narrow character data is UTF-8 (collation flag fUTF8).
    utf8: bool = false,
    /// Narrow bytes above 0x7f have a known (Windows-1252) meaning.
    latin: bool = true,
};

pub const Decimal = struct { negative: bool = false, magnitude: u128 = 0, scale: u8 = 0 };
/// 100 ns ticks since midnight, shown with `scale` fraction digits.
pub const Time = struct { ticks: u64 = 0, scale: u8 = 7 };
/// Days since 0001-01-01 and a time; UTC for DATETIMEOFFSET.
pub const Stamp = struct { days: i32 = 0, ticks: u64 = 0, scale: u8 = 7 };

/// Character and binary values borrow the packet or the caller's scratch.
pub const Value = union(enum) {
    null_value: void,
    integer: i64,
    boolean: bool,
    real: f32,
    float: f64,
    decimal: Decimal,
    utf16: []const u8,
    utf8: []const u8,
    narrow: []const u8,
    binary: []const u8,
    uuid: [16]u8,
    date: i32,
    time: Time,
    stamp: Stamp,
    zoned: Stamp,
};

fn fixed(token: u8, size: u32) Type {
    return .{ .token = token, .length = .fixed, .size = size };
}

fn collated(result: *Type, bytes: []const u8) void {
    // LCID in the low 20 bits, fUTF8 at bit 26 (MS-TDS 2.2.5.1.2).
    result.utf8 = bytes[3] & 0x04 != 0;
    const lcid = @as(u32, bytes[0]) | (@as(u32, bytes[1]) << 8);
    result.latin = lcid == 0 or lcid == 0x0409;
}

fn validScale(scale: u64) Error!u8 {
    if (scale > 7) return error.MalformedPacket;
    return @intCast(scale);
}

/// Reads a TYPE_INFO. A UDT is refused (UnsupportedValue) and a
/// table-valued parameter names itself through Type.token == Token.table.
pub fn readType(cursor: *Cursor) Error!Type {
    const token: u8 = @intCast(try cursor.number(1));
    switch (token) {
        Token.null_type => return fixed(token, 0),
        Token.int1, Token.bit => return fixed(token, 1),
        Token.int2 => return fixed(token, 2),
        Token.int4, Token.smalldatetime, Token.flt4, Token.smallmoney => return fixed(token, 4),
        Token.money, Token.datetime, Token.flt8, Token.int8 => return fixed(token, 8),
        Token.date => return .{ .token = token, .length = .byte, .size = 3 },
        Token.time, Token.datetime2, Token.datetimeoffset => {
            const scale = try validScale(try cursor.number(1));
            return .{ .token = token, .length = .byte, .size = 10, .scale = scale };
        },
        Token.guid, Token.intn, Token.bitn, Token.fltn, Token.moneyn, Token.datetimn => {
            const size: u32 = @intCast(try cursor.number(1));
            const valid = switch (token) {
                Token.guid => size == 16,
                Token.intn => size == 1 or size == 2 or size == 4 or size == 8,
                Token.bitn => size == 1,
                else => size == 4 or size == 8,
            };
            if (!valid) return error.MalformedPacket;
            return .{ .token = token, .length = .byte, .size = size };
        },
        Token.decimaln, Token.numericn => {
            const size: u32 = @intCast(try cursor.number(1));
            const precision: u8 = @intCast(try cursor.number(1));
            const scale: u8 = @intCast(try cursor.number(1));
            if (size > 17 or precision == 0 or precision > max_precision or scale > precision) return error.MalformedPacket;
            return .{ .token = token, .length = .byte, .size = size, .precision = precision, .scale = scale };
        },
        Token.varbinary, Token.binary => {
            const size: u32 = @intCast(try cursor.number(2));
            if (size == 0xffff and token == Token.varbinary) return .{ .token = token, .length = .plp, .size = size };
            if (size > 8000) return error.MalformedPacket;
            return .{ .token = token, .length = .short, .size = size };
        },
        Token.varchar, Token.char, Token.nvarchar, Token.nchar => {
            const size: u32 = @intCast(try cursor.number(2));
            var result: Type = .{ .token = token, .length = .short, .size = size };
            collated(&result, try cursor.take(5));
            if (size == 0xffff and (token == Token.varchar or token == Token.nvarchar)) {
                result.length = .plp;
            } else if (size > 8000 or ((token == Token.nvarchar or token == Token.nchar) and size % 2 != 0)) return error.MalformedPacket;
            return result;
        },
        Token.image => return .{ .token = token, .length = .long, .size = @intCast(try cursor.number(4)) },
        Token.text, Token.ntext => {
            var result: Type = .{ .token = token, .length = .long, .size = @intCast(try cursor.number(4)) };
            collated(&result, try cursor.take(5));
            return result;
        },
        Token.variant => return .{ .token = token, .length = .long, .size = @intCast(try cursor.number(4)) },
        Token.xml => {
            const schema = try cursor.number(1);
            if (schema > 1) return error.MalformedPacket;
            if (schema == 1) {
                // Database, owner and schema collection names: XML is text here.
                _ = try cursor.take(@intCast(try cursor.number(1) * 2));
                _ = try cursor.take(@intCast(try cursor.number(1) * 2));
                _ = try cursor.take(@intCast(try cursor.number(2) * 2));
            }
            return .{ .token = token, .length = .plp, .size = 0xffff };
        },
        Token.table => return .{ .token = token },
        0xf0 => return error.UnsupportedValue, // CLR UDT
        else => return error.UnsupportedRpc,
    }
}

/// PLP chunks. One chunk is borrowed from the packet; more are joined in
/// `scratch` (a chunk may end inside a character). Null: SQL NULL.
fn readChunks(cursor: *Cursor, scratch: []u8) Error!?[]const u8 {
    const total = try cursor.number(8);
    if (total == 0xffffffffffffffff) return null;
    const unknown = total == 0xfffffffffffffffe;
    var first: []const u8 = "";
    var written: usize = 0;
    var chunks: usize = 0;
    while (true) {
        const count: usize = @intCast(try cursor.number(4));
        if (count == 0) break;
        const chunk = try cursor.take(count);
        chunks += 1;
        if (chunks == 1) {
            first = chunk;
            continue;
        }
        if (chunks == 2) try wire.append(scratch, &written, first);
        try wire.append(scratch, &written, chunk);
    }
    const bytes = if (chunks < 2) first else scratch[0..written];
    if (!unknown and total != bytes.len) return error.MalformedPacket;
    return bytes;
}

/// Reads one TYPE_VARBYTE. `in_row`: TEXT, NTEXT and IMAGE carry a text
/// pointer (bulk-load rows), not only a length (RPC parameters).
pub fn readValue(cursor: *Cursor, kind: *const Type, in_row: bool, scratch: []u8) Error!Value {
    const bytes: []const u8 = switch (kind.length) {
        .none => return error.UnsupportedRpc,
        .fixed => blk: {
            if (kind.size == 0) return .null_value;
            break :blk try cursor.take(kind.size);
        },
        .byte => blk: {
            const count: usize = @intCast(try cursor.number(1));
            if (count == 0) return .null_value;
            if (count > kind.size) return error.MalformedPacket;
            break :blk try cursor.take(count);
        },
        .short => blk: {
            const count: usize = @intCast(try cursor.number(2));
            if (count == 0xffff) return .null_value;
            if (count > kind.size) return error.MalformedPacket;
            break :blk try cursor.take(count);
        },
        .plp => (try readChunks(cursor, scratch)) orelse return .null_value,
        .long => blk: {
            if (kind.token == Token.variant) {
                const count: usize = @intCast(try cursor.number(4));
                if (count == 0) return .null_value;
                return variantValue(try cursor.take(count));
            }
            if (in_row) {
                const pointer: usize = @intCast(try cursor.number(1));
                if (pointer == 0) return .null_value;
                _ = try cursor.take(pointer);
                _ = try cursor.take(8); // timestamp
            }
            const count: usize = @intCast(try cursor.number(4));
            if (count == 0xffffffff) return .null_value;
            break :blk try cursor.take(count);
        },
    };
    return decode(kind, bytes);
}

/// SQL_VARIANT: base type, its properties, then the bare value.
fn variantValue(source: []const u8) Error!Value {
    var cursor: Cursor = .{ .source = source };
    const token: u8 = @intCast(try cursor.number(1));
    const properties = try cursor.take(@intCast(try cursor.number(1)));
    var kind: Type = .{ .token = token, .length = .fixed };
    switch (token) {
        Token.time, Token.datetime2, Token.datetimeoffset => {
            if (properties.len != 1) return error.MalformedPacket;
            kind.scale = try validScale(properties[0]);
        },
        Token.decimaln, Token.numericn => {
            if (properties.len != 2 or properties[0] > max_precision or properties[1] > properties[0]) return error.MalformedPacket;
            kind.precision = properties[0];
            kind.scale = properties[1];
        },
        Token.varchar, Token.char, Token.nvarchar, Token.nchar => {
            if (properties.len != 7) return error.MalformedPacket;
            collated(&kind, properties[0..5]);
        },
        Token.varbinary, Token.binary => if (properties.len != 2) return error.MalformedPacket,
        Token.guid, Token.int1, Token.bit, Token.int2, Token.int4, Token.smalldatetime, Token.flt4, Token.money, Token.datetime, Token.flt8, Token.smallmoney, Token.int8, Token.date => if (properties.len != 0) return error.MalformedPacket,
        else => return error.UnsupportedValue,
    }
    return decode(&kind, source[cursor.position..]);
}

fn timeTicks(bytes: []const u8, scale: u8) Error!u64 {
    const expected: usize = if (scale <= 2) 3 else if (scale <= 4) 4 else 5;
    if (bytes.len != expected) return error.MalformedPacket;
    var ticks = wire.le(bytes);
    for (scale..7) |_| ticks *= 10;
    if (ticks >= ticks_per_day) return error.MalformedPacket;
    return ticks;
}

fn dateOf(bytes: []const u8) Error!i32 {
    const days: i32 = @intCast(wire.le(bytes));
    if (days > last_day) return error.MalformedPacket;
    return days;
}

fn decode(kind: *const Type, bytes: []const u8) Error!Value {
    switch (kind.token) {
        Token.intn, Token.int1, Token.int2, Token.int4, Token.int8 => {
            const raw = if (bytes.len <= 8) wire.le(bytes) else return error.MalformedPacket;
            return .{ .integer = switch (bytes.len) {
                1 => @intCast(raw), // TINYINT is unsigned
                2 => @as(i16, @bitCast(@as(u16, @intCast(raw)))),
                4 => @as(i32, @bitCast(@as(u32, @intCast(raw)))),
                8 => @bitCast(raw),
                else => return error.MalformedPacket,
            } };
        },
        Token.bitn, Token.bit => {
            if (bytes.len != 1 or bytes[0] > 1) return error.MalformedPacket;
            return .{ .boolean = bytes[0] == 1 };
        },
        Token.fltn, Token.flt4, Token.flt8 => {
            if (bytes.len == 4) {
                const value: f32 = @bitCast(@as(u32, @intCast(wire.le(bytes))));
                if (!std.math.isFinite(value)) return error.UnsupportedValue;
                return .{ .real = value };
            }
            if (bytes.len != 8) return error.MalformedPacket;
            const value: f64 = @bitCast(wire.le(bytes));
            if (!std.math.isFinite(value)) return error.UnsupportedValue;
            return .{ .float = value };
        },
        Token.decimaln, Token.numericn => {
            if (bytes.len < 2 or bytes.len > 17 or bytes[0] > 1) return error.MalformedPacket;
            var magnitude: u128 = 0;
            var index = bytes.len;
            while (index > 1) {
                index -= 1;
                magnitude = (magnitude << 8) | bytes[index];
            }
            return .{ .decimal = .{ .negative = bytes[0] == 0 and magnitude != 0, .magnitude = magnitude, .scale = kind.scale } };
        },
        Token.moneyn, Token.money, Token.smallmoney => {
            const units: i64 = if (bytes.len == 4)
                @as(i32, @bitCast(@as(u32, @intCast(wire.le(bytes)))))
            else if (bytes.len == 8)
                @bitCast((wire.le(bytes[0..4]) << 32) | wire.le(bytes[4..8]))
            else
                return error.MalformedPacket;
            return .{ .decimal = .{ .negative = units < 0, .magnitude = @abs(units), .scale = 4 } };
        },
        Token.datetimn, Token.datetime, Token.smalldatetime => {
            if (bytes.len == 4) {
                const minutes = wire.le(bytes[2..4]);
                if (minutes >= 1440) return error.MalformedPacket;
                return .{ .stamp = .{ .days = days_1900 + @as(i32, @intCast(wire.le(bytes[0..2]))), .ticks = minutes * 60 * ticks_per_second, .scale = 0 } };
            }
            if (bytes.len != 8) return error.MalformedPacket;
            const offset: i32 = @bitCast(@as(u32, @intCast(wire.le(bytes[0..4]))));
            const units = wire.le(bytes[4..8]);
            // 1753-01-01 through 9999-12-31, 1/300 s shown as .000/.003/.007.
            if (offset < -53690 or offset > last_day - days_1900 or units >= 86400 * 300) return error.MalformedPacket;
            return .{ .stamp = .{ .days = days_1900 + offset, .ticks = ((units * 10 + 1) / 3) * 10000, .scale = 3 } };
        },
        Token.guid => {
            if (bytes.len != 16) return error.MalformedPacket;
            return .{ .uuid = swapUuid(bytes[0..16].*) };
        },
        Token.date => {
            if (bytes.len != 3) return error.MalformedPacket;
            return .{ .date = try dateOf(bytes) };
        },
        Token.time => return .{ .time = .{ .ticks = try timeTicks(bytes, kind.scale), .scale = kind.scale } },
        Token.datetime2 => {
            if (bytes.len < 6) return error.MalformedPacket;
            const split = bytes.len - 3;
            return .{ .stamp = .{ .days = try dateOf(bytes[split..]), .ticks = try timeTicks(bytes[0..split], kind.scale), .scale = kind.scale } };
        },
        Token.datetimeoffset => {
            if (bytes.len < 8) return error.MalformedPacket;
            const split = bytes.len - 5;
            // The date and time are UTC; the offset only says how the
            // client shows them, and TIMESTAMPTZ keeps the instant.
            const offset: i16 = @bitCast(@as(u16, @intCast(wire.le(bytes[split + 3 ..]))));
            if (offset < -840 or offset > 840) return error.MalformedPacket;
            return .{ .zoned = .{ .days = try dateOf(bytes[split..][0..3]), .ticks = try timeTicks(bytes[0..split], kind.scale), .scale = kind.scale } };
        },
        Token.nvarchar, Token.nchar, Token.ntext, Token.xml => {
            if (bytes.len % 2 != 0) return error.MalformedPacket;
            return .{ .utf16 = bytes };
        },
        Token.varchar, Token.char, Token.text => {
            if (kind.utf8) return .{ .utf8 = bytes };
            if (!kind.latin) for (bytes) |byte| {
                if (byte >= 0x80) return error.UnsupportedValue;
            };
            return .{ .narrow = bytes };
        },
        Token.varbinary, Token.binary, Token.image => return .{ .binary = bytes },
        else => return error.UnsupportedValue,
    }
}

/// GUID bytes: the first three groups are little-endian on the wire.
pub fn swapUuid(source: [16]u8) [16]u8 {
    var out = source;
    for ([_]usize{ 3, 2, 1, 0, 5, 4, 7, 6 }, 0..) |from, to| out[to] = source[from];
    return out;
}

// ---- declared types --------------------------------------------------------

pub const Family = enum { integer, boolean, text, numeric, real, float, money, date, time, stamp, zoned, uuid, binary, any };

/// A parameter's declared type.
pub const Declared = struct {
    family: Family = .any,
    /// Integers: 1, 2, 4 or 8 bytes. Characters and binaries: the declared
    /// length, 0 for max.
    size: u16 = 0,
    precision: u8 = 0,
    scale: u8 = 0,
};

fn skipSpace(source: []const u8, position: *usize) void {
    position.* = wire.skipBlank(source, position.*);
}

fn takeWord(source: []const u8, position: *usize) []const u8 {
    const start = position.*;
    while (position.* < source.len and wire.nameByte(source[position.*])) position.* += 1;
    return source[start..position.*];
}

/// `int` or `[int]`.
fn takeTypeWord(source: []const u8, position: *usize) Error![]const u8 {
    const bracket = position.* < source.len and source[position.*] == '[';
    if (bracket) position.* += 1;
    const word = takeWord(source, position);
    if (!bracket) return word;
    if (position.* == source.len or source[position.*] != ']') return error.UnsupportedRpc;
    position.* += 1;
    return word;
}

/// Parses a T-SQL type name with its arguments at `position`.
pub fn parseDeclared(source: []const u8, position: *usize) Error!Declared {
    skipSpace(source, position);
    var word = try takeTypeWord(source, position);
    if (position.* < source.len and source[position.*] == '.') {
        if (!wire.equal(word, "sys")) return error.UnsupportedRpc;
        position.* += 1;
        word = try takeTypeWord(source, position);
    }
    var result: Declared = .{};
    const Named = struct { name: []const u8, kind: Declared };
    const table = [_]Named{
        .{ .name = "int", .kind = .{ .family = .integer, .size = 4 } },
        .{ .name = "integer", .kind = .{ .family = .integer, .size = 4 } },
        .{ .name = "bigint", .kind = .{ .family = .integer, .size = 8 } },
        .{ .name = "smallint", .kind = .{ .family = .integer, .size = 2 } },
        .{ .name = "tinyint", .kind = .{ .family = .integer, .size = 1 } },
        .{ .name = "bit", .kind = .{ .family = .boolean } },
        .{ .name = "boolean", .kind = .{ .family = .boolean } },
        .{ .name = "nvarchar", .kind = .{ .family = .text } },
        .{ .name = "nchar", .kind = .{ .family = .text } },
        .{ .name = "varchar", .kind = .{ .family = .text } },
        .{ .name = "char", .kind = .{ .family = .text } },
        .{ .name = "text", .kind = .{ .family = .text } },
        .{ .name = "ntext", .kind = .{ .family = .text } },
        .{ .name = "xml", .kind = .{ .family = .text } },
        .{ .name = "sysname", .kind = .{ .family = .text, .size = 128 } },
        .{ .name = "decimal", .kind = .{ .family = .numeric, .precision = 18 } },
        .{ .name = "dec", .kind = .{ .family = .numeric, .precision = 18 } },
        .{ .name = "numeric", .kind = .{ .family = .numeric, .precision = 18 } },
        .{ .name = "real", .kind = .{ .family = .real } },
        .{ .name = "float", .kind = .{ .family = .float } },
        .{ .name = "money", .kind = .{ .family = .money, .precision = 19, .scale = 4 } },
        .{ .name = "smallmoney", .kind = .{ .family = .money, .precision = 10, .scale = 4 } },
        .{ .name = "date", .kind = .{ .family = .date } },
        .{ .name = "time", .kind = .{ .family = .time, .scale = 7 } },
        .{ .name = "datetime2", .kind = .{ .family = .stamp, .scale = 7 } },
        .{ .name = "datetime", .kind = .{ .family = .stamp, .scale = 3 } },
        .{ .name = "smalldatetime", .kind = .{ .family = .stamp, .scale = 0 } },
        .{ .name = "datetimeoffset", .kind = .{ .family = .zoned, .scale = 7 } },
        .{ .name = "uniqueidentifier", .kind = .{ .family = .uuid } },
        .{ .name = "varbinary", .kind = .{ .family = .binary } },
        .{ .name = "binary", .kind = .{ .family = .binary } },
        .{ .name = "image", .kind = .{ .family = .binary } },
        .{ .name = "sql_variant", .kind = .{} },
    };
    for (table) |entry| {
        if (!wire.equal(word, entry.name)) continue;
        result = entry.kind;
        break;
    } else return error.UnsupportedRpc;
    skipSpace(source, position);
    if (position.* == source.len or source[position.*] != '(') return result;
    position.* += 1;
    var arguments: [2]u32 = @splat(0);
    var maximum = false;
    var count: usize = 0;
    while (true) {
        skipSpace(source, position);
        const argument = takeWord(source, position);
        if (argument.len == 0 or count == arguments.len) return error.MalformedPacket;
        if (wire.equal(argument, "max")) {
            maximum = true;
        } else for (argument) |digit| {
            if (digit < '0' or digit > '9' or arguments[count] > 8000) return error.MalformedPacket;
            arguments[count] = arguments[count] * 10 + digit - '0';
        }
        count += 1;
        skipSpace(source, position);
        if (position.* == source.len) return error.MalformedPacket;
        const separator = source[position.*];
        position.* += 1;
        if (separator == ')') break;
        if (separator != ',') return error.MalformedPacket;
    }
    switch (result.family) {
        .text, .binary => {
            if (count != 1) return error.MalformedPacket;
            if (maximum) result.size = 0 else {
                if (arguments[0] == 0 or arguments[0] > 8000) return error.UnsupportedRpc;
                result.size = @intCast(arguments[0]);
            }
        },
        .numeric => {
            if (maximum or arguments[0] == 0 or arguments[0] > max_precision or arguments[1] > arguments[0]) return error.UnsupportedRpc;
            result.precision = @intCast(arguments[0]);
            result.scale = @intCast(arguments[1]);
        },
        .float => {
            if (maximum or count != 1 or arguments[0] == 0 or arguments[0] > 53) return error.UnsupportedRpc;
            if (arguments[0] <= 24) result.family = .real;
        },
        .time, .stamp, .zoned => {
            if (maximum or count != 1 or arguments[0] > 7) return error.UnsupportedRpc;
            result.scale = @intCast(arguments[0]);
        },
        else => return error.UnsupportedRpc,
    }
    return result;
}

/// The declared type of a parameter that came without a declaration.
pub fn declaredOf(kind: *const Type) Declared {
    return switch (kind.token) {
        Token.intn, Token.int1, Token.int2, Token.int4, Token.int8 => .{ .family = .integer, .size = @intCast(kind.size) },
        Token.bitn, Token.bit => .{ .family = .boolean },
        Token.fltn, Token.flt4, Token.flt8 => .{ .family = if (kind.size == 4) .real else .float },
        Token.decimaln, Token.numericn => .{ .family = .numeric, .precision = kind.precision, .scale = kind.scale },
        Token.moneyn, Token.money, Token.smallmoney => .{ .family = .money, .precision = 19, .scale = 4 },
        Token.datetimn, Token.datetime, Token.smalldatetime => .{ .family = .stamp, .scale = if (kind.size == 4) 0 else 3 },
        Token.date => .{ .family = .date },
        Token.time => .{ .family = .time, .scale = kind.scale },
        Token.datetime2 => .{ .family = .stamp, .scale = kind.scale },
        Token.datetimeoffset => .{ .family = .zoned, .scale = kind.scale },
        Token.guid => .{ .family = .uuid },
        Token.varbinary, Token.binary, Token.image => .{ .family = .binary },
        Token.variant, Token.null_type => .{},
        else => .{ .family = .text },
    };
}

/// How a spliced literal is written: the engine's own type names and
/// boolean constants, or T-SQL's (a SQL Server dialect that parses
/// T-SQL alone, where TIMESTAMP is a row version and TRUE a column).
pub const Names = enum { engine, tsql };

/// The name of a declared type (CAST targets).
pub fn appendTypeName(target: []u8, position: *usize, declared: Declared, names: Names) Error!void {
    if (names == .tsql) return appendTsqlName(target, position, declared);
    switch (declared.family) {
        .integer => try wire.append(target, position, switch (declared.size) {
            1, 2 => "SMALLINT",
            8 => "BIGINT",
            else => "INTEGER",
        }),
        .boolean => try wire.append(target, position, "BOOLEAN"),
        .text, .any => try wire.append(target, position, "TEXT"),
        .numeric => {
            try wire.append(target, position, "NUMERIC(");
            try wire.appendNumber(target, position, declared.precision);
            try wire.append(target, position, ",");
            try wire.appendNumber(target, position, declared.scale);
            try wire.append(target, position, ")");
        },
        .real => try wire.append(target, position, "REAL"),
        .float => try wire.append(target, position, "DOUBLE PRECISION"),
        // MONEY keeps four digits in SQL Server and two in RAMSQL.
        .money => try wire.append(target, position, "NUMERIC(19,4)"),
        .date => try wire.append(target, position, "DATE"),
        .time => {
            try wire.append(target, position, "TIME(");
            try wire.appendNumber(target, position, @min(declared.scale, 6));
            try wire.append(target, position, ")");
        },
        .stamp => {
            try wire.append(target, position, "TIMESTAMP(");
            try wire.appendNumber(target, position, @min(declared.scale, 6));
            try wire.append(target, position, ") WITHOUT TIME ZONE");
        },
        .zoned => {
            try wire.append(target, position, "TIMESTAMP(");
            try wire.appendNumber(target, position, @min(declared.scale, 6));
            try wire.append(target, position, ") WITH TIME ZONE");
        },
        .uuid => try wire.append(target, position, "UUID"),
        .binary => try wire.append(target, position, "BYTEA"),
    }
}

fn appendTsqlName(target: []u8, position: *usize, declared: Declared) Error!void {
    try wire.append(target, position, switch (declared.family) {
        .integer => switch (declared.size) {
            1 => "TINYINT",
            2 => "SMALLINT",
            8 => "BIGINT",
            else => "INT",
        },
        .boolean => "BIT",
        .text, .any => "NVARCHAR(MAX)",
        .numeric => "DECIMAL(",
        .real => "REAL",
        .float => "FLOAT",
        .money => "DECIMAL(19,4)",
        .date => "DATE",
        .time => "TIME(",
        .stamp => "DATETIME2(",
        .zoned => "DATETIMEOFFSET(",
        .uuid => "UNIQUEIDENTIFIER",
        .binary => "VARBINARY(MAX)",
    });
    switch (declared.family) {
        .numeric => {
            try wire.appendNumber(target, position, declared.precision);
            try wire.append(target, position, ",");
            try wire.appendNumber(target, position, declared.scale);
        },
        .time, .stamp, .zoned => try wire.appendNumber(target, position, @min(declared.scale, 6)),
        else => return,
    }
    try wire.append(target, position, ")");
}

// ---- text ------------------------------------------------------------------

const cp1252 = [32]u16{
    0x20ac, 0x81,   0x201a, 0x0192, 0x201e, 0x2026, 0x2020, 0x2021, 0x02c6, 0x2030, 0x0160, 0x2039, 0x0152, 0x8d,   0x017d, 0x8f,
    0x90,   0x2018, 0x2019, 0x201c, 0x201d, 0x2022, 0x2013, 0x2014, 0x02dc, 0x2122, 0x0161, 0x203a, 0x0153, 0x9d,   0x017e, 0x0178,
};

fn appendPoint(target: []u8, position: *usize, point: u21, quoted: bool) Error!void {
    if (point == 0) return error.UnsupportedValue; // no SQL text holds it
    if (quoted and point == '\'') return wire.append(target, position, "''");
    var bytes: [4]u8 = undefined;
    const count: usize = if (point < 0x80) 1 else if (point < 0x800) 2 else if (point < 0x10000) 3 else 4;
    switch (count) {
        1 => bytes[0] = @intCast(point),
        2 => {
            bytes[0] = 0xc0 | @as(u8, @intCast(point >> 6));
            bytes[1] = 0x80 | @as(u8, @intCast(point & 0x3f));
        },
        3 => {
            bytes[0] = 0xe0 | @as(u8, @intCast(point >> 12));
            bytes[1] = 0x80 | @as(u8, @intCast((point >> 6) & 0x3f));
            bytes[2] = 0x80 | @as(u8, @intCast(point & 0x3f));
        },
        else => {
            bytes[0] = 0xf0 | @as(u8, @intCast(point >> 18));
            bytes[1] = 0x80 | @as(u8, @intCast((point >> 12) & 0x3f));
            bytes[2] = 0x80 | @as(u8, @intCast((point >> 6) & 0x3f));
            bytes[3] = 0x80 | @as(u8, @intCast(point & 0x3f));
        },
    }
    return wire.append(target, position, bytes[0..count]);
}

fn appendUtf16(target: []u8, position: *usize, source: []const u8, quoted: bool) Error!void {
    var at: usize = 0;
    while (at < source.len) {
        var point: u21 = @intCast(wire.le(source[at..][0..2]));
        at += 2;
        if (point >= 0xd800 and point <= 0xdbff) {
            if (at == source.len) return error.InvalidUnicode;
            const low: u21 = @intCast(wire.le(source[at..][0..2]));
            at += 2;
            if (low < 0xdc00 or low > 0xdfff) return error.InvalidUnicode;
            point = 0x10000 + ((point - 0xd800) << 10) + (low - 0xdc00);
        } else if (point >= 0xdc00 and point <= 0xdfff) return error.InvalidUnicode;
        try appendPoint(target, position, point, quoted);
    }
}

fn appendUtf8(target: []u8, position: *usize, source: []const u8, quoted: bool) Error!void {
    var at: usize = 0;
    while (at < source.len) try appendPoint(target, position, try wire.utf8Next(source, &at), quoted);
}

fn appendNarrow(target: []u8, position: *usize, source: []const u8, quoted: bool) Error!void {
    for (source) |byte| try appendPoint(target, position, if (byte >= 0x80 and byte < 0xa0) cp1252[byte - 0x80] else byte, quoted);
}

fn appendDate(target: []u8, position: *usize, days: i32) Error!void {
    // Civil date of a day number (proleptic Gregorian, days since 0001-01-01).
    const shifted: u32 = @as(u32, @intCast(days)) + 306; // since 0000-03-01
    const era = shifted / 146097;
    const of_era = shifted % 146097;
    const year_of_era = (of_era - of_era / 1460 + of_era / 36524 - of_era / 146096) / 365;
    const of_year = of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    const shifted_month = (5 * of_year + 2) / 153;
    const day = of_year - (153 * shifted_month + 2) / 5 + 1;
    const month = if (shifted_month < 10) shifted_month + 3 else shifted_month - 9;
    const year = year_of_era + era * 400 + @intFromBool(month <= 2);
    try wire.appendPadded(target, position, year, 4);
    try wire.append(target, position, "-");
    try wire.appendPadded(target, position, month, 2);
    try wire.append(target, position, "-");
    try wire.appendPadded(target, position, day, 2);
}

/// hh:mm:ss[.ffffff]; `ticks` may be a whole day (24:00:00) for a TIME.
fn appendTime(target: []u8, position: *usize, ticks: u64, scale: u8) Error!void {
    const seconds = ticks / ticks_per_second;
    try wire.appendPadded(target, position, seconds / 3600, 2);
    try wire.append(target, position, ":");
    try wire.appendPadded(target, position, (seconds / 60) % 60, 2);
    try wire.append(target, position, ":");
    try wire.appendPadded(target, position, seconds % 60, 2);
    if (scale == 0) return;
    try wire.append(target, position, ".");
    try wire.appendPadded(target, position, (ticks % ticks_per_second) / 10, 6);
}

/// Microseconds, half up; a DATETIME2(7) at the end of a day moves on.
fn roundTicks(ticks: u64) u64 {
    return (ticks + 5) / 10 * 10;
}

fn appendStamp(target: []u8, position: *usize, stamp: Stamp) Error!void {
    var days = stamp.days;
    var ticks = roundTicks(stamp.ticks);
    if (ticks == ticks_per_day) {
        ticks = 0;
        days += 1;
        if (days > last_day) {
            days = last_day;
            ticks = ticks_per_day - 10;
        }
    }
    try appendDate(target, position, days);
    try wire.append(target, position, " ");
    try appendTime(target, position, ticks, stamp.scale);
}

fn appendFloat(target: []u8, position: *usize, value: anytype) Error!void {
    var scratch: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&scratch, "{e}", .{value}) catch return error.UnsupportedValue;
    return wire.append(target, position, text);
}

fn appendHex(target: []u8, position: *usize, bytes: []const u8) Error!void {
    const digits = "0123456789abcdef";
    if (bytes.len > (target.len - position.*) / 2) return error.RequestTooLarge;
    for (bytes) |byte| {
        target[position.*] = digits[byte >> 4];
        target[position.* + 1] = digits[byte & 15];
        position.* += 2;
    }
}

fn appendDecimal(target: []u8, position: *usize, value: Decimal) Error!void {
    if (value.negative) try wire.append(target, position, "-");
    var divisor: u128 = 1;
    for (0..value.scale) |_| divisor *= 10;
    try wire.appendNumber(target, position, value.magnitude / divisor);
    if (value.scale == 0) return;
    try wire.append(target, position, ".");
    var fraction = value.magnitude % divisor;
    for (0..value.scale) |_| {
        divisor /= 10;
        const digit: u8 = @intCast(fraction / divisor);
        fraction %= divisor;
        try wire.append(target, position, &.{'0' + digit});
    }
}

/// A non-NULL value's text form: what COPY and a cast from text read.
/// `quoted` doubles single quotes (inside a string literal).
pub fn appendText(target: []u8, position: *usize, value: Value, quoted: bool) Error!void {
    switch (value) {
        .null_value => return error.UnsupportedValue,
        .integer => |integer| {
            if (integer < 0) try wire.append(target, position, "-");
            try wire.appendNumber(target, position, @abs(integer));
        },
        .boolean => |flag| try wire.append(target, position, if (flag) "1" else "0"),
        .real => |real| try appendFloat(target, position, real),
        .float => |float| try appendFloat(target, position, float),
        .decimal => |decimal| try appendDecimal(target, position, decimal),
        .utf16 => |bytes| try appendUtf16(target, position, bytes, quoted),
        .utf8 => |bytes| try appendUtf8(target, position, bytes, quoted),
        .narrow => |bytes| try appendNarrow(target, position, bytes, quoted),
        .binary => |bytes| {
            try wire.append(target, position, "\\x");
            try appendHex(target, position, bytes);
        },
        .uuid => |uuid| {
            var start: usize = 0;
            for ([_]usize{ 4, 2, 2, 2, 6 }) |count| {
                if (start != 0) try wire.append(target, position, "-");
                try appendHex(target, position, uuid[start..][0..count]);
                start += count;
            }
        },
        .date => |days| try appendDate(target, position, days),
        .time => |time| try appendTime(target, position, @min(roundTicks(time.ticks), ticks_per_day - 10), time.scale),
        .stamp => |stamp| try appendStamp(target, position, stamp),
        .zoned => |stamp| {
            try appendStamp(target, position, stamp);
            try wire.append(target, position, "+00:00");
        },
    }
}

/// SQL Server cuts a character or binary argument to its declared length.
fn declaredCut(value: Value, declared: Declared) Value {
    if (declared.size == 0) return value;
    const size: usize = declared.size;
    switch (value) {
        .utf16 => |bytes| if (declared.family == .text and bytes.len > size * 2) {
            var end = size * 2;
            const unit = wire.le(bytes[end - 2 ..][0..2]);
            if (unit >= 0xd800 and unit <= 0xdbff) end -= 2;
            return .{ .utf16 = bytes[0..end] };
        },
        .narrow => |bytes| if (declared.family == .text and bytes.len > size) return .{ .narrow = bytes[0..size] },
        .binary => |bytes| if (declared.family == .binary and bytes.len > size) return .{ .binary = bytes[0..size] },
        else => {},
    }
    return value;
}

fn appendFlag(target: []u8, position: *usize, flag: bool, names: Names) Error!void {
    return wire.append(target, position, switch (names) {
        .engine => if (flag) "TRUE" else "FALSE",
        .tsql => if (flag) "CAST(1 AS BIT)" else "CAST(0 AS BIT)",
    });
}

fn natural(value: Value) Declared {
    return switch (value) {
        .null_value, .utf16, .utf8, .narrow => .{ .family = .text },
        .integer => .{ .family = .integer, .size = 8 },
        .boolean => .{ .family = .boolean },
        .real => .{ .family = .real },
        .float => .{ .family = .float },
        .decimal => |decimal| .{ .family = .numeric, .precision = max_precision, .scale = decimal.scale },
        .binary => .{ .family = .binary },
        .uuid => .{ .family = .uuid },
        .date => .{ .family = .date },
        .time => |time| .{ .family = .time, .scale = time.scale },
        .stamp => |stamp| .{ .family = .stamp, .scale = stamp.scale },
        .zoned => |stamp| .{ .family = .zoned, .scale = stamp.scale },
    };
}

/// Appends `value` as one self-contained SQL expression of type
/// `requested`: integers, booleans and strings as plain literals (a
/// negative number in parentheses, so `x-@p` never becomes the comment
/// `x--5`: NET-01), everything else as a CAST from its text.
pub fn appendLiteral(target: []u8, position: *usize, value: Value, requested: Declared, names: Names) Error!void {
    const declared = if (requested.family == .any) natural(value) else requested;
    if (value == .null_value) {
        switch (declared.family) {
            .integer, .boolean, .text, .any => return wire.append(target, position, "NULL"),
            else => {},
        }
        try wire.append(target, position, "CAST(NULL AS ");
        try appendTypeName(target, position, declared, names);
        return wire.append(target, position, ")");
    }
    switch (declared.family) {
        .integer => {
            const integer: ?i64 = switch (value) {
                .integer => |whole| whole,
                .boolean => |flag| @as(i64, @intFromBool(flag)),
                else => null,
            };
            if (integer) |number| {
                const low: i64 = switch (declared.size) {
                    1 => 0,
                    2 => std.math.minInt(i16),
                    4 => std.math.minInt(i32),
                    else => std.math.minInt(i64),
                };
                const high: i64 = switch (declared.size) {
                    1 => 255,
                    2 => std.math.maxInt(i16),
                    4 => std.math.maxInt(i32),
                    else => std.math.maxInt(i64),
                };
                if (number < low or number > high) return error.UnsupportedValue;
                if (number < 0) try wire.append(target, position, "(");
                try appendText(target, position, .{ .integer = number }, false);
                if (number < 0) try wire.append(target, position, ")");
                return;
            }
        },
        .boolean => switch (value) {
            .boolean => |flag| return appendFlag(target, position, flag, names),
            .integer => |integer| return appendFlag(target, position, integer != 0, names),
            else => {},
        },
        .binary => if (value != .binary) return error.UnsupportedValue,
        .text => if (value == .binary) return error.UnsupportedValue,
        else => {},
    }
    if (declared.family == .binary and names == .tsql) {
        try wire.append(target, position, "0x");
        return appendHex(target, position, declaredCut(value, declared).binary);
    }
    if (declared.family == .text) {
        try wire.append(target, position, if (names == .tsql) "N'" else "'");
        try appendText(target, position, declaredCut(value, declared), true);
        return wire.append(target, position, "'");
    }
    try wire.append(target, position, "CAST('");
    try appendText(target, position, declaredCut(value, declared), true);
    try wire.append(target, position, "' AS ");
    try appendTypeName(target, position, declared, names);
    try wire.append(target, position, ")");
}
