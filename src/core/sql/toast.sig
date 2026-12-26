//! TOAST relations as the catalogs show them (Layer 0, round 10 catalog
//! lane), after PostgreSQL's toasting.c / heapam_relation_needs_toast_table.
//!
//! This engine keeps no TOAST tables: long values live in its own value
//! storage. PostgreSQL gives a heap table (or materialized view) whose
//! tuples could outgrow TOAST_TUPLE_THRESHOLD a TOAST table
//! pg_toast.pg_toast_<oid> with a unique index pg_toast_<oid>_index, and
//! tools read pg_class.reltoastrelid to find it. Both are derived here from
//! the table's columns and OID, like the row types of row_types.sig, so no
//! OID is allocated and nothing is stored:
//!   TOAST table = relation OID + 3 * table_type_base
//!   TOAST index = relation OID + 4 * table_type_base
//! Allocated OIDs stay below table_type_base, so neither collides with an
//! allocated OID or a derived row type.
const types = @import("types.sig");
const rel_settings = @import("rel_settings.sig");
const row_types = @import("row_types.sig");

pub const toast_base: u32 = 3 * row_types.table_type_base;
pub const toast_index_base: u32 = 4 * row_types.table_type_base;

/// The TOAST table OID of the relation with OID `relation`.
pub fn toastOf(relation: u32) u32 {
    return relation + toast_base;
}

/// The TOAST table's index OID.
pub fn toastIndexOf(relation: u32) u32 {
    return relation + toast_index_base;
}

/// The relation whose TOAST table `oid` is, or null.
pub fn relationOfToast(oid: u32) ?u32 {
    if (oid < toast_base + row_types.first_oid or oid >= toast_index_base) return null;
    return oid - toast_base;
}

/// The relation whose TOAST index `oid` is, or null.
pub fn relationOfToastIndex(oid: u32) ?u32 {
    if (oid < toast_index_base + row_types.first_oid or oid >= toast_index_base + row_types.table_type_base) return null;
    return oid - toast_index_base;
}

/// Whether `oid` is in a derived TOAST table's or index's range. Other
/// derived OIDs lie above toast_base too (index_catalog's unique index
/// OIDs from 0xb000_0000), so a bare `oid >= toast_base` is not a test.
pub fn derived(oid: u32) bool {
    return relationOfToast(oid) != null or relationOfToastIndex(oid) != null;
}

/// TOAST_TUPLE_THRESHOLD of 8192-byte blocks.
const toast_tuple_threshold: i64 = 2032;
/// SizeofHeapTupleHeader.
const heap_tuple_header: i64 = 23;

/// pg_toast_<oid> into `out`.
pub fn toastName(out: *[32]u8, relation: u32) []const u8 {
    return @import("std").fmt.bufPrint(out, "pg_toast_{d}", .{relation}) catch unreachable;
}

/// pg_toast_<oid>_index into `out`.
pub fn toastIndexName(out: *[40]u8, relation: u32) []const u8 {
    return @import("std").fmt.bufPrint(out, "pg_toast_{d}_index", .{relation}) catch unreachable;
}

/// Whether a relation of `relkind` with `columns` has a TOAST table
/// (needs_toast_table: heap tables and materialized views only;
/// heapam_relation_needs_toast_table for the width). `settings`: the
/// table's rel_settings list, for SET STORAGE. PostgreSQL drops a TOAST
/// table no longer needed at the next rewrite; this derived one goes at
/// once.
pub fn needsToast(relkind: u8, columns: anytype, settings: []const u8) bool {
    if (relkind != 'r' and relkind != 'm') return false;
    var data_length: i64 = 0;
    var maxlength_unknown = false;
    var toastable = false;
    for (columns, 1..) |*column, attnum| {
        // A virtual generated column has no storage.
        if (column.virtual) continue;
        const info = types.typeInfo(column.data_type);
        data_length = alignNominal(data_length, info.alignment);
        if (info.len > 0) {
            data_length += info.len;
            continue;
        }
        const max = maximumSize(info.oid, column.typmod);
        if (max < 0) maxlength_unknown = true else data_length += max;
        const storage = if (settings.len == 0) null else rel_settings.columnSetting(settings, attnum, 's');
        if ((if (storage) |letter| letter[0] else types.typeStorage(column.data_type)) != 'p') toastable = true;
    }
    if (!toastable) return false;
    if (maxlength_unknown) return true;
    const bitmap: i64 = @intCast((columns.len + 7) / 8);
    const tuple_length = maxAlign(heap_tuple_header + bitmap) + maxAlign(data_length);
    return tuple_length > toast_tuple_threshold;
}

fn alignNominal(length: i64, alignment: u8) i64 {
    const unit: i64 = switch (alignment) {
        'd' => 8,
        'i' => 4,
        's' => 2,
        else => 1,
    };
    return @divTrunc(length + unit - 1, unit) * unit;
}

fn maxAlign(length: i64) i64 {
    return @divTrunc(length + 7, 8) * 8;
}

/// type_maximum_size (format_type.c) in a UTF8 database: -1 for an
/// unlimited-width type.
fn maximumSize(oid: u32, typmod: i32) i64 {
    if (typmod < 0) return -1;
    return switch (oid) {
        // bpchar, varchar: characters of up to 4 bytes after the header.
        1042, 1043 => (@as(i64, typmod) - 4) * 4 + 4,
        // numeric_maximum_size.
        1700 => {
            if (typmod < 4) return -1;
            const precision: i64 = ((@as(i64, typmod) - 4) >> 16) & 0xffff;
            return 8 + @divTrunc(precision + 6, 4) * 2;
        },
        // bit, varbit.
        1560, 1562 => @divTrunc(@as(i64, typmod) + 7, 8) + 8,
        else => -1,
    };
}
