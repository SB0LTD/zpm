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
    /// Decimal digits after the point (-1: not known); of a datetime,
    /// timestamp or time, the fractional digits of its seconds.
    scale: i8 = -1,
    /// OID of the ENUM's or SET's domain.
    domain: u32 = 0,
    /// A date or time moved from a string: the client gets a string.
    shown_text: bool = false,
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
    /// The values an integer type holds (equal: not an integer type, or
    /// one whose bounds are not kept, as YEAR).
    low: i128 = 0,
    high: i128 = 0,

    /// CHAR(n): its values lose their trailing blanks, which MySQL strips
    /// when it reads them.
    pub fn stripped(self: *const Column) bool {
        return self.ty.class == .string and std.mem.startsWith(u8, self.domain, "char(");
    }
};

/// The bounds of the integer types kept as domains.
const Bounds = struct { name: []const u8, low: i128, high: i128 };
const domain_bounds = [_]Bounds{
    .{ .name = "tinyint", .low = -128, .high = 127 },
    .{ .name = "tinyint(1)", .low = -128, .high = 127 },
    .{ .name = "tinyint unsigned", .low = 0, .high = 255 },
    .{ .name = "smallint unsigned", .low = 0, .high = 65535 },
    .{ .name = "mediumint", .low = -8388608, .high = 8388607 },
    .{ .name = "mediumint unsigned", .low = 0, .high = 16777215 },
    .{ .name = "int unsigned", .low = 0, .high = 4294967295 },
    .{ .name = "bigint unsigned", .low = 0, .high = 18446744073709551615 },
    .{ .name = "bigint unsigned#64", .low = 0, .high = 18446744073709551615 },
    .{ .name = "year", .low = 0, .high = 0 },
};

pub const Index = struct {
    /// PostgreSQL's name of it.
    name: []const u8 = "",
    unique: bool = false,
    primary: bool = false,
    constraint: bool = false,
};

pub const KeyKind = enum(u8) { primary, unique, plain, foreign, check };

/// A key or constraint as SHOW CREATE TABLE prints it.
pub const Key = struct {
    kind: KeyKind = .plain,
    /// The engine's name of it.
    name: []const u8 = "",
    /// Element texts: a column's name or an index expression.
    elements: [32][]const u8 = undefined,
    plain: [32]bool = @splat(true),
    count: u8 = 0,
    /// FOREIGN KEY: the referenced table's schema, name and columns.
    other_schema: []const u8 = "",
    other: []const u8 = "",
    other_elements: [32][]const u8 = undefined,
    on_delete: []const u8 = "",
    on_update: []const u8 = "",
    expression: []const u8 = "",
    /// CHECK ... NOT ENFORCED clears it.
    enforced: bool = true,
    /// FOREIGN KEY whose referenced table does not exist (yet).
    waiting: bool = false,
};

/// A foreign key with the slot of the table that has it.
pub const Reference = struct { table: u32 = 0, key: Key = .{} };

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
    sequence_exists: *const fn (ptr: *anyopaque, schema: []const u8, name: []const u8) bool,
    /// COLUMN_TYPE of a column, for SHOW CREATE TABLE.
    column_type: *const fn (ptr: *anyopaque, table: u32, index: usize, out: []u8) []const u8,
    /// A column's comment, or the table's (index past the columns).
    comment: *const fn (ptr: *anyopaque, table: u32, index: usize) []const u8,
    /// The table's `position`-th key or constraint, in SHOW CREATE TABLE's
    /// order; false past the last.
    key: *const fn (ptr: *anyopaque, table: u32, position: usize, out: *Key) bool,
    /// The `position`-th foreign key that waits for a table of this name.
    waiting: *const fn (ptr: *anyopaque, schema: []const u8, name: []const u8, position: usize, out: *Reference) bool,
    /// The `position`-th foreign key of another table that references table
    /// `parent`; null: of another schema's that references a table of
    /// `schema`.
    referencing: *const fn (ptr: *anyopaque, parent: ?u32, schema: []const u8, position: usize, out: *Reference) bool,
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
    for (&domain_bounds) |*entry| {
        if (!std.mem.eql(u8, entry.name, name)) continue;
        out.low = entry.low;
        out.high = entry.high;
        return;
    }
    if (starts(u8, name, "bit(") and name[name.len - 1] == ')') {
        const bits = std.fmt.parseInt(u8, name[4 .. name.len - 1], 10) catch return;
        out.low = 0;
        out.high = if (bits < 64) (@as(i128, 1) << @intCast(bits)) - 1 else 18446744073709551615;
    }
}
