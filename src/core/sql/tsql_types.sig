//! SQL Server's types over the engine's (Layer 0, tsql lane).
//!
//! | T-SQL                         | stored as                                  |
//! |-------------------------------|--------------------------------------------|
//! | bit                           | boolean                                    |
//! | tinyint                       | sys.tinyint (smallint, 0..255)             |
//! | smallint, int, bigint         | the same                                   |
//! | decimal(p,s) / numeric(p,s)   | numeric(p,s); (18,0) when not written      |
//! | money, smallmoney             | sys.money, sys.smallmoney (numeric(p,4))   |
//! | float, real                   | double precision, real                     |
//! | date, time(n)                 | date, time(n)                              |
//! | datetime, smalldatetime       | sys.datetime, sys.smalldatetime            |
//! | datetime2(n)                  | timestamp(n)                               |
//! | datetimeoffset(n)             | timestamptz(n)                             |
//! | nvarchar(n | max), nchar(n)   | varchar(n) / text, char(n)                 |
//! | varchar(n | max), char(n)     | sys."varchar(n)", sys."char(n)"            |
//! | varbinary(n), binary(n)       | sys."varbinary(n)", sys."binary(n)"        |
//! | varbinary(max), image         | bytea                                      |
//! | uniqueidentifier, xml         | uuid, xml                                  |
//! | rowversion / timestamp        | sys.rowversion (bytea, set by a trigger)   |
//!
//! The `sys` types are ordinary domains, so the declared type is in the
//! catalog, is durable, and every client sees the same values. A result
//! column keeps it as a marker in Result.column_typmods (`Marker`), which
//! only sessions in the SQL Server dialect get.
//!
//! Fractional seconds hold six digits: a precision of 7 is stored as 6.
const std = @import("std");
const lexer = @import("tsql_lexer.sig");

pub const Error = lexer.Error || error{ OutputFull, UnsupportedType, InvalidPrecision, InvalidLength };

pub const Kind = enum(u8) {
    bit, tinyint, smallint, int, bigint, decimal, numeric, money, smallmoney, float, real, date, time, datetime, smalldatetime, datetime2, datetimeoffset,
    char, varchar, nchar, nvarchar, text, ntext, binary, varbinary, image, uniqueidentifier, rowversion, xml, sysname,

    pub fn character(self: Kind) bool {
        return switch (self) {
            .char, .varchar, .nchar, .nvarchar, .text, .ntext, .sysname => true,
            else => false,
        };
    }

    /// Two bytes for each character (nvarchar and its kin).
    pub fn national(self: Kind) bool {
        return self == .nchar or self == .nvarchar or self == .ntext or self == .sysname;
    }

    pub fn integral(self: Kind) bool {
        return self == .tinyint or self == .smallint or self == .int or self == .bigint;
    }

    pub fn exact(self: Kind) bool {
        return self == .decimal or self == .numeric or self == .money or self == .smallmoney;
    }

    pub fn temporal(self: Kind) bool {
        return switch (self) {
            .date, .time, .datetime, .smalldatetime, .datetime2, .datetimeoffset => true,
            else => false,
        };
    }

    pub fn isBinary(self: Kind) bool {
        return self == .binary or self == .varbinary or self == .image or self == .rowversion;
    }
};

/// Result column identities (Result.column_typmods) of the `sys` domains.
/// PostgreSQL modifiers are -1 or positive and the engine's own markers end
/// at -22, so nothing else has these values.
pub const Marker = struct {
    pub const tinyint: i32 = -64;
    pub const money: i32 = -65;
    pub const smallmoney: i32 = -66;
    pub const datetime: i32 = -67;
    pub const smalldatetime: i32 = -68;
    pub const rowversion: i32 = -69;
    pub const varchar: i32 = -70;
    pub const char: i32 = -71;
    pub const varbinary: i32 = -72;
    pub const binary: i32 = -73;
};

/// The marker of a `sys` domain's name, null for any other domain.
pub fn markerOf(domain: []const u8) ?i32 {
    const plain = [_]struct { name: []const u8, marker: i32 }{
        .{ .name = "tinyint", .marker = Marker.tinyint },
        .{ .name = "money", .marker = Marker.money },
        .{ .name = "smallmoney", .marker = Marker.smallmoney },
        .{ .name = "datetime", .marker = Marker.datetime },
        .{ .name = "smalldatetime", .marker = Marker.smalldatetime },
        .{ .name = "rowversion", .marker = Marker.rowversion },
    };
    for (plain) |entry| if (std.mem.eql(u8, entry.name, domain)) return entry.marker;
    if (std.mem.startsWith(u8, domain, "varchar(")) return Marker.varchar;
    if (std.mem.startsWith(u8, domain, "char(")) return Marker.char;
    if (std.mem.startsWith(u8, domain, "varbinary(")) return Marker.varbinary;
    if (std.mem.startsWith(u8, domain, "binary(")) return Marker.binary;
    return null;
}

/// `length`: characters or bytes, -1 for (max), 0 when not written.
pub const Spec = struct {
    kind: Kind = .nvarchar,
    length: i32 = 0,
    precision: u8 = 0,
    scale: u8 = 0,
    /// A fractional-seconds precision was written.
    explicit_scale: bool = false,

    /// The seconds precision stored (six digits at most).
    pub fn seconds(self: Spec) u8 {
        return switch (self.kind) {
            .datetime => 3,
            .smalldatetime => 0,
            .time, .datetime2, .datetimeoffset => if (self.explicit_scale) @min(self.scale, 6) else 6,
            else => 0,
        };
    }

    /// The type is a domain of schema sys, which must exist.
    pub fn needsSys(self: Spec) bool {
        return switch (self.kind) {
            .tinyint, .money, .smallmoney, .datetime, .smalldatetime, .rowversion => true,
            .varchar, .char, .varbinary, .binary => self.length != -1,
            else => false,
        };
    }

    /// A sized `sys` domain, which is made when first used.
    pub fn sized(self: Spec) bool {
        return switch (self.kind) {
            .varchar, .char, .varbinary, .binary => self.length != -1,
            else => false,
        };
    }

    fn width(self: Spec) i32 {
        return if (self.length == 0) 1 else self.length;
    }

    /// The column type (a `sys` domain where the type has one).
    pub fn writeColumn(self: Spec, out: *std.Io.Writer) error{WriteFailed}!void {
        switch (self.kind) {
            .tinyint => try out.writeAll("sys.tinyint"),
            .money => try out.writeAll("sys.money"),
            .smallmoney => try out.writeAll("sys.smallmoney"),
            .datetime => try out.writeAll("sys.\"datetime\""),
            .smalldatetime => try out.writeAll("sys.smalldatetime"),
            .rowversion => try out.writeAll("sys.\"rowversion\""),
            .varchar => if (self.length == -1) try out.writeAll("text") else try out.print("sys.\"varchar({d})\"", .{self.width()}),
            .char => try out.print("sys.\"char({d})\"", .{self.width()}),
            .varbinary => if (self.length == -1) try out.writeAll("bytea") else try out.print("sys.\"varbinary({d})\"", .{self.width()}),
            .binary => try out.print("sys.\"binary({d})\"", .{self.width()}),
            else => try self.writeValue(out),
        }
    }

    /// The type a value is converted to (never a domain).
    pub fn writeValue(self: Spec, out: *std.Io.Writer) error{WriteFailed}!void {
        switch (self.kind) {
            .bit => try out.writeAll("boolean"),
            .tinyint, .smallint => try out.writeAll("smallint"),
            .int => try out.writeAll("integer"),
            .bigint => try out.writeAll("bigint"),
            .decimal, .numeric => try out.print("numeric({d}, {d})", .{ if (self.precision == 0) 18 else self.precision, self.scale }),
            .money => try out.writeAll("numeric(19, 4)"),
            .smallmoney => try out.writeAll("numeric(10, 4)"),
            .float => try out.writeAll(if (self.precision != 0 and self.precision <= 24) "real" else "double precision"),
            .real => try out.writeAll("real"),
            .date => try out.writeAll("date"),
            .time => try out.print("time({d})", .{self.seconds()}),
            .datetime, .smalldatetime, .datetime2 => try out.print("timestamp({d})", .{self.seconds()}),
            .datetimeoffset => try out.print("timestamptz({d})", .{self.seconds()}),
            .varchar, .nvarchar => if (self.length == -1) try out.writeAll("text") else try out.print("varchar({d})", .{self.width()}),
            .sysname => try out.writeAll("varchar(128)"),
            .char, .nchar => try out.print("char({d})", .{self.width()}),
            .text, .ntext => try out.writeAll("text"),
            .binary, .varbinary, .image, .rowversion => try out.writeAll("bytea"),
            .uniqueidentifier => try out.writeAll("uuid"),
            .xml => try out.writeAll("xml"),
        }
    }

    /// CREATE DOMAIN's definition of a sized `sys` type.
    pub fn writeDomain(self: Spec, out: *std.Io.Writer) error{WriteFailed}!void {
        const n = self.width();
        switch (self.kind) {
            .varchar => try out.print("CREATE DOMAIN sys.\"varchar({d})\" AS varchar({d})", .{ n, n }),
            .char => try out.print("CREATE DOMAIN sys.\"char({d})\" AS char({d})", .{ n, n }),
            .varbinary => try out.print("CREATE DOMAIN sys.\"varbinary({d})\" AS bytea CHECK (octet_length(VALUE) <= {d})", .{ n, n }),
            .binary => try out.print("CREATE DOMAIN sys.\"binary({d})\" AS bytea CHECK (octet_length(VALUE) <= {d})", .{ n, n }),
            else => {},
        }
    }

    /// The domain's name without its schema.
    pub fn writeDomainName(self: Spec, out: *std.Io.Writer) error{WriteFailed}!void {
        try out.print("{s}({d})", .{ @tagName(self.kind), self.width() });
    }

    /// The largest length in bytes, or -1: sys.columns.max_length.
    pub fn maxLength(self: Spec) i32 {
        return switch (self.kind) {
            .bit, .tinyint => 1,
            .smallint => 2,
            .int, .real, .smallmoney, .smalldatetime => 4,
            .bigint, .float, .money, .datetime, .rowversion => 8,
            .decimal, .numeric => decimalBytes(self.precision),
            .date => 3,
            .time => 5,
            .datetime2 => 8,
            .datetimeoffset => 10,
            .char, .varchar, .binary, .varbinary => if (self.length == -1) -1 else self.width(),
            .nchar, .nvarchar => if (self.length == -1) -1 else self.width() * 2,
            .sysname => 256,
            .text, .ntext, .image => 16,
            .uniqueidentifier => 16,
            .xml => -1,
        };
    }
};

pub fn decimalBytes(precision: u8) i32 {
    return if (precision <= 9) 5 else if (precision <= 19) 9 else if (precision <= 28) 13 else 17;
}

const names = [_]struct { name: []const u8, kind: Kind }{
    .{ .name = "bit", .kind = .bit },                 .{ .name = "tinyint", .kind = .tinyint },
    .{ .name = "smallint", .kind = .smallint },       .{ .name = "int", .kind = .int },
    .{ .name = "integer", .kind = .int },             .{ .name = "bigint", .kind = .bigint },
    .{ .name = "decimal", .kind = .decimal },         .{ .name = "dec", .kind = .decimal },
    .{ .name = "numeric", .kind = .numeric },         .{ .name = "money", .kind = .money },
    .{ .name = "smallmoney", .kind = .smallmoney },   .{ .name = "float", .kind = .float },
    .{ .name = "real", .kind = .real },               .{ .name = "date", .kind = .date },
    .{ .name = "time", .kind = .time },               .{ .name = "datetime", .kind = .datetime },
    .{ .name = "smalldatetime", .kind = .smalldatetime }, .{ .name = "datetime2", .kind = .datetime2 },
    .{ .name = "datetimeoffset", .kind = .datetimeoffset }, .{ .name = "char", .kind = .char },
    .{ .name = "character", .kind = .char },          .{ .name = "varchar", .kind = .varchar },
    .{ .name = "nchar", .kind = .nchar },             .{ .name = "nvarchar", .kind = .nvarchar },
    .{ .name = "text", .kind = .text },               .{ .name = "ntext", .kind = .ntext },
    .{ .name = "binary", .kind = .binary },           .{ .name = "varbinary", .kind = .varbinary },
    .{ .name = "image", .kind = .image },             .{ .name = "uniqueidentifier", .kind = .uniqueidentifier },
    .{ .name = "rowversion", .kind = .rowversion },   .{ .name = "timestamp", .kind = .rowversion },
    .{ .name = "xml", .kind = .xml },                 .{ .name = "sysname", .kind = .sysname },
};

pub fn kindOf(name: []const u8) ?Kind {
    for (names) |entry| if (std.ascii.eqlIgnoreCase(entry.name, name)) return entry.kind;
    return null;
}

fn typeNumber(lx: *lexer.Lexer) Error!i32 {
    const token = try lx.next();
    if (token.is(lx.source, "MAX")) return -1;
    if (token.kind != .integer) return error.Syntax;
    return std.fmt.parseInt(i32, token.text(lx.source), 10) catch return error.InvalidLength;
}

/// Reads a type name with its arguments: `nvarchar(max)`, `[decimal](18, 2)`,
/// `[sys].[int]`, `double precision`, `character varying(20)`.
pub fn parse(lx: *lexer.Lexer) Error!Spec {
    var buffer: [256]u8 = undefined;
    var token = try lx.next();
    if (token.kind != .word and token.kind != .quoted) return error.Syntax;
    if ((try lx.peek()).symbol(lx.source, ".")) {
        const schema = try lexer.nameOf(token, lx.source, &buffer);
        if (!std.ascii.eqlIgnoreCase(schema, "sys") and !std.ascii.eqlIgnoreCase(schema, "dbo")) return error.UnsupportedType;
        _ = try lx.next();
        token = try lx.next();
    }
    const name = try lexer.nameOf(token, lx.source, &buffer);
    var spec: Spec = .{};
    if (std.ascii.eqlIgnoreCase(name, "double")) {
        try lx.expect("PRECISION");
        return .{ .kind = .float };
    }
    spec.kind = kindOf(name) orelse return error.UnsupportedType;
    if (std.ascii.eqlIgnoreCase(name, "character") or std.ascii.eqlIgnoreCase(name, "char") or std.ascii.eqlIgnoreCase(name, "nchar")) {
        if (try lx.take("VARYING")) spec.kind = if (spec.kind == .nchar) .nvarchar else .varchar;
    }
    if (!try lx.takeSymbol("(")) return spec;
    const first = try typeNumber(lx);
    var second: i32 = 0;
    const pair = try lx.takeSymbol(",");
    if (pair) second = try typeNumber(lx);
    try lx.expectSymbol(")");
    switch (spec.kind) {
        .decimal, .numeric => {
            if (first < 1 or first > 38 or second < 0 or second > first) return error.InvalidPrecision;
            spec.precision = @intCast(first);
            spec.scale = @intCast(second);
        },
        .float => {
            if (pair or first < 1 or first > 53) return error.InvalidPrecision;
            spec.precision = @intCast(first);
        },
        .time, .datetime2, .datetimeoffset => {
            if (pair or first < 0 or first > 7) return error.InvalidPrecision;
            spec.scale = @intCast(first);
            spec.explicit_scale = true;
        },
        .char, .varchar, .binary, .varbinary, .nchar, .nvarchar => {
            const limit: i32 = if (spec.kind.national()) 4000 else 8000;
            const fixed = spec.kind == .char or spec.kind == .nchar or spec.kind == .binary;
            if (pair or first == 0 or first < -1 or first > limit or (first == -1 and fixed)) return error.InvalidLength;
            spec.length = first;
        },
        else => return error.Syntax,
    }
    return spec;
}

/// sys.types rows: name, system_type_id, user_type_id, max_length, precision, scale.
pub const Row = struct { name: []const u8, system: u16, user: u16, length: i32, precision: u8, scale: u8, collation: bool = false };
pub const rows = [_]Row{
    .{ .name = "image", .system = 34, .user = 34, .length = 16, .precision = 0, .scale = 0 },
    .{ .name = "text", .system = 35, .user = 35, .length = 16, .precision = 0, .scale = 0, .collation = true },
    .{ .name = "uniqueidentifier", .system = 36, .user = 36, .length = 16, .precision = 0, .scale = 0 },
    .{ .name = "date", .system = 40, .user = 40, .length = 3, .precision = 10, .scale = 0 },
    .{ .name = "time", .system = 41, .user = 41, .length = 5, .precision = 16, .scale = 7 },
    .{ .name = "datetime2", .system = 42, .user = 42, .length = 8, .precision = 27, .scale = 7 },
    .{ .name = "datetimeoffset", .system = 43, .user = 43, .length = 10, .precision = 34, .scale = 7 },
    .{ .name = "tinyint", .system = 48, .user = 48, .length = 1, .precision = 3, .scale = 0 },
    .{ .name = "smallint", .system = 52, .user = 52, .length = 2, .precision = 5, .scale = 0 },
    .{ .name = "int", .system = 56, .user = 56, .length = 4, .precision = 10, .scale = 0 },
    .{ .name = "smalldatetime", .system = 58, .user = 58, .length = 4, .precision = 16, .scale = 0 },
    .{ .name = "real", .system = 59, .user = 59, .length = 4, .precision = 24, .scale = 0 },
    .{ .name = "money", .system = 60, .user = 60, .length = 8, .precision = 19, .scale = 4 },
    .{ .name = "datetime", .system = 61, .user = 61, .length = 8, .precision = 23, .scale = 3 },
    .{ .name = "float", .system = 62, .user = 62, .length = 8, .precision = 53, .scale = 0 },
    .{ .name = "bit", .system = 104, .user = 104, .length = 1, .precision = 1, .scale = 0 },
    .{ .name = "decimal", .system = 106, .user = 106, .length = 17, .precision = 38, .scale = 38 },
    .{ .name = "numeric", .system = 108, .user = 108, .length = 17, .precision = 38, .scale = 38 },
    .{ .name = "smallmoney", .system = 122, .user = 122, .length = 4, .precision = 10, .scale = 4 },
    .{ .name = "bigint", .system = 127, .user = 127, .length = 8, .precision = 19, .scale = 0 },
    .{ .name = "varbinary", .system = 165, .user = 165, .length = 8000, .precision = 0, .scale = 0 },
    .{ .name = "varchar", .system = 167, .user = 167, .length = 8000, .precision = 0, .scale = 0, .collation = true },
    .{ .name = "binary", .system = 173, .user = 173, .length = 8000, .precision = 0, .scale = 0 },
    .{ .name = "char", .system = 175, .user = 175, .length = 8000, .precision = 0, .scale = 0, .collation = true },
    .{ .name = "timestamp", .system = 189, .user = 189, .length = 8, .precision = 0, .scale = 0 },
    .{ .name = "nvarchar", .system = 231, .user = 231, .length = 8000, .precision = 0, .scale = 0, .collation = true },
    .{ .name = "nchar", .system = 239, .user = 239, .length = 8000, .precision = 0, .scale = 0, .collation = true },
    .{ .name = "xml", .system = 241, .user = 241, .length = -1, .precision = 0, .scale = 0 },
    .{ .name = "sysname", .system = 231, .user = 256, .length = 256, .precision = 0, .scale = 0, .collation = true },
};

/// What a value converts to text or bytes as: the binder passes it to the
/// functions of tsql_functions.sig, which see only the value.
pub const Class = enum(u8) {
    other, bit, tinyint, smallint, int, bigint, decimal, money, float, real, date, time, datetime, smalldatetime, datetime2, datetimeoffset,
    uniqueidentifier, binary,
    /// nvarchar and its kin (UTF-16 in SQL Server); varchar and its kin.
    national, single,
};
