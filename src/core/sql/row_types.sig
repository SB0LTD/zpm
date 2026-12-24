//! Table row types (Layer 0, B11 wave 6 records lane), after PostgreSQL's
//! heap_create_with_catalog / AddNewRelationType.
//!
//! PostgreSQL gives every table, view, materialized view and partitioned
//! table a composite pg_type row (typtype 'c', typrelid the relation) and an
//! array type over it. This engine derives both OIDs from the relation's OID
//! instead of taking them from the OID counter, so allocated OIDs, change
//! records and catalog images stay exactly as they were and old logs gain
//! row types on replay:
//!   row type   = relation OID + table_type_base
//!   array type = relation OID + 2 * table_type_base
//! Allocated OIDs stay below table_type_base (the counter reports
//! TableCapacity, 54000, at it; replay refuses records naming OIDs there), so
//! the derived OIDs never collide with an allocated one and both fit the
//! i32 typmod a record value carries (types.oidType).
//!
//! A row type's fields are the relation's columns in order: a record column
//! is a field of its composite type (typmod -1), anything else a field of its
//! built-in type and typmod (catalog_objects.CompositeField).
const types = @import("types.sig");
const catalog_objects = @import("catalog_objects.sig");
const Error = types.Error;

pub const first_oid: u32 = 16384;
/// 2^29: allocated OIDs stay below it.
pub const table_type_base: u32 = 0x2000_0000;

/// The row type OID of the relation with OID `relation`.
pub fn rowTypeOf(relation: u32) u32 {
    return relation + table_type_base;
}

/// The array type OID over the relation's row type.
pub fn arrayTypeOf(relation: u32) u32 {
    return relation + 2 * table_type_base;
}

/// The relation whose row type `oid` is, or null.
pub fn relationOfRowType(oid: u32) ?u32 {
    if (oid < table_type_base + first_oid or oid >= 2 * table_type_base) return null;
    return oid - table_type_base;
}

/// The relation whose row type's array type `oid` is, or null.
pub fn relationOfArrayType(oid: u32) ?u32 {
    if (oid < 2 * table_type_base + first_oid or oid >= 3 * table_type_base) return null;
    return oid - 2 * table_type_base;
}

/// Whether an OID the counter hands out (or a change record names) may be
/// allocated: below table_type_base. `width` consecutive OIDs from `oid`.
pub fn allocatable(oid: u32, width: u32) bool {
    return oid < table_type_base and width <= table_type_base - oid;
}

/// The array type OID over a composite type or row type `typmod` (a
/// record[] value's typmod), 2287 `_record` for an anonymous record.
pub fn recordArrayTypeOid(typmod: i32) u32 {
    if (typmod <= 0) return 2287;
    const oid: u32 = @intCast(typmod);
    if (relationOfRowType(oid)) |relation| return arrayTypeOf(relation);
    // A composite type's array type is the OID after it.
    return oid + 1;
}

/// The element type a composite array type OID `oid` names: a table's row
/// type for its array, else the OID before it (callers check it is a live
/// composite type).
pub fn elementOfArrayType(oid: u32) u32 {
    if (relationOfArrayType(oid)) |relation| return rowTypeOf(relation);
    return oid - 1;
}

/// Relation kinds that have a row type (pg_class.reltype != 0).
pub fn hasRowType(relkind: u8) bool {
    return relkind == 'r' or relkind == 'v' or relkind == 'm' or relkind == 'p' or relkind == 'f';
}

/// The composite field a table column contributes to its row type.
pub fn columnField(column: anytype) catalog_objects.CompositeField {
    const domain: u32 = if (@hasField(@TypeOf(column.*), "domain")) column.domain else 0;
    if (column.data_type == .record) return .{ .name = column.name.slice(), .oid = types.recordTypeOid(column.typmod), .typmod = -1, .domain = domain };
    if (types.elementData(column.data_type) == .record) return .{ .name = column.name.slice(), .oid = types.record_array_oid, .typmod = column.typmod, .domain = domain };
    // A user base type column (round 17, types lane): the base type's OID
    // with the representation's marker (types.baseFieldTypmod).
    if (types.baseFieldTypmod(column.data_type)) |marker| if (column.typmod > 0)
        return .{ .name = column.name.slice(), .oid = @intCast(column.typmod), .typmod = marker, .domain = domain };
    return .{ .name = column.name.slice(), .oid = types.typeOid(column.data_type), .typmod = column.typmod, .domain = domain };
}

/// The fields of a row type: a composite type's catalog bytes or a
/// relation's columns (`Column` is the table column type).
pub fn Fields(comptime Column: type) type {
    return struct {
        bytes: catalog_objects.CompositeFields = .{ .bytes = &.{} },
        columns: []const Column = &.{},

        pub fn ofBytes(bytes: []const u8) @This() {
            return .{ .bytes = .{ .bytes = bytes } };
        }

        pub fn ofColumns(columns: []const Column) @This() {
            return .{ .columns = columns };
        }

        pub fn next(self: *@This()) ?catalog_objects.CompositeField {
            if (self.columns.len != 0) {
                const field = columnField(&self.columns[0]);
                self.columns = self.columns[1..];
                return field;
            }
            return self.bytes.next();
        }
    };
}

/// Writes a relation's row type fields in catalog_objects.CompositeFields
/// layout (the runtime's composite layout hook); TextCapacity when `out`
/// is too small.
pub fn writeLayout(columns: anytype, out: []u8) Error![]const u8 {
    var used: usize = 0;
    for (columns) |*column| {
        const field = columnField(column);
        const length = 1 + field.name.len + 8;
        if (field.name.len > 255 or length > out.len - used) return error.TextCapacity;
        // Layout buffers hold every column at its longest name; a domain
        // prefix that would not fit is left out (its column then reads as
        // its value type, without the domain's checks).
        const prefix: usize = if (field.domain != 0 and catalog_objects.composite_domain_prefix + length <= out.len - used) catalog_objects.composite_domain_prefix else 0;
        if (prefix != 0) {
            // A domain column's prefix entry (catalog_objects.CompositeField).
            out[used] = 0;
            for (0..4) |byte| out[used + 1 + byte] = @truncate(field.domain >> @intCast(byte * 8));
            used += prefix;
        }
        const encoded = out[used..][0..length];
        encoded[0] = @intCast(field.name.len);
        @memcpy(encoded[1..][0..field.name.len], field.name);
        for ([_]u32{ field.oid, @bitCast(field.typmod) }, 0..) |word, index| {
            for (0..4) |byte| encoded[1 + field.name.len + index * 4 + byte] = @truncate(word >> @intCast(byte * 8));
        }
        used += length;
    }
    return out[0..used];
}
