//! The types the MySQL translator reasons with (dialect-only), and the
//! view of the catalog it reads them from.
const std = @import("std");

/// What an expression is to MySQL's coercion rules.
pub const Class = enum(u8) {
    /// Not known to the translator: left to the engine's own rules.
    unknown,
    null_value,
    param,
    /// A comparison or logical result (1 / 0 / NULL to the client).
    boolean,
    /// Every integer type, YEAR and BIT.
    integer,
    decimal,
    float,
    string,
    /// ENUM and SET columns: labels over text.
    enumeration,
    set,
    date,
    datetime,
    /// TIMESTAMP: an instant, shown in the session's time zone.
    timestamp,
    time,
    json,
    binary,
    row,

    pub fn number(self: Class) bool {
        return switch (self) {
            .integer, .decimal, .float => true,
            else => false,
        };
    }

    pub fn temporal(self: Class) bool {
        return switch (self) {
            .date, .datetime, .timestamp => true,
            else => false,
        };
    }

    pub fn textual(self: Class) bool {
        return self == .string or self == .enumeration or self == .set;
    }
};

/// How strings compare: a column's declared collation decides; a literal
/// or a function result is weak and follows the other side.
pub const Collation = enum(u8) { weak, insensitive, binary };

pub const Ty = struct {
    class: Class = .unknown,
    collation: Collation = .weak,
    /// An integer already held in 64 bits.
    wide: bool = false,
    /// Decimal digits after the point (-1: not known).
    scale: i8 = -1,
    /// OID of the ENUM's or SET's domain.
    domain: u32 = 0,
};

/// A column as the catalog declares it. Slices are the catalog's own.
pub const Column = struct {
    name: []const u8 = "",
    ty: Ty = .{},
    not_null: bool = false,
    primary: bool = false,
    auto_increment: bool = false,
    generated: bool = false,
    has_default: bool = false,
    default_text: []const u8 = "",
    /// The MySQL type a domain of schema `ramsql_mysql` records ("": the
    /// PostgreSQL type says it all).
    domain: []const u8 = "",
    /// Declared length of a varchar / char (0: none).
    length: u32 = 0,
    /// BIGINT UNSIGNED held as numeric(20,0).
    big_unsigned: bool = false,
    /// Its collation of schema `ramsql_mysql` ("": none).
    collation: []const u8 = "",
    /// Part of an index or key.
    indexed: bool = false,
    on_update: bool = false,
    /// Fractional digits of a datetime (0 when none).
    precision: u8 = 0,
};

pub const Index = struct {
    /// PostgreSQL's name of it.
    name: []const u8 = "",
    unique: bool = false,
    primary: bool = false,
    constraint: bool = false,
};

/// The catalog the translator reads, under the statement's snapshot.
pub const Catalog = struct {
    ptr: *anyopaque,
    /// A visible relation's slot.
    find: *const fn (ptr: *anyopaque, schema: []const u8, name: []const u8) ?u32,
    /// Name and schema of a slot.
    table_name: *const fn (ptr: *anyopaque, table: u32) []const u8,
    schema: *const fn (ptr: *anyopaque, table: u32) []const u8,
    /// pg_class.relkind of a slot.
    relkind: *const fn (ptr: *anyopaque, table: u32) u8,
    columns: *const fn (ptr: *anyopaque, table: u32) usize,
    column: *const fn (ptr: *anyopaque, table: u32, index: usize, out: *Column) void,
    /// The table's `position`-th index or key; false past the last.
    index: *const fn (ptr: *anyopaque, table: u32, position: usize, out: *Index) bool,
    schema_exists: *const fn (ptr: *anyopaque, name: []const u8) bool,
    /// A type or collation of schema `ramsql_mysql`.
    domain_exists: *const fn (ptr: *anyopaque, name: []const u8) bool,
    collation_exists: *const fn (ptr: *anyopaque, name: []const u8) bool,
    /// The CHECK expression text of a domain (its ENUM / SET labels).
    labels: *const fn (ptr: *anyopaque, domain: u32) []const u8,
};

/// Schema of the MySQL layer's domains, collations and side table.
pub const layer_schema = "ramsql_mysql";

/// The type behind a MySQL type name kept as a domain's name.
pub fn domainType(name: []const u8, oid: u32, out: *Column) void {
    const starts = std.mem.startsWith;
    out.domain = name;
    if (starts(u8, name, "enum")) {
        out.ty = .{ .class = .enumeration, .collation = .insensitive, .domain = oid };
    } else if (starts(u8, name, "set")) {
        out.ty = .{ .class = .set, .collation = .insensitive, .domain = oid };
    } else if (starts(u8, name, "bigint unsigned#64")) {
        out.ty = .{ .class = .decimal, .scale = 0 };
        out.big_unsigned = true;
    }
    if (std.mem.endsWith(u8, name, "#u")) out.on_update = true;
}
