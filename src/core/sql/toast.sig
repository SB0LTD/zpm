//! TOAST relations as the catalogs show them (Layer 0, round 10 catalog
//! lane), after PostgreSQL's toasting.c / heapam_relation_needs_toast_table.
//!
//! This engine keeps no TOAST tables: long values live in its own value
//! storage (value_heap.sig). A value there wider than the table's
//! toast_tuple_target is what the TOAST table shows: chunk_id is its place
//! in that storage, the chunks are its bytes. PostgreSQL gives a heap table (or materialized view) whose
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

/// TOAST_MAX_CHUNK_SIZE.
pub const chunk_bytes: usize = 1996;
/// TOAST_TUPLE_TARGET_MAIN: a MAIN value leaves the tuple only past it.
pub const main_target: usize = 8160;

/// A catalog with a TOAST table (DECLARE_TOAST in PostgreSQL's catalog
/// headers): the catalog, its TOAST table and that table's index.
pub const CatalogToast = struct { relation: u32, table: u32, index: u32 };
pub const catalog_toasts = [_]CatalogToast{
    .{ .relation = 2600, .table = 4159, .index = 4160 }, // pg_aggregate
    .{ .relation = 2604, .table = 2830, .index = 2831 }, // pg_attrdef
    .{ .relation = 3456, .table = 6175, .index = 6176 }, // pg_collation
    .{ .relation = 2606, .table = 2832, .index = 2833 }, // pg_constraint
    .{ .relation = 1262, .table = 4177, .index = 4178 }, // pg_database
    .{ .relation = 2964, .table = 2966, .index = 2967 }, // pg_db_role_setting
    .{ .relation = 826, .table = 4143, .index = 4144 }, // pg_default_acl
    .{ .relation = 2609, .table = 2834, .index = 2835 }, // pg_description
    .{ .relation = 3466, .table = 4145, .index = 4146 }, // pg_event_trigger
    .{ .relation = 3079, .table = 4147, .index = 4148 }, // pg_extension
    .{ .relation = 2328, .table = 4149, .index = 4150 }, // pg_foreign_data_wrapper
    .{ .relation = 1417, .table = 4151, .index = 4152 }, // pg_foreign_server
    .{ .relation = 3118, .table = 4153, .index = 4154 }, // pg_foreign_table
    .{ .relation = 2610, .table = 6351, .index = 6352 }, // pg_index
    .{ .relation = 3394, .table = 4155, .index = 4156 }, // pg_init_privs
    .{ .relation = 2612, .table = 4157, .index = 4158 }, // pg_language
    .{ .relation = 2615, .table = 4163, .index = 4164 }, // pg_namespace
    .{ .relation = 6243, .table = 6244, .index = 6245 }, // pg_parameter_acl
    .{ .relation = 3350, .table = 4165, .index = 4166 }, // pg_partitioned_table
    .{ .relation = 3256, .table = 4167, .index = 4168 }, // pg_policy
    .{ .relation = 1255, .table = 2836, .index = 2837 }, // pg_proc
    .{ .relation = 6106, .table = 6228, .index = 6229 }, // pg_publication_rel
    .{ .relation = 2618, .table = 2838, .index = 2839 }, // pg_rewrite
    .{ .relation = 3596, .table = 3598, .index = 3599 }, // pg_seclabel
    .{ .relation = 2396, .table = 2846, .index = 2847 }, // pg_shdescription
    .{ .relation = 3592, .table = 4060, .index = 4061 }, // pg_shseclabel
    .{ .relation = 2619, .table = 2840, .index = 2841 }, // pg_statistic
    .{ .relation = 3381, .table = 3439, .index = 3440 }, // pg_statistic_ext
    .{ .relation = 3429, .table = 3430, .index = 3431 }, // pg_statistic_ext_data
    .{ .relation = 6100, .table = 4183, .index = 4184 }, // pg_subscription
    .{ .relation = 1213, .table = 4185, .index = 4186 }, // pg_tablespace
    .{ .relation = 2620, .table = 2336, .index = 2337 }, // pg_trigger
    .{ .relation = 3600, .table = 4169, .index = 4170 }, // pg_ts_dict
    .{ .relation = 1247, .table = 4171, .index = 4172 }, // pg_type
    .{ .relation = 1418, .table = 4173, .index = 4174 }, // pg_user_mapping
};

/// pg_database, one of them.
pub const database_relation: u32 = 1262;

/// The catalog TOAST table or index with OID `oid`.
pub fn catalogToast(oid: u32) ?*const CatalogToast {
    for (&catalog_toasts) |*entry| if (entry.table == oid or entry.index == oid) return entry;
    return null;
}

/// A `.toast_chunks` source of a catalog's TOAST table: no user table.
pub const no_slot: usize = 0xffff_ffff;

pub const Named = struct { relation: u32, index: bool };

/// The relation a name in pg_toast stands for: pg_toast_<oid>[_index].
pub fn parseName(name: []const u8) ?Named {
    const prefix = "pg_toast_";
    const suffix = "_index";
    if (name.len <= prefix.len or !types.same(name[0..prefix.len], prefix)) return null;
    var digits = name[prefix.len..];
    const index = digits.len > suffix.len and types.same(digits[digits.len - suffix.len ..], suffix);
    if (index) digits = digits[0 .. digits.len - suffix.len];
    if (digits.len == 0 or digits.len > 10 or digits[0] == '0') return null;
    var value: u64 = 0;
    for (digits) |digit| {
        if (digit < '0' or digit > '9') return null;
        value = value * 10 + (digit - '0');
    }
    return if (value > 0xffff_ffff) null else .{ .relation = @intCast(value), .index = index };
}

/// TOAST_TUPLE_THRESHOLD of 8192-byte blocks.
pub const toast_tuple_threshold: i64 = 2032;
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
