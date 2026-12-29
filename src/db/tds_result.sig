//! Typed TDS result sets: COLMETADATA, ROW and NBCROW from an engine result.
//!
//! Every engine type with a SQL Server counterpart is sent as that type;
//! the others (json, arrays, intervals, ranges, ...) are NVARCHAR(max) with
//! their text output. fNullable is what the binder proved. Of a column's
//! base table a plain result set says "updatability unknown"; the answers
//! that name it (browse mode, cursors, descriptions) take their flags and
//! the TABNAME, COLINFO and ORDER tokens from tds_origins.sig.
//! Source: Microsoft [MS-TDS], sections 2.2.5.4-2.2.5.5 and 2.2.7.4-2.2.7.13.
const std = @import("std");
const wire = @import("tds_wire.sig");
const types = @import("tds_types.sig");
const origins = @import("tds_origins.sig");
const Error = wire.Error;
const Writer = wire.Writer;
const Token = types.Token;

/// First protocol version with DATE/TIME types, and with NBCROW.
pub const version_7_3a: u32 = 0x730a0003;
pub const version_7_3b: u32 = 0x730b0003;
/// NBCROW is considered from this many columns on: a narrower row cannot
/// save enough to pay for the bitmap.
const compact_columns = 8;

pub const Options = struct {
    version: u32,
    /// The client negotiated UTF8_SUPPORT: VARCHAR columns are VARCHAR with
    /// a UTF-8 collation. Others get NVARCHAR, since no single-byte code
    /// page holds every character RAMSQL stores.
    utf8: bool = false,
    /// SET TEXTSIZE: bytes of a (max) value sent.
    text_size: usize = 0x7fffffff,
};

pub const Kind = enum { int4, intn, bitn, fltn, decimaln, moneyn, daten, timen, datetimn, datetime2n, datetimeoffsetn, guid, varbinary_max, varbinary, binary, varchar, char, nvarchar, nchar, nvarchar_max };

/// Result.column_typmods of the SQL Server dialect's own types
/// (core/sql/tsql_types.sig, Marker; the values are part of that contract).
/// PostgreSQL modifiers are -1 or positive, so a server without them never
/// produces one.
const Marker = struct {
    const tinyint = -64;
    const money = -65;
    const smallmoney = -66;
    const datetime = -67;
    const smalldatetime = -68;
    const rowversion = -69;
    const varchar = -70;
    const char = -71;
    const varbinary = -72;
    const binary = -73;
};

/// Latin1_General_100_CI_AS_SC_UTF8.
const utf8_collation = [5]u8{ 9, 4, 0xd0, 0x24, 0 };

pub const Column = struct {
    kind: Kind = .nvarchar_max,
    nullable: bool = true,
    /// Bytes of a numeric, narrow character or binary type; UTF-16 units of
    /// a bounded wide character one.
    size: u16 = 0,
    precision: u8 = 0,
    scale: u8 = 0,
    /// COLMETADATA's Flags without fNullable (origins.Flag).
    flags: u16 = 0,
};

fn decimalBytes(precision: u8) u8 {
    return if (precision <= 9) 5 else if (precision <= 19) 9 else if (precision <= 28) 13 else 17;
}

fn timeBytes(scale: u8) u8 {
    return if (scale <= 2) 3 else if (scale <= 4) 4 else 5;
}

const powers = blk: {
    var table: [types.max_precision + 1]u256 = undefined;
    table[0] = 1;
    for (1..table.len) |index| table[index] = table[index - 1] * 10;
    break :blk table;
};

/// 10^exponent, exponent at most max_precision.
fn tenTo(exponent: usize) u256 {
    return powers[exponent];
}

/// The prefix of UTF-8 `text` that is at most `units` UTF-16 units long.
fn cutUnits(text: []const u8, units: usize) Error![]const u8 {
    if (text.len <= units) return text;
    var position: usize = 0;
    var used: usize = 0;
    while (position < text.len) {
        const start = position;
        const point = try wire.utf8Next(text, &position);
        used += if (point < 0x10000) @as(usize, 1) else 2;
        if (used > units) return text[0..start];
    }
    return text;
}

/// TYPE_INFO of a column.
pub fn writeType(writer: *Writer, column: Column) Error!void {
    switch (column.kind) {
        .int4 => try writer.byte(Token.int4),
        .intn => try writer.bytes(&.{ Token.intn, @as(u8, @intCast(column.size)) }),
        .bitn => try writer.bytes(&.{ Token.bitn, 1 }),
        .fltn => try writer.bytes(&.{ Token.fltn, @as(u8, @intCast(column.size)) }),
        .decimaln => try writer.bytes(&.{ Token.numericn, decimalBytes(column.precision), column.precision, column.scale }),
        .moneyn => try writer.bytes(&.{ Token.moneyn, @as(u8, @intCast(column.size)) }),
        .datetimn => try writer.bytes(&.{ Token.datetimn, @as(u8, @intCast(column.size)) }),
        .varbinary, .binary => {
            try writer.byte(if (column.kind == .binary) Token.binary else Token.varbinary);
            try writer.number(column.size, 2);
        },
        .varchar, .char => {
            try writer.byte(if (column.kind == .char) Token.char else Token.varchar);
            try writer.number(column.size, 2);
            try writer.bytes(&utf8_collation);
        },
        .daten => try writer.byte(Token.date),
        .timen => try writer.bytes(&.{ Token.time, column.scale }),
        .datetime2n => try writer.bytes(&.{ Token.datetime2, column.scale }),
        .datetimeoffsetn => try writer.bytes(&.{ Token.datetimeoffset, column.scale }),
        .guid => try writer.bytes(&.{ Token.guid, 16 }),
        .varbinary_max => try writer.bytes(&.{ Token.varbinary, 0xff, 0xff }),
        .nvarchar, .nchar, .nvarchar_max => {
            try writer.byte(if (column.kind == .nchar) Token.nchar else Token.nvarchar);
            try writer.number(if (column.kind == .nvarchar_max) 0xffff else @as(u64, column.size) * 2, 2);
            try writer.bytes(&wire.collation);
        },
    }
}

pub fn writeColumn(writer: *Writer, column: Column, name: []const u8) Error!void {
    const units = try wire.utf16Length(name);
    if (units > 255) return error.UnsupportedValue;
    try writer.number(0, 4); // usertype (TDS 7.2+)
    try writer.number(@as(u16, @intFromBool(column.nullable)) | column.flags, 2);
    try writeType(writer, column);
    try writer.byte(@intCast(units));
    try writer.unicode(name);
}

pub fn writeNull(writer: *Writer, column: Column) Error!void {
    switch (column.kind) {
        .int4 => return error.UnsupportedValue,
        .varbinary_max, .nvarchar_max => try writer.number(0xffffffffffffffff, 8),
        .nvarchar, .nchar, .varchar, .char, .varbinary, .binary => try writer.number(0xffff, 2),
        else => try writer.byte(0),
    }
}

/// An integer in an INT, INTN or BITN column.
pub fn writeInteger(writer: *Writer, column: Column, value: i64) Error!void {
    if (column.kind == .bitn) {
        try writer.byte(1);
        return writer.byte(@intFromBool(value != 0));
    }
    const width: u16 = if (column.kind == .int4) 4 else column.size;
    const fits = switch (width) {
        1 => value >= 0 and value <= 255,
        2 => value >= std.math.minInt(i16) and value <= std.math.maxInt(i16),
        4 => value >= std.math.minInt(i32) and value <= std.math.maxInt(i32),
        else => true,
    };
    if (!fits) return error.UnsupportedValue;
    if (column.kind == .int4) return writer.number(@bitCast(value), 4);
    const size: u8 = @intCast(column.size);
    try writer.byte(size);
    const bits: u64 = @bitCast(value);
    for (0..size) |index| try writer.byte(@truncate(bits >> @intCast(index * 8)));
}

/// UTF-8 text in a character column.
pub fn writeText(writer: *Writer, column: Column, text: []const u8, options: Options) Error!void {
    if (column.kind == .nvarchar_max) {
        const cut = try cutUnits(text, options.text_size / 2);
        const bytes = (try wire.utf16Length(cut)) * 2;
        try writer.number(bytes, 8);
        if (bytes != 0) {
            try writer.number(bytes, 4);
            try writer.unicode(cut);
        }
        return writer.number(0, 4);
    }
    if (column.kind == .varchar or column.kind == .char) {
        if (text.len > 65534) return error.UnsupportedValue;
        try writer.number(text.len, 2);
        return writer.bytes(text);
    }
    const bytes = (try wire.utf16Length(text)) * 2;
    if (bytes > 65534) return error.UnsupportedValue;
    try writer.number(bytes, 2);
    try writer.unicode(text);
}

pub fn Columns(comptime DB: type) type {
    return struct {
        const Self = @This();
        const Result = DB.Result;
        const limit = @typeInfo(@FieldType(Result, "column_types")).array.len;
        items: [limit]Column = undefined,
        count: usize = 0,

        /// Decides every column's wire type. A NUMERIC without a declared
        /// precision takes the scale its rows need; one that no
        /// DECIMAL(38, s) holds (NaN, infinity, more digits) is text.
        pub fn plan(self: *Self, result: *Result, options: Options) void {
            self.count = result.column_count;
            const temporal = options.version >= version_7_3a;
            for (0..self.count) |index| {
                const typmod = result.column_typmods[index];
                var column: Column = .{ .nullable = !result.non_null_columns.isSet(index), .flags = origins.Flag.unknown };
                const nominal = if (result.nominalColumnType(index)) |identity| identity.representation != .scalar else false;
                if (typmod <= Marker.tinyint and typmod >= Marker.binary) {
                    markedColumn(typmod, options, &column);
                } else if (!nominal) switch (result.column_types[index]) {
                    .integer32 => {
                        column.kind = if (column.nullable) .intn else .int4;
                        column.size = 4;
                    },
                    .integer, .oid => {
                        column.kind = .intn;
                        column.size = 8;
                    },
                    .smallint => {
                        column.kind = .intn;
                        column.size = 2;
                    },
                    .boolean => column.kind = .bitn,
                    .real => {
                        column.kind = .fltn;
                        column.size = 4;
                    },
                    .double => {
                        column.kind = .fltn;
                        column.size = 8;
                    },
                    .numeric => numericColumn(result, index, typmod, &column),
                    .money => {
                        column.kind = .moneyn;
                        column.size = 8;
                    },
                    .date => if (temporal) {
                        column.kind = .daten;
                    },
                    .time => if (temporal) {
                        column.kind = .timen;
                        column.scale = fraction(typmod);
                    },
                    .timestamp => if (temporal) {
                        column.kind = .datetime2n;
                        column.scale = fraction(typmod);
                    },
                    .timestamptz => if (temporal) {
                        column.kind = .datetimeoffsetn;
                        column.scale = fraction(typmod);
                    },
                    .uuid => column.kind = .guid,
                    .bytea => column.kind = .varbinary_max,
                    .name => {
                        column.kind = .nvarchar;
                        column.size = 128;
                    },
                    .varchar, .bpchar => if (typmod > 4 and typmod - 4 <= 4000) {
                        column.kind = if (result.column_types[index] == .bpchar) .nchar else .nvarchar;
                        column.size = @intCast(typmod - 4);
                    },
                    else => {},
                };
                self.items[index] = column;
            }
        }

        fn markedColumn(marker: i32, options: Options, column: *Column) void {
            switch (marker) {
                Marker.tinyint => {
                    column.kind = .intn;
                    column.size = 1;
                },
                Marker.money, Marker.smallmoney => {
                    column.kind = .moneyn;
                    column.size = if (marker == Marker.money) 8 else 4;
                },
                Marker.datetime, Marker.smalldatetime => {
                    column.kind = .datetimn;
                    column.size = if (marker == Marker.datetime) 8 else 4;
                },
                Marker.rowversion => {
                    column.kind = .binary;
                    column.size = 8;
                },
                Marker.varbinary, Marker.binary => {
                    column.kind = if (marker == Marker.binary) .binary else .varbinary;
                    column.size = 8000;
                },
                else => if (options.utf8) {
                    column.kind = if (marker == Marker.char) .char else .varchar;
                    column.size = 8000;
                } else {
                    column.kind = if (marker == Marker.char) .nchar else .nvarchar;
                    column.size = 4000;
                },
            }
        }

        fn fraction(typmod: i32) u8 {
            return if (typmod >= 0 and typmod <= 6) @intCast(typmod) else 6;
        }

        fn numericColumn(result: *Result, index: usize, typmod: i32, column: *Column) void {
            if (typmod >= 4) {
                const packed_value: u32 = @intCast(typmod - 4);
                const precision = packed_value >> 16;
                const scale = packed_value & 0x7ff;
                if (precision != 0 and precision <= types.max_precision and scale <= precision) {
                    column.kind = .decimaln;
                    column.precision = @intCast(precision);
                    column.scale = @intCast(scale);
                    return;
                }
            }
            var scale: usize = 0;
            for (0..result.row_count) |row_index| {
                const cell = &result.row(row_index)[index];
                if (cell.* == .null_value or cell.* == .integer) continue;
                if (cell.* != .numeric or cell.numeric.special != .finite or cell.numeric.long) return;
                scale = @max(scale, cell.numeric.dscale);
            }
            if (scale > types.max_precision) return;
            for (0..result.row_count) |row_index| {
                const cell = &result.row(row_index)[index];
                if (cell.* != .numeric) continue;
                const factor = tenTo(scale - cell.numeric.dscale);
                if (cell.numeric.coef() >= tenTo(types.max_precision) / factor) return;
            }
            column.kind = .decimaln;
            column.precision = types.max_precision;
            column.scale = @intCast(scale);
        }

        pub fn writeMetadata(self: *const Self, writer: *Writer, result: *const Result) Error!void {
            try writer.byte(0x81);
            try writer.number(self.count, 2);
            for (self.items[0..self.count], 0..) |column, index| try writeColumn(writer, column, result.column_names[index].slice());
        }

        fn magnitude(cell: anytype, column: Column) Error!struct { negative: bool, value: u128 } {
            var negative: bool = undefined;
            var value: u256 = undefined;
            var scale: usize = 0;
            switch (cell.*) {
                .integer => |integer| {
                    negative = integer < 0;
                    value = @abs(integer);
                },
                .numeric => |*number| {
                    if (number.special != .finite or number.long) return error.UnsupportedValue;
                    negative = number.negative;
                    value = number.coef();
                    scale = number.dscale;
                },
                else => return error.UnsupportedValue,
            }
            const bound = tenTo(column.precision);
            if (scale < column.scale) {
                const factor = tenTo(column.scale - scale);
                if (value >= bound / factor) return error.UnsupportedValue;
                value *= factor;
            } else if (scale > column.scale) {
                if (scale - column.scale > types.max_precision) return error.UnsupportedValue;
                const factor = tenTo(scale - column.scale);
                if (value % factor != 0) return error.UnsupportedValue;
                value /= factor;
            }
            if (value >= bound) return error.UnsupportedValue;
            return .{ .negative = negative and value != 0, .value = @intCast(value) };
        }

        const microseconds_per_day: i64 = 86400 * 1000000;

        fn writeClock(writer: *Writer, microseconds: i64, scale: u8) Error!void {
            var units: u64 = @intCast(microseconds);
            for (scale..6) |_| units /= 10;
            for (0..timeBytes(scale)) |index| try writer.byte(@truncate(units >> @intCast(index * 8)));
        }

        fn writeStamp(writer: *Writer, microseconds: i64, column: Column) Error!void {
            const days = @divFloor(microseconds, microseconds_per_day) + types.days_2000;
            if (days < 0 or days > 3652058) return error.UnsupportedValue;
            const zoned = column.kind == .datetimeoffsetn;
            try writer.byte(timeBytes(column.scale) + 3 + (if (zoned) @as(u8, 2) else 0));
            try writeClock(writer, @mod(microseconds, microseconds_per_day), column.scale);
            try writer.number(@intCast(days), 3);
            // The instant is UTC; RAMSQL keeps no original offset.
            if (zoned) try writer.number(0, 2);
        }

        /// MONEY's ten-thousandths from the engine's MONEY (cents) or from
        /// the numeric(p,4) SQL Server's own money is stored as.
        fn moneyUnits(cell: anytype) Error!i64 {
            if (cell.* == .money) {
                const units = @mulWithOverflow(cell.money, 100);
                return if (units[1] != 0) error.UnsupportedValue else units[0];
            }
            const number = try magnitude(cell, .{ .precision = 19, .scale = 4 });
            if (number.value > std.math.maxInt(i64)) return error.UnsupportedValue;
            const units: i64 = @intCast(number.value);
            return if (number.negative) -units else units;
        }

        /// DATETIME: days since 1900 and 1/300 s; SMALLDATETIME: days and
        /// minutes, rounded as SQL Server rounds.
        fn writeLegacyStamp(writer: *Writer, microseconds: i64, size: u16) Error!void {
            var days = @divFloor(microseconds, microseconds_per_day) + 36524;
            const clock = @mod(microseconds, microseconds_per_day);
            const unit_count: i64 = if (size == 8) 86400 * 300 else 1440;
            var units = if (size == 8) @divFloor(clock * 3 + 5000, 10000) else @divFloor(clock + 30000000, 60000000);
            if (units == unit_count) {
                units = 0;
                days += 1;
            }
            try writer.byte(@intCast(size));
            if (size == 8) {
                if (days < -53690 or days > 2958463) return error.UnsupportedValue;
                try writer.number(@as(u32, @bitCast(@as(i32, @intCast(days)))), 4);
                return writer.number(@intCast(units), 4);
            }
            if (days < 0 or days > 65535) return error.UnsupportedValue;
            try writer.number(@intCast(days), 2);
            try writer.number(@intCast(units), 2);
        }

        fn writeCell(writer: *Writer, column: Column, result: *const Result, index: usize, cell: anytype, session: anytype, scratch: []u8, options: Options) anyerror!void {
            switch (column.kind) {
                .int4, .intn => {
                    if (cell.* != .integer) return error.UnsupportedValue;
                    try writeInteger(writer, column, cell.integer);
                },
                .bitn => {
                    if (cell.* != .boolean) return error.UnsupportedValue;
                    try writer.byte(1);
                    try writer.byte(@intFromBool(cell.boolean));
                },
                .fltn => {
                    const value: f64 = switch (cell.*) {
                        .float4 => |float| float,
                        .float8 => |float| float,
                        else => return error.UnsupportedValue,
                    };
                    // SQL Server's FLOAT has no NaN or infinity.
                    if (!std.math.isFinite(value)) return error.UnsupportedValue;
                    try writer.byte(@intCast(column.size));
                    if (column.size == 4) {
                        try writer.number(@as(u32, @bitCast(@as(f32, @floatCast(value)))), 4);
                    } else try writer.number(@bitCast(value), 8);
                },
                .decimaln => {
                    const number = try magnitude(cell, column);
                    const size = decimalBytes(column.precision);
                    try writer.byte(size);
                    try writer.byte(@intFromBool(!number.negative));
                    for (0..size - 1) |at| try writer.byte(@truncate(number.value >> @intCast(at * 8)));
                },
                .moneyn => {
                    const units = try moneyUnits(cell);
                    try writer.byte(@intCast(column.size));
                    const bits: u64 = @bitCast(units);
                    if (column.size == 4) {
                        if (units < std.math.minInt(i32) or units > std.math.maxInt(i32)) return error.UnsupportedValue;
                    } else try writer.number(bits >> 32, 4);
                    try writer.number(bits & 0xffffffff, 4);
                },
                .datetimn => {
                    if (cell.* != .timestamp) return error.UnsupportedValue;
                    try writeLegacyStamp(writer, cell.timestamp, column.size);
                },
                .varbinary, .binary => {
                    if (cell.* != .bytea) return error.UnsupportedValue;
                    const bytes = cell.bytea.slice();
                    if (bytes.len > 8000) return error.UnsupportedValue;
                    try writer.number(bytes.len, 2);
                    try writer.bytes(bytes);
                },
                .daten => {
                    if (cell.* != .date) return error.UnsupportedValue;
                    const days = @as(i64, cell.date) + types.days_2000;
                    if (days < 0 or days > 3652058) return error.UnsupportedValue;
                    try writer.byte(3);
                    try writer.number(@intCast(days), 3);
                },
                .timen => {
                    // PostgreSQL's 24:00:00 has no SQL Server TIME.
                    if (cell.* != .time or cell.time < 0 or cell.time >= microseconds_per_day) return error.UnsupportedValue;
                    try writer.byte(timeBytes(column.scale));
                    try writeClock(writer, cell.time, column.scale);
                },
                .datetime2n => {
                    if (cell.* != .timestamp) return error.UnsupportedValue;
                    try writeStamp(writer, cell.timestamp, column);
                },
                .datetimeoffsetn => {
                    if (cell.* != .timestamptz) return error.UnsupportedValue;
                    try writeStamp(writer, cell.timestamptz, column);
                },
                .guid => {
                    if (cell.* != .uuid) return error.UnsupportedValue;
                    try writer.byte(16);
                    try writer.bytes(&types.swapUuid(cell.uuid));
                },
                .varbinary_max => {
                    if (cell.* != .bytea) return error.UnsupportedValue;
                    const all = cell.bytea.slice();
                    const bytes = all[0..@min(all.len, options.text_size)];
                    try writer.number(bytes.len, 8);
                    if (bytes.len != 0) {
                        try writer.number(bytes.len, 4);
                        try writer.bytes(bytes);
                    }
                    try writer.number(0, 4);
                },
                .varchar, .char, .nvarchar, .nchar, .nvarchar_max => {
                    const text = if (try result.formatNominalTextIn(index, cell, session, scratch)) |length|
                        scratch[0..length]
                    else if (cell.* == .text) cell.text.slice() else try Result.ValueIo.format(cell, false, session, scratch);
                    try writeText(writer, column, text, options);
                },
            }
        }

        /// TYPE_INFO and value of the first row's column `index`
        /// (RETURNVALUE).
        pub fn writeOutput(self: *const Self, writer: *Writer, result: *Result, index: usize, session: anytype, scratch: []u8, options: Options) anyerror!void {
            var column = self.items[index];
            if (column.kind == .int4) column.kind = .intn;
            try writeType(writer, column);
            const cell = &result.row(0)[index];
            if (cell.* == .null_value) return writeNull(writer, column);
            try writeCell(writer, column, result, index, cell, session, scratch, options);
        }

        pub fn writeRow(self: *const Self, writer: *Writer, result: *Result, row_index: usize, session: anytype, scratch: []u8, options: Options) anyerror!void {
            const cells = result.row(row_index)[0..self.count];
            const columns = self.items[0..self.count];
            var compact = false;
            const bitmap = (self.count + 7) / 8;
            if (self.count >= compact_columns and options.version >= version_7_3b) {
                var saved: usize = 0;
                for (cells, columns) |*cell, column| if (cell.* == .null_value) {
                    saved += switch (column.kind) {
                        .varbinary_max, .nvarchar_max => 8,
                        .nvarchar, .nchar, .varchar, .char, .varbinary, .binary => 2,
                        else => 1,
                    };
                };
                compact = saved > bitmap;
            }
            if (compact) {
                try writer.byte(0xd2);
                for (0..bitmap) |at| {
                    var bits: u8 = 0;
                    for (0..@min(8, self.count - at * 8)) |bit| {
                        if (cells[at * 8 + bit] == .null_value) bits |= @as(u8, 1) << @intCast(bit);
                    }
                    try writer.byte(bits);
                }
            } else try writer.byte(0xd1);
            for (cells, columns, 0..) |*cell, column, index| {
                if (cell.* == .null_value) {
                    if (compact and column.kind != .int4) continue;
                    try writeNull(writer, column);
                    continue;
                }
                try writeCell(writer, column, result, index, cell, session, scratch, options);
            }
        }
    };
}
