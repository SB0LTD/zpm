//! Versioned catalog base relations (Layer 0, design §4.10, review M2).
//!
//! The catalog is ordinary MVCC data: four base relations stored with the
//! same row directory and version arena as user tables (storage.sig), so a
//! table's existence follows exactly the same snapshot visibility rules as
//! its rows and DDL is transactional:
//!
//!   cat_relations  (oid, relname, relkind, relnamespace, slot)   tables + sequences rows
//!   cat_attributes (attrelid, attnum, attname, atttypid, attnotnull, attpk)  tables x columns
//!   cat_attrdef    (adrelid, adnum, adbin)                       tables x columns (empty until defaults)
//!   cat_sequences  (seqrelid, start, increment, max, min, cycle)  sequences
//!                  (values are non-transactional and live in the sequence slots)
//!   cat_namespaces pg_catalog (11), public (2200), information_schema,
//!                  pg_toast (99): static;
//!                  user schemas are cat_relations rows of relkind 'n'
//!                  (Config.schemas slots) and tables carry their namespace
//!
//! Every relation is sized by the user-object limits (Config.tables,
//! columns, sequences) with two versions per row, so user DDL hits
//! TableCapacity before the catalog fills; a catalog exhaustion is
//! CatalogCapacity (53200) and rolls the statement back. Every name lookup
//! reads cat_relations under the statement snapshot. A dropped table's
//! storage slot is reused only after its catalog version passes the
//! reclamation horizon.
const types = @import("types.sig");
const storage = @import("storage.sig");
const math = @import("std").math;
const std = @import("std");
const Error = types.Error;

pub const Relation = enum(u8) { relations = 0, attributes = 1, attrdef = 2, sequences = 3 };

pub const Namespace = struct { oid: u32, name: []const u8 };

pub const namespaces = [_]Namespace{
    .{ .oid = 11, .name = "pg_catalog" },
    .{ .oid = 2200, .name = "public" },
    .{ .oid = information_namespace, .name = "information_schema" },
    // The TOAST relations toast.sig derives; closed to user objects.
    .{ .oid = 99, .name = "pg_toast" },
};

pub const public_namespace: u32 = 2200;
pub const catalog_namespace: u32 = 11;
pub const information_namespace: u32 = 13000;
pub const toast_namespace: u32 = 99;

/// System views (design §4.10): virtual relations computed at scan time from
/// the catalog base relations, the table definitions and the static type
/// table under the statement snapshot. Some legacy metadata columns use
/// text representations. SQL identifiers use name (OID 19) and
/// cardinal_number uses int4.
pub const View = enum(u8) { pg_type, pg_namespace, pg_class, pg_attribute, pg_index, pg_attrdef, pg_sequence, schemata, tables, columns, table_constraints, key_column_usage, pg_indexes, pg_views, pg_matviews, pg_inherits,
    // Routines, triggers and rules (B11 wave 3).
    pg_proc, pg_trigger, pg_rewrite, pg_rules,
    // Catalog objects (B11 wave 3, catalog_objects.sig).
    pg_roles, pg_authid, pg_auth_members, pg_policy, pg_policies, pg_description, pg_shdescription, pg_foreign_data_wrapper, pg_foreign_server, pg_publication, pg_extension, pg_tables, table_privileges, pg_enum, pg_database, pg_am, pg_collation, pg_constraint, pg_statistic_ext,
    pg_publication_rel, pg_publication_namespace, pg_settings, pg_depend, pg_tablespace, pg_foreign_table,
    pg_init_privs, pg_cast, pg_transform, pg_language, pg_operator, pg_opclass, pg_opfamily, pg_ts_parser, pg_ts_template, pg_ts_dict, pg_ts_config, pg_default_acl, pg_conversion, pg_range, pg_event_trigger, pg_partitioned_table, pg_subscription,
    pg_seclabel, pg_shseclabel, pg_seclabels, pg_db_role_setting, pg_amop, pg_amproc, pg_largeobject, pg_largeobject_metadata, sequence_state, toast_chunks, pg_parameter_acl,
    // Role views over pg_authid (roles lane, 0.5.0).
    pg_user, pg_shadow, pg_group,
    // User aggregates (round 2, routines lane).
    pg_aggregate,
    // The session's open cursors (E121-08, B11 wave 5).
    pg_cursors,
    // The rest of information_schema (B11 wave 5, information_schema.sig).
    administrable_role_authorizations, applicable_roles, attributes, character_sets, check_constraint_routine_usage,
    check_constraints, collation_character_set_applicability, collations, column_column_usage, column_domain_usage,
    column_options, column_privileges, column_udt_usage, constraint_column_usage, constraint_table_usage,
    data_type_privileges, domain_constraints, domain_udt_usage, domains, element_types, enabled_roles,
    foreign_data_wrapper_options, foreign_data_wrappers, foreign_server_options, foreign_servers,
    foreign_table_options, foreign_tables, information_schema_catalog_name, parameters, referential_constraints,
    role_column_grants, role_routine_grants, role_table_grants, role_udt_grants, role_usage_grants,
    routine_column_usage, routine_privileges, routine_routine_usage, routine_sequence_usage, routine_table_usage,
    routines, sequences, sql_features, sql_implementation_info, sql_parts, sql_sizing, transforms,
    triggered_update_columns, triggers, udt_privileges, usage_privileges, user_defined_types, user_mapping_options,
    user_mappings, view_column_usage, view_routine_usage, view_table_usage, views,
    _pg_foreign_data_wrappers, _pg_foreign_servers, _pg_foreign_table_columns, _pg_foreign_tables, _pg_user_mappings,
    // Monitoring (B12 wave 7, ddl-compat; activity.sig).
    pg_stat_progress_copy,
    pg_stat_activity, pg_locks, pg_stat_all_tables, pg_stat_user_tables, pg_statio_all_tables, pg_statio_user_tables,
    pg_stat_database, pg_stat_all_indexes, pg_stat_user_indexes, pg_statio_all_indexes, pg_statio_user_indexes,
    // B11 wave 7 (functions lane): the extensions CREATE EXTENSION offers.
    pg_available_extensions,
    // The embedding server's statistics (operations lane 0.5.0;
    // activity.Registry.server_stats / .memory).
    ramsql_stat_server, ramsql_stat_memory,
    // The session's prepared statements (PREPARE and named protocol
    // Parse; PostgreSQL 18's pg_prepared_statements).
    pg_prepared_statements,
    // Server internals system_views.sql grants to pg_read_all_stats only
    // (round 13, security lane): no asynchronous I/O, memory contexts or
    // shared memory segments exist here, so they read no rows.
    pg_aios, pg_backend_memory_contexts, pg_shmem_allocations, pg_shmem_allocations_numa,
    // A text search configuration's dictionaries per token type (types
    // lane round 5).
    pg_ts_config_map,
    // User mappings (round 6, catalog lane).
    pg_user_mapping,
    // system_views.sql's pg_sequences (round 7).
    pg_sequences,
    // Dependencies on roles (shared objects): owners, ACL grantees and
    // policy roles (round 9).
    pg_shdepend,
    // Planner statistics (round 10, catalog lane): the engine keeps none,
    // so both have their columns and no rows.
    pg_statistic, pg_stats, pg_statistic_ext_data,
    // pg_available_extensions() in FROM (near lane round 19): the
    // function the view selects from (name, default_version, comment).
    // Not a relation: only the binder's FROM function names it.
    available_extensions_function };

/// The server_version the PostgreSQL wire reports (src/db/store.sig) and
/// version()'s text: PostgreSQL's format with this build's target.
pub const server_version = "18.7";
pub const version_text = "PostgreSQL " ++ server_version ++ " on " ++ @tagName(@import("builtin").cpu.arch) ++ "-" ++
    @tagName(@import("builtin").os.tag) ++ ", compiled by Sig, " ++ (if (@sizeOf(usize) == 8) "64-bit" else "32-bit");
/// version() for an embedding product (Config.product).
pub fn productVersionText(comptime product: []const u8, comptime release: []const u8) []const u8 {
    return product ++ " (PostgreSQL " ++ release ++ " protocol) on " ++ @tagName(@import("builtin").cpu.arch) ++ "-" ++
        @tagName(@import("builtin").os.tag) ++ ", compiled by Sig, " ++ (if (@sizeOf(usize) == 8) "64-bit" else "32-bit");
}
pub const pg16_version_text = "PostgreSQL 16.0 on " ++ @tagName(@import("builtin").cpu.arch) ++ "-" ++
    @tagName(@import("builtin").os.tag) ++ ", compiled by Sig, " ++ (if (@sizeOf(usize) == 8) "64-bit" else "32-bit");

pub const sql_language_oid: u32 = 14;
pub const plpgsql_language_oid: u32 = 13002;

pub const DatabaseCatalogRow = struct {
    oid: u32,
    owner: u32,
    name: []const u8,
    is_template: bool = false,
    allow_connections: bool = true,
    /// Other sessions using it (0 for the statement's own database).
    clients: u32 = 0,
    /// With use_session_database_name and session_rows: this row is the
    /// store's own database, listed under the session's database name.
    session: bool = false,
};
pub const DatabaseCatalogProvider = struct {
    context: ?*const anyopaque = null,
    row: *const fn (?*const anyopaque, usize) ?DatabaseCatalogRow,
    /// A single-store listener may admit aliases for its only database.
    use_session_database_name: bool = false,
    /// With use_session_database_name: only rows marked `session` take the
    /// session's database name; the others (postgres, template1,
    /// template0, ...) keep their own, and one named like the session's
    /// database is hidden behind it. Without it every row is the session's
    /// database (the provider's single-row form).
    session_rows: bool = false,
    capacity: u16,
    /// This store's own database (its row's oid). 0: the row whose name is
    /// the session's database.
    oid: u32 = 0,
    /// The engine (a Database of the same type) that holds the database of
    /// row `index`, null for this one, a free row or one still opening.
    /// With it roles, memberships, role settings, tablespaces, database
    /// attributes and database grants are the whole cluster's: a commit
    /// that changes them goes through beginShared.
    peer: ?*const fn (?*const anyopaque, usize) ?*anyopaque = null,
};

/// A pg_database entry as the session sees it: its name and whether it is
/// the session's (current) database.
pub const DatabaseEntry = struct { row: DatabaseCatalogRow, name: []const u8, current: bool };

/// Entry `index` of `provider` for a session connected to
/// `session_database`, or null (no row, or hidden behind the session's).
pub fn databaseEntry(provider: DatabaseCatalogProvider, index: usize, session_database: []const u8) ?DatabaseEntry {
    const row = provider.row(provider.context, index) orelse return null;
    if (!provider.use_session_database_name)
        return .{ .row = row, .name = row.name, .current = if (provider.oid != 0) row.oid == provider.oid else types.same(row.name, session_database) };
    if (row.session or !provider.session_rows) return .{ .row = row, .name = session_database, .current = true };
    if (types.same(row.name, session_database)) return null;
    return .{ .row = row, .name = row.name, .current = false };
}

/// A system view column. information_schema columns carry their domain
/// (sql_identifier, cardinal_number, character_data, yes_or_no,
/// time_stamp); the wire reports the domain's base type and typmod.
pub const ViewColumn = struct { name: []const u8, ty: types.Type, typmod: i32 = -1, domain: ?information_schema.Domain = null };

const information_schema = @import("information_schema.sig");

fn col(name: []const u8, ty: types.Type) ViewColumn {
    return .{ .name = name, .ty = ty };
}

/// The built-in functions pg_proc.dat marks proleakproof (PostgreSQL
/// 18.7; opr_sanity lists them), sorted by OID.
const leakproof_builtins = [_]u16{
    56, 57, 60, 61, 62, 63, 64, 65, 66, 67, 68, 69, 70, 72, 73, 74, 84, 144, 145, 146,
    147, 148, 149, 150, 151, 157, 158, 159, 160, 161, 162, 163, 164, 165, 166, 167, 168, 169, 184, 185,
    235, 236, 240, 241, 242, 243, 244, 245, 246, 247, 248, 249, 250, 251, 252, 253, 287, 288, 289, 290,
    291, 292, 293, 294, 295, 296, 297, 298, 299, 300, 301, 302, 303, 304, 305, 306, 307, 308, 309, 310,
    311, 313, 316, 318, 350, 351, 354, 355, 356, 358, 359, 360, 377, 404, 406, 407, 409, 458, 459, 467,
    468, 469, 470, 471, 472, 474, 475, 476, 477, 478, 479, 481, 482, 619, 652, 655, 656, 657, 658, 659,
    677, 678, 679, 680, 681, 716, 717, 740, 741, 742, 743, 754, 830, 831, 832, 833, 834, 835, 836, 842,
    852, 853, 854, 855, 856, 857, 888, 889, 890, 891, 892, 893, 920, 921, 922, 923, 924, 925, 926, 999,
    1048, 1049, 1050, 1051, 1052, 1053, 1063, 1064, 1078, 1086, 1087, 1088, 1089, 1090, 1091, 1092, 1102, 1103, 1104, 1105,
    1106, 1107, 1145, 1152, 1153, 1154, 1155, 1156, 1157, 1162, 1163, 1164, 1165, 1166, 1167, 1246, 1265, 1288, 1292, 1314,
    1315, 1319, 1352, 1353, 1354, 1355, 1356, 1357, 1358, 1370, 1400, 1401, 1462, 1463, 1464, 1465, 1466, 1467, 1482, 1483,
    1484, 1485, 1486, 1581, 1582, 1592, 1593, 1594, 1595, 1596, 1638, 1639, 1666, 1667, 1668, 1669, 1670, 1671, 1672, 1691,
    1692, 1693, 1740, 1742, 1743, 1781, 1782, 1850, 1851, 1852, 1853, 1854, 1855, 1856, 1857, 1858, 1859, 1860, 1861, 1948,
    1949, 1950, 1951, 1952, 1953, 1954, 2045, 2052, 2053, 2054, 2055, 2056, 2057, 2160, 2161, 2163, 2164, 2166, 2174, 2175,
    2177, 2178, 2180, 2188, 2189, 2190, 2191, 2192, 2193, 2194, 2195, 2311, 2321, 2557, 2558, 2790, 2791, 2792, 2793, 2794,
    2954, 2955, 2956, 2957, 2958, 2959, 2960, 3231, 3232, 3233, 3234, 3235, 3236, 3251, 3308, 3309, 3419, 3420, 3421, 3422,
    3696, 4113, 4114, 4115, 4116, 4117, 4118, 4119, 4123, 5034, 5035, 5036, 5037, 5084, 5085, 5096, 6342, 6343, 6364, 6365,
    6367, 6368, 6369, 6393, 6394,
};

/// pg_proc.proleakproof of built-in function `oid`.
pub fn leakproofBuiltin(oid: i64) bool {
    if (oid <= 0 or oid > std.math.maxInt(u16)) return false;
    const wanted: u16 = @intCast(oid);
    var low: usize = 0;
    var high: usize = leakproof_builtins.len;
    while (low < high) {
        const middle = (low + high) / 2;
        if (leakproof_builtins[middle] < wanted) low = middle + 1 else high = middle;
    }
    return low < leakproof_builtins.len and leakproof_builtins[low] == wanted;
}

const pg_type_columns = [_]ViewColumn{
    col("oid", .oid), col("typname", .name), col("typnamespace", .oid), col("typlen", .int2), col("typtype", .pg_internal_char), col("typcategory", .pg_internal_char),
    col("typarray", .oid), col("typdelim", .pg_internal_char), col("typinput", .text), col("typbasetype", .oid), col("typelem", .oid),
    col("typowner", .oid), col("typtypmod", .int4), col("typnotnull", .boolean), col("typrelid", .oid), col("typcollation", .oid),
    col("typacl", types.arrayType(.aclitem).?), col("typisdefined", .boolean), col("typstorage", .pg_internal_char),
    // A domain's DEFAULT expression (domains lane, B11 wave 6).
    col("typdefault", .text),
    // I/O and storage columns drivers read (U-06, wave 7 wire lane:
    // Npgsql joins pg_proc on typreceive to find array types).
    col("typreceive", .regproc), col("typsend", .regproc), col("typoutput", .regproc),
    col("typmodin", .regproc),   col("typmodout", .regproc), col("typanalyze", .regproc),
    col("typalign", .pg_internal_char), col("typbyval", .boolean), col("typndims", .int4),
    col("typsubscript", .regproc), col("typispreferred", .boolean),
    // A domain's DEFAULT as an expression (typdefault keeps its text).
    nodeTree("typdefaultbin"),
};
/// The columns every pg_type row producer writes before typeRow adds the
/// I/O columns (U-06).
pub const pg_type_base_columns = 20;
/// pg_type.typacl (round 6 ddl: computed only when read).
pub const pg_type_acl_column = 16;
const pg_namespace_columns = [_]ViewColumn{ col("oid", .oid), col("nspname", .name), col("nspowner", .oid), col("nspacl", types.arrayType(.aclitem).?) };
pub const pg_namespace_acl_column = pg_namespace_columns.len - 1;
const pg_enum_columns = [_]ViewColumn{ col("oid", .oid), col("enumtypid", .oid), col("enumsortorder", .float4), col("enumlabel", .name) };
pub const utf8_encoding: i64 = 6;
pub const default_tablespace: i64 = 1663;
pub const global_tablespace: i64 = 1664;
const pg_database_columns = [_]ViewColumn{
    col("oid", .oid), col("datname", .name), col("datdba", .oid), col("encoding", .int4),
    col("datlocprovider", .pg_internal_char), col("datistemplate", .boolean), col("datallowconn", .boolean),
    col("datconnlimit", .int4), col("datfrozenxid", .xid), col("datminmxid", .xid), col("dattablespace", .oid),
    col("datcollate", .text), col("datctype", .text), col("daticulocale", .text), col("datlocale", .text),
    col("daticurules", .text), col("datcollversion", .text), col("datacl", types.arrayType(.aclitem).?),
};
pub const constraint_catalog: u32 = 2606;
pub const attrdef_catalog: u32 = 2604;
pub const heap_access_method: u32 = 2;
pub const btree_access_method: u32 = 403;
pub const hash_access_method: u32 = 405;
pub const access_methods = [_]struct { oid: u32, name: []const u8, kind: u8, handler: u32, handler_name: []const u8, result: u32 }{
    .{ .oid = heap_access_method, .name = "heap", .kind = 't', .handler = 3, .handler_name = "heap_tableam_handler", .result = 269 },
    .{ .oid = btree_access_method, .name = "btree", .kind = 'i', .handler = 330, .handler_name = "bthandler", .result = 325 },
    .{ .oid = hash_access_method, .name = "hash", .kind = 'i', .handler = 331, .handler_name = "hashhandler", .result = 325 },
    // B11 wave 7 (functions lane): catalog-only index methods.
    .{ .oid = 783, .name = "gist", .kind = 'i', .handler = 332, .handler_name = "gisthandler", .result = 325 },
    .{ .oid = 2742, .name = "gin", .kind = 'i', .handler = 333, .handler_name = "ginhandler", .result = 325 },
    .{ .oid = 3580, .name = "brin", .kind = 'i', .handler = 335, .handler_name = "brinhandler", .result = 325 },
    .{ .oid = 4000, .name = "spgist", .kind = 'i', .handler = 334, .handler_name = "spghandler", .result = 325 },
};
/// pg_description rows initdb loads for built-in objects (pg_am.dat and
/// pg_operator.dat descr fields; round 7, psqlmisc lane): the ones psql's
/// describe commands show here. A COMMENT ON replaces one.
pub const builtin_descriptions = [_]struct { objoid: u32, classoid: u32, text: []const u8 }{
    .{ .objoid = heap_access_method, .classoid = 2601, .text = "heap table access method" },
    .{ .objoid = btree_access_method, .classoid = 2601, .text = "b-tree index access method" },
    .{ .objoid = hash_access_method, .classoid = 2601, .text = "hash index access method" },
    .{ .objoid = 783, .classoid = 2601, .text = "GiST index access method" },
    .{ .objoid = 2742, .classoid = 2601, .text = "GIN index access method" },
    .{ .objoid = 4000, .classoid = 2601, .text = "SP-GiST index access method" },
    .{ .objoid = 3580, .classoid = 2601, .text = "block range index (BRIN) access method" },
    .{ .objoid = 558, .classoid = 2617, .text = "negate" },
    .{ .objoid = 1070, .classoid = 2617, .text = "equal" },
    .{ .objoid = 1071, .classoid = 2617, .text = "not equal" },
    .{ .objoid = 1072, .classoid = 2617, .text = "less than" },
    .{ .objoid = 1073, .classoid = 2617, .text = "greater than" },
    .{ .objoid = 1074, .classoid = 2617, .text = "less than or equal" },
    .{ .objoid = 1075, .classoid = 2617, .text = "greater than or equal" },
    .{ .objoid = 2750, .classoid = 2617, .text = "overlaps" },
    .{ .objoid = 2751, .classoid = 2617, .text = "contains" },
    .{ .objoid = 2752, .classoid = 2617, .text = "is contained by" },
};

/// The built-in description of (objoid, classoid); classoid 0 matches any.
pub fn builtinDescription(objoid: u32, classoid: u32) ?[]const u8 {
    for (builtin_descriptions) |row| if (row.objoid == objoid and (classoid == 0 or row.classoid == classoid)) return row.text;
    return null;
}

pub const internal_type_oid: u32 = 2281;
pub const builtin_pseudo_types = [_]struct { oid: u32, name: []const u8, bytes: i16, input: []const u8, storage: u8 = 'p' }{
    .{ .oid = 269, .name = "table_am_handler", .bytes = 4, .input = "table_am_handler_in" },
    .{ .oid = 325, .name = "index_am_handler", .bytes = 4, .input = "index_am_handler_in" },
    .{ .oid = internal_type_oid, .name = "internal", .bytes = @sizeOf(usize), .input = "internal_in" },
    .{ .oid = types.catalog_anyarray_oid, .name = "anyarray", .bytes = -1, .input = "anyarray_in", .storage = 'x' },
    .{ .oid = 2278, .name = "void", .bytes = 4, .input = "void_in" },
};

/// Base types the catalogs themselves use (system columns, pg_index,
/// node trees, regclass casts) without a value type of their own: their
/// pg_type rows and array types, with PostgreSQL 18's identities (B11
/// wave 6, catalog lane).
pub const catalog_types = [_]struct { oid: u32, name: []const u8, len: i16, category: u8, array: u32, element: u32 = 0, input: []const u8, storage: u8 = 'p', array_name: []const u8 = "" }{
    .{ .oid = 22, .name = "int2vector", .len = -1, .category = 'A', .array = 1006, .element = 21, .input = "int2vectorin", .array_name = "_int2vector" },
    .{ .oid = 29, .name = "cid", .len = 4, .category = 'U', .array = 1012, .input = "cidin", .array_name = "_cid" },
    .{ .oid = 30, .name = "oidvector", .len = -1, .category = 'A', .array = 1013, .element = 26, .input = "oidvectorin", .array_name = "_oidvector" },
    .{ .oid = 194, .name = "pg_node_tree", .len = -1, .category = 'Z', .array = 0, .input = "pg_node_tree_in", .storage = 'x' },
    .{ .oid = 2205, .name = "regclass", .len = 4, .category = 'N', .array = 2210, .input = "regclassin", .array_name = "_regclass" },
    .{ .oid = 4089, .name = "regnamespace", .len = 4, .category = 'N', .array = 4090, .input = "regnamespacein", .array_name = "_regnamespace" },
    .{ .oid = 2202, .name = "regprocedure", .len = 4, .category = 'N', .array = 2207, .input = "regprocedurein", .array_name = "_regprocedure" },
    .{ .oid = 4096, .name = "regrole", .len = 4, .category = 'N', .array = 4097, .input = "regrolein", .array_name = "_regrole" },
};

pub fn builtinRoutineName(oid: u32) ?[]const u8 {
    for (access_methods) |am| if (am.handler == oid) return am.handler_name;
    for (builtin_callbacks) |callback| if (callback.oid == oid) return callback.name;
    for (@import("operator_catalog.sig").functions) |op| if (op.function_oid == oid) return op.function_name;
    for (io_function_names) |entry| if (entry.oid == oid) return entry.name;
    return null;
}

/// The built-in type a one-argument receive function (`int4recv(internal)`)
/// reads; null for any other function (arrays and types with a modifier
/// take the type and the modifier too).
pub fn receiveFunction(name: []const u8) ?TypeIo {
    for (io_function_names) |entry| {
        if (!types.same(entry.name, name)) continue;
        for (builtin_type_io) |io| if (io.receive == entry.oid and io.modin == 0 and entry.oid != array_io.receive and entry.oid != record_io.receive) return io;
        return null;
    }
    return null;
}

/// The names of the built-in types' I/O and support functions pg_type
/// names (typreceive ... typsubscript; PostgreSQL 18.7's pg_proc.dat).
const io_function_names = [_]struct { oid: u32, name: []const u8 }{
    .{ .oid = 31, .name = "byteaout" },
    .{ .oid = 33, .name = "charout" },
    .{ .oid = 35, .name = "nameout" },
    .{ .oid = 39, .name = "int2out" },
    .{ .oid = 41, .name = "int2vectorout" },
    .{ .oid = 43, .name = "int4out" },
    .{ .oid = 45, .name = "regprocout" },
    .{ .oid = 47, .name = "textout" },
    .{ .oid = 49, .name = "tidout" },
    .{ .oid = 51, .name = "xidout" },
    .{ .oid = 53, .name = "cidout" },
    .{ .oid = 55, .name = "oidvectorout" },
    .{ .oid = 87, .name = "pg_ddl_command_out" },
    .{ .oid = 88, .name = "pg_ddl_command_recv" },
    .{ .oid = 90, .name = "pg_ddl_command_send" },
    .{ .oid = 110, .name = "unknownout" },
    .{ .oid = 118, .name = "point_out" },
    .{ .oid = 120, .name = "lseg_out" },
    .{ .oid = 122, .name = "path_out" },
    .{ .oid = 124, .name = "box_out" },
    .{ .oid = 196, .name = "pg_node_tree_out" },
    .{ .oid = 197, .name = "pg_node_tree_recv" },
    .{ .oid = 198, .name = "pg_node_tree_send" },
    .{ .oid = 201, .name = "float4out" },
    .{ .oid = 215, .name = "float8out" },
    .{ .oid = 268, .name = "table_am_handler_out" },
    .{ .oid = 322, .name = "json_out" },
    .{ .oid = 323, .name = "json_recv" },
    .{ .oid = 324, .name = "json_send" },
    .{ .oid = 327, .name = "index_am_handler_out" },
    .{ .oid = 348, .name = "poly_out" },
    .{ .oid = 437, .name = "macaddr_out" },
    .{ .oid = 461, .name = "int8out" },
    .{ .oid = 751, .name = "array_out" },
    .{ .oid = 887, .name = "cash_out" },
    .{ .oid = 911, .name = "inet_out" },
    .{ .oid = 1032, .name = "aclitemout" },
    .{ .oid = 1045, .name = "bpcharout" },
    .{ .oid = 1047, .name = "varcharout" },
    .{ .oid = 1085, .name = "date_out" },
    .{ .oid = 1144, .name = "time_out" },
    .{ .oid = 1151, .name = "timestamptz_out" },
    .{ .oid = 1161, .name = "interval_out" },
    .{ .oid = 1243, .name = "boolout" },
    .{ .oid = 1313, .name = "timestamp_out" },
    .{ .oid = 1351, .name = "timetz_out" },
    .{ .oid = 1427, .name = "cidr_out" },
    .{ .oid = 1451, .name = "circle_out" },
    .{ .oid = 1491, .name = "line_out" },
    .{ .oid = 1565, .name = "bit_out" },
    .{ .oid = 1580, .name = "varbit_out" },
    .{ .oid = 1702, .name = "numeric_out" },
    .{ .oid = 1799, .name = "oidout" },
    .{ .oid = 2213, .name = "regprocedureout" },
    .{ .oid = 2215, .name = "regoperout" },
    .{ .oid = 2217, .name = "regoperatorout" },
    .{ .oid = 2219, .name = "regclassout" },
    .{ .oid = 2221, .name = "regtypeout" },
    .{ .oid = 2291, .name = "record_out" },
    .{ .oid = 2293, .name = "cstring_out" },
    .{ .oid = 2295, .name = "any_out" },
    .{ .oid = 2297, .name = "anyarray_out" },
    .{ .oid = 2299, .name = "void_out" },
    .{ .oid = 2301, .name = "trigger_out" },
    .{ .oid = 2303, .name = "language_handler_out" },
    .{ .oid = 2305, .name = "internal_out" },
    .{ .oid = 2313, .name = "anyelement_out" },
    .{ .oid = 2400, .name = "array_recv" },
    .{ .oid = 2401, .name = "array_send" },
    .{ .oid = 2402, .name = "record_recv" },
    .{ .oid = 2403, .name = "record_send" },
    .{ .oid = 2404, .name = "int2recv" },
    .{ .oid = 2405, .name = "int2send" },
    .{ .oid = 2406, .name = "int4recv" },
    .{ .oid = 2407, .name = "int4send" },
    .{ .oid = 2408, .name = "int8recv" },
    .{ .oid = 2409, .name = "int8send" },
    .{ .oid = 2410, .name = "int2vectorrecv" },
    .{ .oid = 2411, .name = "int2vectorsend" },
    .{ .oid = 2412, .name = "bytearecv" },
    .{ .oid = 2413, .name = "byteasend" },
    .{ .oid = 2414, .name = "textrecv" },
    .{ .oid = 2415, .name = "textsend" },
    .{ .oid = 2416, .name = "unknownrecv" },
    .{ .oid = 2417, .name = "unknownsend" },
    .{ .oid = 2418, .name = "oidrecv" },
    .{ .oid = 2419, .name = "oidsend" },
    .{ .oid = 2420, .name = "oidvectorrecv" },
    .{ .oid = 2421, .name = "oidvectorsend" },
    .{ .oid = 2422, .name = "namerecv" },
    .{ .oid = 2423, .name = "namesend" },
    .{ .oid = 2424, .name = "float4recv" },
    .{ .oid = 2425, .name = "float4send" },
    .{ .oid = 2426, .name = "float8recv" },
    .{ .oid = 2427, .name = "float8send" },
    .{ .oid = 2428, .name = "point_recv" },
    .{ .oid = 2429, .name = "point_send" },
    .{ .oid = 2430, .name = "bpcharrecv" },
    .{ .oid = 2431, .name = "bpcharsend" },
    .{ .oid = 2432, .name = "varcharrecv" },
    .{ .oid = 2433, .name = "varcharsend" },
    .{ .oid = 2434, .name = "charrecv" },
    .{ .oid = 2435, .name = "charsend" },
    .{ .oid = 2436, .name = "boolrecv" },
    .{ .oid = 2437, .name = "boolsend" },
    .{ .oid = 2438, .name = "tidrecv" },
    .{ .oid = 2439, .name = "tidsend" },
    .{ .oid = 2440, .name = "xidrecv" },
    .{ .oid = 2441, .name = "xidsend" },
    .{ .oid = 2442, .name = "cidrecv" },
    .{ .oid = 2443, .name = "cidsend" },
    .{ .oid = 2444, .name = "regprocrecv" },
    .{ .oid = 2445, .name = "regprocsend" },
    .{ .oid = 2446, .name = "regprocedurerecv" },
    .{ .oid = 2447, .name = "regproceduresend" },
    .{ .oid = 2448, .name = "regoperrecv" },
    .{ .oid = 2449, .name = "regopersend" },
    .{ .oid = 2450, .name = "regoperatorrecv" },
    .{ .oid = 2451, .name = "regoperatorsend" },
    .{ .oid = 2452, .name = "regclassrecv" },
    .{ .oid = 2453, .name = "regclasssend" },
    .{ .oid = 2454, .name = "regtyperecv" },
    .{ .oid = 2455, .name = "regtypesend" },
    .{ .oid = 2456, .name = "bit_recv" },
    .{ .oid = 2457, .name = "bit_send" },
    .{ .oid = 2458, .name = "varbit_recv" },
    .{ .oid = 2459, .name = "varbit_send" },
    .{ .oid = 2460, .name = "numeric_recv" },
    .{ .oid = 2461, .name = "numeric_send" },
    .{ .oid = 2468, .name = "date_recv" },
    .{ .oid = 2469, .name = "date_send" },
    .{ .oid = 2470, .name = "time_recv" },
    .{ .oid = 2471, .name = "time_send" },
    .{ .oid = 2472, .name = "timetz_recv" },
    .{ .oid = 2473, .name = "timetz_send" },
    .{ .oid = 2474, .name = "timestamp_recv" },
    .{ .oid = 2475, .name = "timestamp_send" },
    .{ .oid = 2476, .name = "timestamptz_recv" },
    .{ .oid = 2477, .name = "timestamptz_send" },
    .{ .oid = 2478, .name = "interval_recv" },
    .{ .oid = 2479, .name = "interval_send" },
    .{ .oid = 2480, .name = "lseg_recv" },
    .{ .oid = 2481, .name = "lseg_send" },
    .{ .oid = 2482, .name = "path_recv" },
    .{ .oid = 2483, .name = "path_send" },
    .{ .oid = 2484, .name = "box_recv" },
    .{ .oid = 2485, .name = "box_send" },
    .{ .oid = 2486, .name = "poly_recv" },
    .{ .oid = 2487, .name = "poly_send" },
    .{ .oid = 2488, .name = "line_recv" },
    .{ .oid = 2489, .name = "line_send" },
    .{ .oid = 2490, .name = "circle_recv" },
    .{ .oid = 2491, .name = "circle_send" },
    .{ .oid = 2492, .name = "cash_recv" },
    .{ .oid = 2493, .name = "cash_send" },
    .{ .oid = 2494, .name = "macaddr_recv" },
    .{ .oid = 2495, .name = "macaddr_send" },
    .{ .oid = 2496, .name = "inet_recv" },
    .{ .oid = 2497, .name = "inet_send" },
    .{ .oid = 2498, .name = "cidr_recv" },
    .{ .oid = 2499, .name = "cidr_send" },
    .{ .oid = 2500, .name = "cstring_recv" },
    .{ .oid = 2501, .name = "cstring_send" },
    .{ .oid = 2502, .name = "anyarray_recv" },
    .{ .oid = 2503, .name = "anyarray_send" },
    .{ .oid = 2598, .name = "domain_recv" },
    .{ .oid = 2778, .name = "anynonarray_out" },
    .{ .oid = 2894, .name = "xml_out" },
    .{ .oid = 2898, .name = "xml_recv" },
    .{ .oid = 2899, .name = "xml_send" },
    .{ .oid = 2902, .name = "varbittypmodin" },
    .{ .oid = 2903, .name = "intervaltypmodin" },
    .{ .oid = 2904, .name = "intervaltypmodout" },
    .{ .oid = 2905, .name = "timestamptypmodin" },
    .{ .oid = 2906, .name = "timestamptypmodout" },
    .{ .oid = 2907, .name = "timestamptztypmodin" },
    .{ .oid = 2908, .name = "timestamptztypmodout" },
    .{ .oid = 2909, .name = "timetypmodin" },
    .{ .oid = 2910, .name = "timetypmodout" },
    .{ .oid = 2911, .name = "timetztypmodin" },
    .{ .oid = 2912, .name = "timetztypmodout" },
    .{ .oid = 2913, .name = "bpchartypmodin" },
    .{ .oid = 2914, .name = "bpchartypmodout" },
    .{ .oid = 2915, .name = "varchartypmodin" },
    .{ .oid = 2916, .name = "varchartypmodout" },
    .{ .oid = 2917, .name = "numerictypmodin" },
    .{ .oid = 2918, .name = "numerictypmodout" },
    .{ .oid = 2919, .name = "bittypmodin" },
    .{ .oid = 2920, .name = "bittypmodout" },
    .{ .oid = 2921, .name = "varbittypmodout" },
    .{ .oid = 2940, .name = "txid_snapshot_out" },
    .{ .oid = 2941, .name = "txid_snapshot_recv" },
    .{ .oid = 2942, .name = "txid_snapshot_send" },
    .{ .oid = 2953, .name = "uuid_out" },
    .{ .oid = 2961, .name = "uuid_recv" },
    .{ .oid = 2962, .name = "uuid_send" },
    .{ .oid = 3117, .name = "fdw_handler_out" },
    .{ .oid = 3120, .name = "void_recv" },
    .{ .oid = 3121, .name = "void_send" },
    .{ .oid = 3230, .name = "pg_lsn_out" },
    .{ .oid = 3238, .name = "pg_lsn_recv" },
    .{ .oid = 3239, .name = "pg_lsn_send" },
    .{ .oid = 3312, .name = "tsm_handler_out" },
    .{ .oid = 3356, .name = "pg_ndistinct_out" },
    .{ .oid = 3357, .name = "pg_ndistinct_recv" },
    .{ .oid = 3358, .name = "pg_ndistinct_send" },
    .{ .oid = 3405, .name = "pg_dependencies_out" },
    .{ .oid = 3406, .name = "pg_dependencies_recv" },
    .{ .oid = 3407, .name = "pg_dependencies_send" },
    .{ .oid = 3446, .name = "macaddr8_recv" },
    .{ .oid = 3447, .name = "macaddr8_send" },
    .{ .oid = 3505, .name = "anyenum_out" },
    .{ .oid = 3507, .name = "enum_out" },
    .{ .oid = 3532, .name = "enum_recv" },
    .{ .oid = 3533, .name = "enum_send" },
    .{ .oid = 3595, .name = "event_trigger_out" },
    .{ .oid = 3611, .name = "tsvectorout" },
    .{ .oid = 3613, .name = "tsqueryout" },
    .{ .oid = 3638, .name = "tsvectorsend" },
    .{ .oid = 3639, .name = "tsvectorrecv" },
    .{ .oid = 3640, .name = "tsquerysend" },
    .{ .oid = 3641, .name = "tsqueryrecv" },
    .{ .oid = 3647, .name = "gtsvectorout" },
    .{ .oid = 3688, .name = "ts_typanalyze" },
    .{ .oid = 3737, .name = "regconfigout" },
    .{ .oid = 3738, .name = "regconfigrecv" },
    .{ .oid = 3739, .name = "regconfigsend" },
    .{ .oid = 3772, .name = "regdictionaryout" },
    .{ .oid = 3773, .name = "regdictionaryrecv" },
    .{ .oid = 3774, .name = "regdictionarysend" },
    .{ .oid = 3803, .name = "jsonb_send" },
    .{ .oid = 3804, .name = "jsonb_out" },
    .{ .oid = 3805, .name = "jsonb_recv" },
    .{ .oid = 3816, .name = "array_typanalyze" },
    .{ .oid = 3833, .name = "anyrange_out" },
    .{ .oid = 3835, .name = "range_out" },
    .{ .oid = 3836, .name = "range_recv" },
    .{ .oid = 3837, .name = "range_send" },
    .{ .oid = 3916, .name = "range_typanalyze" },
    .{ .oid = 4002, .name = "jsonpath_recv" },
    .{ .oid = 4003, .name = "jsonpath_out" },
    .{ .oid = 4004, .name = "jsonpath_send" },
    .{ .oid = 4085, .name = "regnamespaceout" },
    .{ .oid = 4087, .name = "regnamespacerecv" },
    .{ .oid = 4088, .name = "regnamespacesend" },
    .{ .oid = 4092, .name = "regroleout" },
    .{ .oid = 4094, .name = "regrolerecv" },
    .{ .oid = 4095, .name = "regrolesend" },
    .{ .oid = 4111, .name = "macaddr8_out" },
    .{ .oid = 4194, .name = "regcollationout" },
    .{ .oid = 4196, .name = "regcollationrecv" },
    .{ .oid = 4197, .name = "regcollationsend" },
    .{ .oid = 4227, .name = "anycompatiblemultirange_out" },
    .{ .oid = 4230, .name = "anymultirange_out" },
    .{ .oid = 4232, .name = "multirange_out" },
    .{ .oid = 4233, .name = "multirange_recv" },
    .{ .oid = 4234, .name = "multirange_send" },
    .{ .oid = 4242, .name = "multirange_typanalyze" },
    .{ .oid = 4597, .name = "brin_bloom_summary_out" },
    .{ .oid = 4598, .name = "brin_bloom_summary_recv" },
    .{ .oid = 4599, .name = "brin_bloom_summary_send" },
    .{ .oid = 4639, .name = "brin_minmax_multi_summary_out" },
    .{ .oid = 4640, .name = "brin_minmax_multi_summary_recv" },
    .{ .oid = 4641, .name = "brin_minmax_multi_summary_send" },
    .{ .oid = 5019, .name = "pg_mcv_list_out" },
    .{ .oid = 5020, .name = "pg_mcv_list_recv" },
    .{ .oid = 5021, .name = "pg_mcv_list_send" },
    .{ .oid = 5056, .name = "pg_snapshot_out" },
    .{ .oid = 5057, .name = "pg_snapshot_recv" },
    .{ .oid = 5058, .name = "pg_snapshot_send" },
    .{ .oid = 5081, .name = "xid8out" },
    .{ .oid = 5082, .name = "xid8recv" },
    .{ .oid = 5083, .name = "xid8send" },
    .{ .oid = 5087, .name = "anycompatible_out" },
    .{ .oid = 5089, .name = "anycompatiblearray_out" },
    .{ .oid = 5090, .name = "anycompatiblearray_recv" },
    .{ .oid = 5091, .name = "anycompatiblearray_send" },
    .{ .oid = 5093, .name = "anycompatiblenonarray_out" },
    .{ .oid = 5095, .name = "anycompatiblerange_out" },
    .{ .oid = 6098, .name = "jsonb_subscript_handler" },
    .{ .oid = 6179, .name = "array_subscript_handler" },
    .{ .oid = 6180, .name = "raw_array_subscript_handler" },
};

const BuiltinCallback = struct {
    oid: u32,
    name: []const u8,
    args: []const u32,
    result: u32,
    volatility: u8 = 'i',
    strict: bool = true,
    language: u32 = @import("operator_catalog.sig").internal_language_oid,
    source: ?[]const u8 = null,
    owner_execute_only: bool = false,
    /// OUT parameter types after `args` (proallargtypes, proargmodes 'o').
    outs: []const u32 = &.{},
    /// proargnames: the IN then the OUT parameters' names (empty: none).
    names: []const []const u8 = &.{},
    /// The last argument is VARIADIC (round 2: ordered_set_transition_multi).
    variadic: bool = false,
    /// pg_proc.prokind ('a': an aggregate, prosrc aggregate_dummy).
    kind: u8 = 'f',
    /// pg_proc.proretset (RETURNS SETOF).
    retset: bool = false,
    namespace: u32 = catalog_namespace,
    /// pg_get_functiondef of a function PostgreSQL writes in SQL.
    definition: ?[]const u8 = null,
};

/// Catalog identities of the tokenizer used by the simple configuration.
/// Parser.init and Parser.next own startup and tokenization. End releases
/// caller-owned state and tokenKind supplies the lexical descriptors.
pub const text_parser = struct {
    pub const oid: u32 = 3722;
    pub const name = "default";
    pub const start: BuiltinCallback = .{ .oid = 3717, .name = "prsd_start", .args = &.{ internal_type_oid, 23 }, .result = internal_type_oid };
    pub const next: BuiltinCallback = .{ .oid = 3718, .name = "prsd_nexttoken", .args = &.{ internal_type_oid, internal_type_oid, internal_type_oid }, .result = internal_type_oid };
    pub const end: BuiltinCallback = .{ .oid = 3719, .name = "prsd_end", .args = &.{internal_type_oid}, .result = 2278 };
    pub const lex_type: BuiltinCallback = .{ .oid = 3721, .name = "prsd_lextype", .args = &.{internal_type_oid}, .result = internal_type_oid };
};

/// The built-in dictionary uses stateless default initialization and
/// the ASCII folding in text_search.sig. Its options are fixed.
pub const simple_template = struct {
    pub const oid: u32 = 3727;
    pub const name = "simple";
    pub const init: BuiltinCallback = .{ .oid = 3725, .name = "dsimple_init", .args = &.{internal_type_oid}, .result = internal_type_oid };
    pub const lexize: BuiltinCallback = .{ .oid = 3726, .name = "dsimple_lexize",
        .args = &.{ internal_type_oid, internal_type_oid, internal_type_oid, internal_type_oid }, .result = internal_type_oid };
};

pub const simple_dictionary = struct {
    pub const oid: u32 = 3765;
    pub const name = "simple";
    pub const template_oid = simple_template.oid;
};

pub const simple_configuration = struct {
    pub const oid: u32 = 3748;
    pub const name = "simple";
    pub const parser_oid = text_parser.oid;
};

fn canonicalCallback(comptime ty: types.DataType, oid: u32) BuiltinCallback {
    const range_oid = comptime types.typeOid(ty);
    return .{ .oid = oid, .name = @tagName(ty) ++ "_canonical", .args = &.{range_oid}, .result = range_oid };
}

const int4range_canonical = canonicalCallback(.int4range, 3914);
const int8range_canonical = canonicalCallback(.int8range, 3928);
const daterange_canonical = canonicalCallback(.daterange, 3915);

pub const overlap_routines = [_]struct { oid: u32, args: [4]types.Type, internal: ?[]const u8 = null, volatility: u8 = 'i' }{
    .{ .oid = 1271, .args = @splat(.timetz), .internal = "overlaps_timetz" },
    .{ .oid = 1304, .args = @splat(.timestamptz), .internal = "overlaps_timestamp" },
    .{ .oid = 1305, .args = .{ .timestamptz, .interval, .timestamptz, .interval }, .volatility = 's' },
    .{ .oid = 1306, .args = .{ .timestamptz, .timestamptz, .timestamptz, .interval }, .volatility = 's' },
    .{ .oid = 1307, .args = .{ .timestamptz, .interval, .timestamptz, .timestamptz }, .volatility = 's' },
    .{ .oid = 1308, .args = @splat(.time), .internal = "overlaps_time" },
    .{ .oid = 1309, .args = .{ .time, .interval, .time, .interval } },
    .{ .oid = 1310, .args = .{ .time, .time, .time, .interval } },
    .{ .oid = 1311, .args = .{ .time, .interval, .time, .time } },
    .{ .oid = 2041, .args = @splat(.timestamp), .internal = "overlaps_timestamp" },
    .{ .oid = 2042, .args = .{ .timestamp, .interval, .timestamp, .interval } },
    .{ .oid = 2043, .args = .{ .timestamp, .timestamp, .timestamp, .interval } },
    .{ .oid = 2044, .args = .{ .timestamp, .interval, .timestamp, .timestamp } },
};

const overlap_argument_oids = blk: {
    var oids: [overlap_routines.len][4]u32 = undefined;
    for (overlap_routines, &oids) |routine, *arguments| {
        for (routine.args, arguments) |parameter, *oid| oid.* = types.typeOid(types.dataTypeOf(parameter));
    }
    break :blk oids;
};

const overlap_callbacks = blk: {
    var rows: [overlap_routines.len]BuiltinCallback = undefined;
    for (overlap_routines, &overlap_argument_oids, &rows) |routine, *arguments, *callback| {
        const internal_language = @import("operator_catalog.sig").internal_language_oid;
        callback.* = .{ .oid = routine.oid, .name = "overlaps", .args = arguments, .result = 16,
            .volatility = routine.volatility, .strict = false,
            .language = if (routine.internal == null) 14 else internal_language,
            .source = routine.internal orelse "" };
    }
    break :blk rows;
};

/// pg_type I/O columns of PostgreSQL 18.7's built-in types (U-06, wave 7
/// wire lane; Npgsql reads typreceive), sorted by type OID: receive,
/// send, output, typmodin, typmodout, analyze and subscript function OIDs.
pub const TypeIo = struct { oid: u32, receive: u32, send: u32, output: u32, modin: u32 = 0, modout: u32 = 0, analyze: u32 = 0, subscript: u32 = 0, alignment: u8, byval: bool = false, preferred: bool = false };
pub const builtin_type_io = [_]TypeIo{
    .{ .oid = 16, .receive = 2436, .send = 2437, .output = 1243, .alignment = 'c', .byval = true, .preferred = true }, // bool
    .{ .oid = 17, .receive = 2412, .send = 2413, .output = 31, .alignment = 'i' }, // bytea
    .{ .oid = 18, .receive = 2434, .send = 2435, .output = 33, .alignment = 'c', .byval = true }, // char
    .{ .oid = 19, .receive = 2422, .send = 2423, .output = 35, .subscript = 6180, .alignment = 'c' }, // name
    .{ .oid = 20, .receive = 2408, .send = 2409, .output = 461, .alignment = 'd', .byval = true }, // int8
    .{ .oid = 21, .receive = 2404, .send = 2405, .output = 39, .alignment = 's', .byval = true }, // int2
    .{ .oid = 22, .receive = 2410, .send = 2411, .output = 41, .subscript = 6179, .alignment = 'i' }, // int2vector
    .{ .oid = 23, .receive = 2406, .send = 2407, .output = 43, .alignment = 'i', .byval = true }, // int4
    .{ .oid = 24, .receive = 2444, .send = 2445, .output = 45, .alignment = 'i', .byval = true }, // regproc
    .{ .oid = 25, .receive = 2414, .send = 2415, .output = 47, .alignment = 'i', .preferred = true }, // text
    .{ .oid = 26, .receive = 2418, .send = 2419, .output = 1799, .alignment = 'i', .byval = true, .preferred = true }, // oid
    .{ .oid = 27, .receive = 2438, .send = 2439, .output = 49, .alignment = 's' }, // tid
    .{ .oid = 28, .receive = 2440, .send = 2441, .output = 51, .alignment = 'i', .byval = true }, // xid
    .{ .oid = 29, .receive = 2442, .send = 2443, .output = 53, .alignment = 'i', .byval = true }, // cid
    .{ .oid = 30, .receive = 2420, .send = 2421, .output = 55, .subscript = 6179, .alignment = 'i' }, // oidvector
    .{ .oid = 32, .receive = 88, .send = 90, .output = 87, .alignment = 'd', .byval = true }, // pg_ddl_command
    .{ .oid = 114, .receive = 323, .send = 324, .output = 322, .alignment = 'i' }, // json
    .{ .oid = 142, .receive = 2898, .send = 2899, .output = 2894, .alignment = 'i' }, // xml
    .{ .oid = 143, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _xml
    .{ .oid = 194, .receive = 197, .send = 198, .output = 196, .alignment = 'i' }, // pg_node_tree
    .{ .oid = 199, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _json
    .{ .oid = 210, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_type
    .{ .oid = 269, .receive = 0, .send = 0, .output = 268, .alignment = 'i', .byval = true }, // table_am_handler
    .{ .oid = 270, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_attribute
    .{ .oid = 271, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _xid8
    .{ .oid = 272, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_proc
    .{ .oid = 273, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_class
    .{ .oid = 325, .receive = 0, .send = 0, .output = 327, .alignment = 'i', .byval = true }, // index_am_handler
    .{ .oid = 600, .receive = 2428, .send = 2429, .output = 118, .subscript = 6180, .alignment = 'd' }, // point
    .{ .oid = 601, .receive = 2480, .send = 2481, .output = 120, .subscript = 6180, .alignment = 'd' }, // lseg
    .{ .oid = 602, .receive = 2482, .send = 2483, .output = 122, .alignment = 'd' }, // path
    .{ .oid = 603, .receive = 2484, .send = 2485, .output = 124, .subscript = 6180, .alignment = 'd' }, // box
    .{ .oid = 604, .receive = 2486, .send = 2487, .output = 348, .alignment = 'd' }, // polygon
    .{ .oid = 628, .receive = 2488, .send = 2489, .output = 1491, .subscript = 6180, .alignment = 'd' }, // line
    .{ .oid = 629, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _line
    .{ .oid = 650, .receive = 2498, .send = 2499, .output = 1427, .alignment = 'i' }, // cidr
    .{ .oid = 651, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _cidr
    .{ .oid = 700, .receive = 2424, .send = 2425, .output = 201, .alignment = 'i', .byval = true }, // float4
    .{ .oid = 701, .receive = 2426, .send = 2427, .output = 215, .alignment = 'd', .byval = true, .preferred = true }, // float8
    .{ .oid = 705, .receive = 2416, .send = 2417, .output = 110, .alignment = 'c' }, // unknown
    .{ .oid = 718, .receive = 2490, .send = 2491, .output = 1451, .alignment = 'd' }, // circle
    .{ .oid = 719, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _circle
    .{ .oid = 774, .receive = 3446, .send = 3447, .output = 4111, .alignment = 'i' }, // macaddr8
    .{ .oid = 775, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _macaddr8
    .{ .oid = 790, .receive = 2492, .send = 2493, .output = 887, .alignment = 'd', .byval = true }, // money
    .{ .oid = 791, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _money
    .{ .oid = 829, .receive = 2494, .send = 2495, .output = 437, .alignment = 'i' }, // macaddr
    .{ .oid = 869, .receive = 2496, .send = 2497, .output = 911, .alignment = 'i', .preferred = true }, // inet
    .{ .oid = 1000, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _bool
    .{ .oid = 1001, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _bytea
    .{ .oid = 1002, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _char
    .{ .oid = 1003, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _name
    .{ .oid = 1005, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _int2
    .{ .oid = 1006, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _int2vector
    .{ .oid = 1007, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _int4
    .{ .oid = 1008, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _regproc
    .{ .oid = 1009, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _text
    .{ .oid = 1010, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _tid
    .{ .oid = 1011, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _xid
    .{ .oid = 1012, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _cid
    .{ .oid = 1013, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _oidvector
    .{ .oid = 1014, .receive = 2400, .send = 2401, .output = 751, .modin = 2913, .modout = 2914, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _bpchar
    .{ .oid = 1015, .receive = 2400, .send = 2401, .output = 751, .modin = 2915, .modout = 2916, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _varchar
    .{ .oid = 1016, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _int8
    .{ .oid = 1017, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _point
    .{ .oid = 1018, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _lseg
    .{ .oid = 1019, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _path
    .{ .oid = 1020, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _box
    .{ .oid = 1021, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _float4
    .{ .oid = 1022, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _float8
    .{ .oid = 1027, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _polygon
    .{ .oid = 1028, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _oid
    .{ .oid = 1033, .receive = 0, .send = 0, .output = 1032, .alignment = 'd' }, // aclitem
    .{ .oid = 1034, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _aclitem
    .{ .oid = 1040, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _macaddr
    .{ .oid = 1041, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _inet
    .{ .oid = 1042, .receive = 2430, .send = 2431, .output = 1045, .modin = 2913, .modout = 2914, .alignment = 'i' }, // bpchar
    .{ .oid = 1043, .receive = 2432, .send = 2433, .output = 1047, .modin = 2915, .modout = 2916, .alignment = 'i' }, // varchar
    .{ .oid = 1082, .receive = 2468, .send = 2469, .output = 1085, .alignment = 'i', .byval = true }, // date
    .{ .oid = 1083, .receive = 2470, .send = 2471, .output = 1144, .modin = 2909, .modout = 2910, .alignment = 'd', .byval = true }, // time
    .{ .oid = 1114, .receive = 2474, .send = 2475, .output = 1313, .modin = 2905, .modout = 2906, .alignment = 'd', .byval = true }, // timestamp
    .{ .oid = 1115, .receive = 2400, .send = 2401, .output = 751, .modin = 2905, .modout = 2906, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _timestamp
    .{ .oid = 1182, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _date
    .{ .oid = 1183, .receive = 2400, .send = 2401, .output = 751, .modin = 2909, .modout = 2910, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _time
    .{ .oid = 1184, .receive = 2476, .send = 2477, .output = 1151, .modin = 2907, .modout = 2908, .alignment = 'd', .byval = true, .preferred = true }, // timestamptz
    .{ .oid = 1185, .receive = 2400, .send = 2401, .output = 751, .modin = 2907, .modout = 2908, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _timestamptz
    .{ .oid = 1186, .receive = 2478, .send = 2479, .output = 1161, .modin = 2903, .modout = 2904, .alignment = 'd', .preferred = true }, // interval
    .{ .oid = 1187, .receive = 2400, .send = 2401, .output = 751, .modin = 2903, .modout = 2904, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _interval
    .{ .oid = 1231, .receive = 2400, .send = 2401, .output = 751, .modin = 2917, .modout = 2918, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _numeric
    .{ .oid = 1263, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _cstring
    .{ .oid = 1266, .receive = 2472, .send = 2473, .output = 1351, .modin = 2911, .modout = 2912, .alignment = 'd' }, // timetz
    .{ .oid = 1270, .receive = 2400, .send = 2401, .output = 751, .modin = 2911, .modout = 2912, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _timetz
    .{ .oid = 1560, .receive = 2456, .send = 2457, .output = 1565, .modin = 2919, .modout = 2920, .alignment = 'i' }, // bit
    .{ .oid = 1561, .receive = 2400, .send = 2401, .output = 751, .modin = 2919, .modout = 2920, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _bit
    .{ .oid = 1562, .receive = 2458, .send = 2459, .output = 1580, .modin = 2902, .modout = 2921, .alignment = 'i', .preferred = true }, // varbit
    .{ .oid = 1563, .receive = 2400, .send = 2401, .output = 751, .modin = 2902, .modout = 2921, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _varbit
    .{ .oid = 1700, .receive = 2460, .send = 2461, .output = 1702, .modin = 2917, .modout = 2918, .alignment = 'i' }, // numeric
    .{ .oid = 1790, .receive = 2414, .send = 2415, .output = 47, .alignment = 'i' }, // refcursor
    .{ .oid = 2201, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _refcursor
    .{ .oid = 2202, .receive = 2446, .send = 2447, .output = 2213, .alignment = 'i', .byval = true }, // regprocedure
    .{ .oid = 2203, .receive = 2448, .send = 2449, .output = 2215, .alignment = 'i', .byval = true }, // regoper
    .{ .oid = 2204, .receive = 2450, .send = 2451, .output = 2217, .alignment = 'i', .byval = true }, // regoperator
    .{ .oid = 2205, .receive = 2452, .send = 2453, .output = 2219, .alignment = 'i', .byval = true }, // regclass
    .{ .oid = 2206, .receive = 2454, .send = 2455, .output = 2221, .alignment = 'i', .byval = true }, // regtype
    .{ .oid = 2207, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _regprocedure
    .{ .oid = 2208, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _regoper
    .{ .oid = 2209, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _regoperator
    .{ .oid = 2210, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _regclass
    .{ .oid = 2211, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _regtype
    .{ .oid = 2249, .receive = 2402, .send = 2403, .output = 2291, .alignment = 'd' }, // record
    .{ .oid = 2275, .receive = 2500, .send = 2501, .output = 2293, .alignment = 'c' }, // cstring
    .{ .oid = 2276, .receive = 0, .send = 0, .output = 2295, .alignment = 'i', .byval = true }, // any
    .{ .oid = 2277, .receive = 2502, .send = 2503, .output = 2297, .alignment = 'd' }, // anyarray
    .{ .oid = 2278, .receive = 3120, .send = 3121, .output = 2299, .alignment = 'i', .byval = true }, // void
    .{ .oid = 2279, .receive = 0, .send = 0, .output = 2301, .alignment = 'i', .byval = true }, // trigger
    .{ .oid = 2280, .receive = 0, .send = 0, .output = 2303, .alignment = 'i', .byval = true }, // language_handler
    .{ .oid = 2281, .receive = 0, .send = 0, .output = 2305, .alignment = 'd', .byval = true }, // internal
    .{ .oid = 2283, .receive = 0, .send = 0, .output = 2313, .alignment = 'i', .byval = true }, // anyelement
    .{ .oid = 2287, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _record
    .{ .oid = 2776, .receive = 0, .send = 0, .output = 2778, .alignment = 'i', .byval = true }, // anynonarray
    .{ .oid = 2949, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _txid_snapshot
    .{ .oid = 2950, .receive = 2961, .send = 2962, .output = 2953, .alignment = 'c' }, // uuid
    .{ .oid = 2951, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _uuid
    .{ .oid = 2970, .receive = 2941, .send = 2942, .output = 2940, .alignment = 'd' }, // txid_snapshot
    .{ .oid = 3115, .receive = 0, .send = 0, .output = 3117, .alignment = 'i', .byval = true }, // fdw_handler
    .{ .oid = 3220, .receive = 3238, .send = 3239, .output = 3230, .alignment = 'd', .byval = true }, // pg_lsn
    .{ .oid = 3221, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_lsn
    .{ .oid = 3310, .receive = 0, .send = 0, .output = 3312, .alignment = 'i', .byval = true }, // tsm_handler
    .{ .oid = 3361, .receive = 3357, .send = 3358, .output = 3356, .alignment = 'i' }, // pg_ndistinct
    .{ .oid = 3402, .receive = 3406, .send = 3407, .output = 3405, .alignment = 'i' }, // pg_dependencies
    .{ .oid = 3500, .receive = 0, .send = 0, .output = 3505, .alignment = 'i', .byval = true }, // anyenum
    .{ .oid = 3614, .receive = 3639, .send = 3638, .output = 3611, .analyze = 3688, .alignment = 'i' }, // tsvector
    .{ .oid = 3615, .receive = 3641, .send = 3640, .output = 3613, .alignment = 'i' }, // tsquery
    .{ .oid = 3642, .receive = 0, .send = 0, .output = 3647, .alignment = 'i' }, // gtsvector
    .{ .oid = 3643, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _tsvector
    .{ .oid = 3644, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _gtsvector
    .{ .oid = 3645, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _tsquery
    .{ .oid = 3734, .receive = 3738, .send = 3739, .output = 3737, .alignment = 'i', .byval = true }, // regconfig
    .{ .oid = 3735, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _regconfig
    .{ .oid = 3769, .receive = 3773, .send = 3774, .output = 3772, .alignment = 'i', .byval = true }, // regdictionary
    .{ .oid = 3770, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _regdictionary
    .{ .oid = 3802, .receive = 3805, .send = 3803, .output = 3804, .subscript = 6098, .alignment = 'i' }, // jsonb
    .{ .oid = 3807, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _jsonb
    .{ .oid = 3831, .receive = 0, .send = 0, .output = 3833, .alignment = 'd' }, // anyrange
    .{ .oid = 3838, .receive = 0, .send = 0, .output = 3595, .alignment = 'i', .byval = true }, // event_trigger
    .{ .oid = 3904, .receive = 3836, .send = 3837, .output = 3835, .analyze = 3916, .alignment = 'i' }, // int4range
    .{ .oid = 3905, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _int4range
    .{ .oid = 3906, .receive = 3836, .send = 3837, .output = 3835, .analyze = 3916, .alignment = 'i' }, // numrange
    .{ .oid = 3907, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _numrange
    .{ .oid = 3908, .receive = 3836, .send = 3837, .output = 3835, .analyze = 3916, .alignment = 'd' }, // tsrange
    .{ .oid = 3909, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _tsrange
    .{ .oid = 3910, .receive = 3836, .send = 3837, .output = 3835, .analyze = 3916, .alignment = 'd' }, // tstzrange
    .{ .oid = 3911, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _tstzrange
    .{ .oid = 3912, .receive = 3836, .send = 3837, .output = 3835, .analyze = 3916, .alignment = 'i' }, // daterange
    .{ .oid = 3913, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _daterange
    .{ .oid = 3926, .receive = 3836, .send = 3837, .output = 3835, .analyze = 3916, .alignment = 'd' }, // int8range
    .{ .oid = 3927, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _int8range
    .{ .oid = 4072, .receive = 4002, .send = 4004, .output = 4003, .alignment = 'i' }, // jsonpath
    .{ .oid = 4073, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _jsonpath
    .{ .oid = 4089, .receive = 4087, .send = 4088, .output = 4085, .alignment = 'i', .byval = true }, // regnamespace
    .{ .oid = 4090, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _regnamespace
    .{ .oid = 4096, .receive = 4094, .send = 4095, .output = 4092, .alignment = 'i', .byval = true }, // regrole
    .{ .oid = 4097, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _regrole
    .{ .oid = 4191, .receive = 4196, .send = 4197, .output = 4194, .alignment = 'i', .byval = true }, // regcollation
    .{ .oid = 4192, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _regcollation
    .{ .oid = 4451, .receive = 4233, .send = 4234, .output = 4232, .analyze = 4242, .alignment = 'i' }, // int4multirange
    .{ .oid = 4532, .receive = 4233, .send = 4234, .output = 4232, .analyze = 4242, .alignment = 'i' }, // nummultirange
    .{ .oid = 4533, .receive = 4233, .send = 4234, .output = 4232, .analyze = 4242, .alignment = 'd' }, // tsmultirange
    .{ .oid = 4534, .receive = 4233, .send = 4234, .output = 4232, .analyze = 4242, .alignment = 'd' }, // tstzmultirange
    .{ .oid = 4535, .receive = 4233, .send = 4234, .output = 4232, .analyze = 4242, .alignment = 'i' }, // datemultirange
    .{ .oid = 4536, .receive = 4233, .send = 4234, .output = 4232, .analyze = 4242, .alignment = 'd' }, // int8multirange
    .{ .oid = 4537, .receive = 0, .send = 0, .output = 4230, .alignment = 'd' }, // anymultirange
    .{ .oid = 4538, .receive = 0, .send = 0, .output = 4227, .alignment = 'd' }, // anycompatiblemultirange
    .{ .oid = 4600, .receive = 4598, .send = 4599, .output = 4597, .alignment = 'i' }, // pg_brin_bloom_summary
    .{ .oid = 4601, .receive = 4640, .send = 4641, .output = 4639, .alignment = 'i' }, // pg_brin_minmax_multi_summary
    .{ .oid = 5017, .receive = 5020, .send = 5021, .output = 5019, .alignment = 'i' }, // pg_mcv_list
    .{ .oid = 5038, .receive = 5057, .send = 5058, .output = 5056, .alignment = 'd' }, // pg_snapshot
    .{ .oid = 5039, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_snapshot
    .{ .oid = 5069, .receive = 5082, .send = 5083, .output = 5081, .alignment = 'd', .byval = true }, // xid8
    .{ .oid = 5077, .receive = 0, .send = 0, .output = 5087, .alignment = 'i', .byval = true }, // anycompatible
    .{ .oid = 5078, .receive = 5090, .send = 5091, .output = 5089, .alignment = 'd' }, // anycompatiblearray
    .{ .oid = 5079, .receive = 0, .send = 0, .output = 5093, .alignment = 'i', .byval = true }, // anycompatiblenonarray
    .{ .oid = 5080, .receive = 0, .send = 0, .output = 5095, .alignment = 'd' }, // anycompatiblerange
    .{ .oid = 6150, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _int4multirange
    .{ .oid = 6151, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _nummultirange
    .{ .oid = 6152, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _tsmultirange
    .{ .oid = 6153, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _tstzmultirange
    .{ .oid = 6155, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' }, // _datemultirange
    .{ .oid = 6157, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _int8multirange
    .{ .oid = 10000, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_attrdef
    .{ .oid = 10002, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_constraint
    .{ .oid = 10004, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_inherits
    .{ .oid = 10006, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_index
    .{ .oid = 10008, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_operator
    .{ .oid = 10010, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_opfamily
    .{ .oid = 10012, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_opclass
    .{ .oid = 10014, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_am
    .{ .oid = 10016, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_amop
    .{ .oid = 10018, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_amproc
    .{ .oid = 10020, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_language
    .{ .oid = 10022, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_largeobject_metadata
    .{ .oid = 10024, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_largeobject
    .{ .oid = 10026, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_aggregate
    .{ .oid = 10028, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_statistic
    .{ .oid = 10030, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_statistic_ext
    .{ .oid = 10032, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_statistic_ext_data
    .{ .oid = 10034, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_rewrite
    .{ .oid = 10036, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_trigger
    .{ .oid = 10038, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_event_trigger
    .{ .oid = 10040, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_description
    .{ .oid = 10042, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_cast
    .{ .oid = 10044, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_enum
    .{ .oid = 10046, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_namespace
    .{ .oid = 10048, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_conversion
    .{ .oid = 10050, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_depend
    .{ .oid = 10052, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_database
    .{ .oid = 10053, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_db_role_setting
    .{ .oid = 10055, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_tablespace
    .{ .oid = 10057, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_authid
    .{ .oid = 10058, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_auth_members
    .{ .oid = 10059, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_shdepend
    .{ .oid = 10061, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_shdescription
    .{ .oid = 10063, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_ts_config
    .{ .oid = 10065, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_ts_config_map
    .{ .oid = 10067, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_ts_dict
    .{ .oid = 10069, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_ts_parser
    .{ .oid = 10071, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_ts_template
    .{ .oid = 10073, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_extension
    .{ .oid = 10075, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_foreign_data_wrapper
    .{ .oid = 10077, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_foreign_server
    .{ .oid = 10079, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_user_mapping
    .{ .oid = 10081, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_foreign_table
    .{ .oid = 10083, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_policy
    .{ .oid = 10085, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_replication_origin
    .{ .oid = 10087, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_default_acl
    .{ .oid = 10089, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_init_privs
    .{ .oid = 10091, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_seclabel
    .{ .oid = 10093, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_shseclabel
    .{ .oid = 10094, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_collation
    .{ .oid = 10096, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_parameter_acl
    .{ .oid = 10098, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_partitioned_table
    .{ .oid = 10100, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_range
    .{ .oid = 10102, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_transform
    .{ .oid = 10104, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_sequence
    .{ .oid = 10106, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_publication
    .{ .oid = 10108, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_publication_namespace
    .{ .oid = 10110, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_publication_rel
    .{ .oid = 10112, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_subscription
    .{ .oid = 10113, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_subscription_rel
    .{ .oid = 12001, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_roles
    .{ .oid = 12006, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_shadow
    .{ .oid = 12011, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_group
    .{ .oid = 12015, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_user
    .{ .oid = 12019, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_policies
    .{ .oid = 12024, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_rules
    .{ .oid = 12029, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_views
    .{ .oid = 12034, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_tables
    .{ .oid = 12039, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_matviews
    .{ .oid = 12044, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_indexes
    .{ .oid = 12049, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_sequences
    .{ .oid = 12054, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stats
    .{ .oid = 12059, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stats_ext
    .{ .oid = 12064, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stats_ext_exprs
    .{ .oid = 12069, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_publication_tables
    .{ .oid = 12074, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_locks
    .{ .oid = 12078, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_cursors
    .{ .oid = 12082, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_available_extensions
    .{ .oid = 12086, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_available_extension_versions
    .{ .oid = 12091, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_prepared_xacts
    .{ .oid = 12096, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_prepared_statements
    .{ .oid = 12100, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_seclabels
    .{ .oid = 12105, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_settings
    .{ .oid = 12111, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_file_settings
    .{ .oid = 12115, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_hba_file_rules
    .{ .oid = 12119, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_ident_file_mappings
    .{ .oid = 12123, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_timezone_abbrevs
    .{ .oid = 12127, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_timezone_names
    .{ .oid = 12131, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_config
    .{ .oid = 12135, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_shmem_allocations
    .{ .oid = 12139, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_shmem_allocations_numa
    .{ .oid = 12143, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_backend_memory_contexts
    .{ .oid = 12147, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_all_tables
    .{ .oid = 12152, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_xact_all_tables
    .{ .oid = 12157, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_sys_tables
    .{ .oid = 12162, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_xact_sys_tables
    .{ .oid = 12166, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_user_tables
    .{ .oid = 12171, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_xact_user_tables
    .{ .oid = 12175, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_statio_all_tables
    .{ .oid = 12180, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_statio_sys_tables
    .{ .oid = 12184, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_statio_user_tables
    .{ .oid = 12188, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_all_indexes
    .{ .oid = 12193, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_sys_indexes
    .{ .oid = 12197, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_user_indexes
    .{ .oid = 12201, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_statio_all_indexes
    .{ .oid = 12206, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_statio_sys_indexes
    .{ .oid = 12210, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_statio_user_indexes
    .{ .oid = 12214, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_statio_all_sequences
    .{ .oid = 12219, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_statio_sys_sequences
    .{ .oid = 12223, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_statio_user_sequences
    .{ .oid = 12227, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_activity
    .{ .oid = 12232, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_replication
    .{ .oid = 12237, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_slru
    .{ .oid = 12241, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_wal_receiver
    .{ .oid = 12245, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_recovery_prefetch
    .{ .oid = 12249, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_subscription
    .{ .oid = 12254, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_ssl
    .{ .oid = 12258, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_gssapi
    .{ .oid = 12262, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_replication_slots
    .{ .oid = 12267, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_replication_slots
    .{ .oid = 12271, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_database
    .{ .oid = 12276, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_database_conflicts
    .{ .oid = 12280, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_user_functions
    .{ .oid = 12285, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_xact_user_functions
    .{ .oid = 12290, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_archiver
    .{ .oid = 12294, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_bgwriter
    .{ .oid = 12298, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_checkpointer
    .{ .oid = 12302, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_io
    .{ .oid = 12306, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_wal
    .{ .oid = 12310, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_progress_analyze
    .{ .oid = 12315, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_progress_vacuum
    .{ .oid = 12320, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_progress_cluster
    .{ .oid = 12325, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_progress_create_index
    .{ .oid = 12330, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_progress_basebackup
    .{ .oid = 12334, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_progress_copy
    .{ .oid = 12339, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_user_mappings
    .{ .oid = 12344, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_replication_origin_status
    .{ .oid = 12348, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_stat_subscription_stats
    .{ .oid = 12352, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_wait_events
    .{ .oid = 12356, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'd' }, // _pg_aios
};

/// The built-in type `oid`'s I/O functions (binary search).
pub fn typeIo(oid: u32) ?TypeIo {
    var low: usize = 0;
    var high: usize = builtin_type_io.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        const entry = builtin_type_io[middle];
        if (entry.oid == oid) return entry;
        if (entry.oid < oid) low = middle + 1 else high = middle;
    }
    return null;
}

/// Function OIDs of the generic I/O of arrays, composites, enums,
/// domains, ranges and multiranges.
pub const array_io: TypeIo = .{ .oid = 0, .receive = 2400, .send = 2401, .output = 751, .analyze = 3816, .subscript = 6179, .alignment = 'i' };
pub const record_io: TypeIo = .{ .oid = 0, .receive = 2402, .send = 2403, .output = 2291, .alignment = 'd' };
pub const enum_io: TypeIo = .{ .oid = 0, .receive = 3532, .send = 3533, .output = 3507, .alignment = 'i', .byval = true };
pub const domain_receive: u32 = 2598;
pub const range_io: TypeIo = .{ .oid = 0, .receive = 3836, .send = 3837, .output = 3835, .analyze = 3916, .alignment = 'i' };

/// PostgreSQL encoding IDs (pg_enc order) describe names independently of
/// conversion support.
pub const encoding_names = [_][]const u8{
    "SQL_ASCII", "EUC_JP", "EUC_CN", "EUC_KR", "EUC_TW", "EUC_JIS_2004", "UTF8", "MULE_INTERNAL",
    "LATIN1", "LATIN2", "LATIN3", "LATIN4", "LATIN5", "LATIN6", "LATIN7", "LATIN8", "LATIN9", "LATIN10",
    "WIN1256", "WIN1258", "WIN866", "WIN874", "KOI8R", "WIN1251", "WIN1252",
    "ISO_8859_5", "ISO_8859_6", "ISO_8859_7", "ISO_8859_8", "WIN1250",
    "WIN1253", "WIN1254", "WIN1255", "WIN1257", "KOI8U", "SJIS", "BIG5", "GBK", "UHC", "GB18030", "JOHAB", "SHIFT_JIS_2004",
};

/// pg_char_to_encoding: an encoding name, compared ignoring case and the
/// characters other than letters and digits.
pub fn encodingId(name: []const u8) ?u8 {
    // pg_char_to_encoding: empty or NAMEDATALEN-long names are none.
    if (name.len == 0 or name.len >= 64) return null;
    var clean: [64]u8 = undefined;
    var used: usize = 0;
    for (name) |byte| if (std.ascii.isAlphanumeric(byte)) {
        clean[used] = std.ascii.toLower(byte);
        used += 1;
    };
    for (encoding_aliases) |entry| if (std.mem.eql(u8, entry[0], clean[0..used])) {
        for (encoding_names, 0..) |candidate, id| if (std.mem.eql(u8, candidate, entry[1])) return @intCast(id);
    };
    return null;
}

/// PostgreSQL's pg_encname_tbl (encnames.c): every accepted spelling,
/// cleaned as clean_encoding_name does, and the encoding it names.
const encoding_aliases = [_][2][]const u8{ .{ "abc", "WIN1258" }, .{ "alt", "WIN866" }, .{ "big5", "BIG5" }, .{ "euccn", "EUC_CN" }, .{ "eucjis2004", "EUC_JIS_2004" }, .{ "eucjp", "EUC_JP" }, .{ "euckr", "EUC_KR" }, .{ "euctw", "EUC_TW" }, .{ "gb18030", "GB18030" }, .{ "gbk", "GBK" }, .{ "iso88591", "LATIN1" }, .{ "iso885910", "LATIN6" }, .{ "iso885913", "LATIN7" }, .{ "iso885914", "LATIN8" }, .{ "iso885915", "LATIN9" }, .{ "iso885916", "LATIN10" }, .{ "iso88592", "LATIN2" }, .{ "iso88593", "LATIN3" }, .{ "iso88594", "LATIN4" }, .{ "iso88595", "ISO_8859_5" }, .{ "iso88596", "ISO_8859_6" }, .{ "iso88597", "ISO_8859_7" }, .{ "iso88598", "ISO_8859_8" }, .{ "iso88599", "LATIN5" }, .{ "johab", "JOHAB" }, .{ "koi8", "KOI8R" }, .{ "koi8r", "KOI8R" }, .{ "koi8u", "KOI8U" }, .{ "latin1", "LATIN1" }, .{ "latin10", "LATIN10" }, .{ "latin2", "LATIN2" }, .{ "latin3", "LATIN3" }, .{ "latin4", "LATIN4" }, .{ "latin5", "LATIN5" }, .{ "latin6", "LATIN6" }, .{ "latin7", "LATIN7" }, .{ "latin8", "LATIN8" }, .{ "latin9", "LATIN9" }, .{ "mskanji", "SJIS" }, .{ "muleinternal", "MULE_INTERNAL" }, .{ "shiftjis", "SJIS" }, .{ "shiftjis2004", "SHIFT_JIS_2004" }, .{ "sjis", "SJIS" }, .{ "sqlascii", "SQL_ASCII" }, .{ "tcvn", "WIN1258" }, .{ "tcvn5712", "WIN1258" }, .{ "uhc", "UHC" }, .{ "unicode", "UTF8" }, .{ "utf8", "UTF8" }, .{ "vscii", "WIN1258" }, .{ "win", "WIN1251" }, .{ "win1250", "WIN1250" }, .{ "win1251", "WIN1251" }, .{ "win1252", "WIN1252" }, .{ "win1253", "WIN1253" }, .{ "win1254", "WIN1254" }, .{ "win1255", "WIN1255" }, .{ "win1256", "WIN1256" }, .{ "win1257", "WIN1257" }, .{ "win1258", "WIN1258" }, .{ "win866", "WIN866" }, .{ "win874", "WIN874" }, .{ "win932", "SJIS" }, .{ "win936", "GBK" }, .{ "win949", "UHC" }, .{ "win950", "BIG5" }, .{ "windows1250", "WIN1250" }, .{ "windows1251", "WIN1251" }, .{ "windows1252", "WIN1252" }, .{ "windows1253", "WIN1253" }, .{ "windows1254", "WIN1254" }, .{ "windows1255", "WIN1255" }, .{ "windows1256", "WIN1256" }, .{ "windows1257", "WIN1257" }, .{ "windows1258", "WIN1258" }, .{ "windows866", "WIN866" }, .{ "windows874", "WIN874" }, .{ "windows932", "SJIS" }, .{ "windows936", "GBK" }, .{ "windows949", "UHC" }, .{ "windows950", "BIG5" } };

/// The encoding conversion functions PostgreSQL ships (the conproc of
/// pg_conversion.dat): CREATE CONVERSION may name one.
pub const conversion_procs = [_][]const u8{
    "koi8r_to_mic", "mic_to_koi8r", "iso_to_mic", "mic_to_iso", "win1251_to_mic", "mic_to_win1251", "win866_to_mic",
    "mic_to_win866", "koi8r_to_win1251", "win1251_to_koi8r", "koi8r_to_win866", "win866_to_koi8r", "win866_to_win1251",
    "win1251_to_win866", "iso_to_koi8r", "koi8r_to_iso", "iso_to_win1251", "win1251_to_iso", "iso_to_win866", "win866_to_iso",
    "euc_cn_to_mic", "mic_to_euc_cn", "euc_jp_to_sjis", "sjis_to_euc_jp", "euc_jp_to_mic", "sjis_to_mic", "mic_to_euc_jp",
    "mic_to_sjis", "euc_kr_to_mic", "mic_to_euc_kr", "euc_tw_to_big5", "big5_to_euc_tw", "euc_tw_to_mic", "big5_to_mic",
    "mic_to_euc_tw", "mic_to_big5", "latin2_to_mic", "mic_to_latin2", "win1250_to_mic", "mic_to_win1250", "latin2_to_win1250",
    "win1250_to_latin2", "latin1_to_mic", "mic_to_latin1", "latin3_to_mic", "mic_to_latin3", "latin4_to_mic", "mic_to_latin4",
    "big5_to_utf8", "utf8_to_big5", "utf8_to_koi8r", "koi8r_to_utf8", "utf8_to_koi8u", "koi8u_to_utf8", "utf8_to_win",
    "win_to_utf8", "euc_cn_to_utf8", "utf8_to_euc_cn", "euc_jp_to_utf8", "utf8_to_euc_jp", "euc_kr_to_utf8", "utf8_to_euc_kr",
    "euc_tw_to_utf8", "utf8_to_euc_tw", "gb18030_to_utf8", "utf8_to_gb18030", "gbk_to_utf8", "utf8_to_gbk", "utf8_to_iso8859",
    "iso8859_to_utf8", "iso8859_1_to_utf8", "utf8_to_iso8859_1", "johab_to_utf8", "utf8_to_johab", "sjis_to_utf8", "utf8_to_sjis",
    "uhc_to_utf8", "utf8_to_uhc", "euc_jis_2004_to_utf8", "utf8_to_euc_jis_2004", "shift_jis_2004_to_utf8",
    "utf8_to_shift_jis_2004", "euc_jis_2004_to_shift_jis_2004", "shift_jis_2004_to_euc_jis_2004",
};

/// The call handler of the built-in PL/pgSQL language (CREATE LANGUAGE ...
/// HANDLER).
pub const plpgsql_call_handler = "plpgsql_call_handler";

pub const builtin_callbacks = [_]BuiltinCallback{
    // information_schema.sql's index key helpers.
    .{ .oid = 13100, .name = "_pg_expandarray", .args = &.{2277}, .outs = &.{ 2283, 23 }, .names = &.{ "", "x", "n" }, .result = 2249, .retset = true, .language = sql_language_oid, .namespace = information_namespace, .source = "SELECT * FROM pg_catalog.unnest($1) WITH ORDINALITY", .definition =
        \\CREATE OR REPLACE FUNCTION information_schema._pg_expandarray(anyarray, OUT x anyelement, OUT n integer)
        \\ RETURNS SETOF record
        \\ LANGUAGE sql
        \\ IMMUTABLE PARALLEL SAFE STRICT ROWS 100 SUPPORT array_unnest_support
        \\AS $function$SELECT * FROM pg_catalog.unnest($1) WITH ORDINALITY$function$
        \\
    },
    .{ .oid = 13101, .name = "_pg_index_position", .args = &.{ 26, 21 }, .result = 23, .volatility = 's', .language = sql_language_oid, .namespace = information_namespace, .source = "", .definition =
        \\CREATE OR REPLACE FUNCTION information_schema._pg_index_position(oid, smallint)
        \\ RETURNS integer
        \\ LANGUAGE sql
        \\ STABLE STRICT
        \\BEGIN ATOMIC
        \\ SELECT (ss.a).n AS n
        \\    FROM ( SELECT information_schema._pg_expandarray(pg_index.indkey) AS a
        \\            FROM pg_index
        \\           WHERE (pg_index.indexrelid = $1)) ss
        \\   WHERE ((ss.a).x = $2);
        \\END
        \\
    },
    // ts_debug (system_functions.sql).
    .{ .oid = 6183, .name = "ts_debug", .args = &.{ 3734, 25 }, .outs = &.{ 25, 25, 25, 3770, 3769, 1009 }, .names = &.{ "config", "document", "alias", "description", "token", "dictionaries", "dictionary", "lexemes" }, .result = 2249, .volatility = 's', .retset = true, .language = sql_language_oid, .source = "" },
    .{ .oid = 6184, .name = "ts_debug", .args = &.{25}, .outs = &.{ 25, 25, 25, 3770, 3769, 1009 }, .names = &.{ "document", "alias", "description", "token", "dictionaries", "dictionary", "lexemes" }, .result = 2249, .volatility = 's', .retset = true, .language = sql_language_oid, .source = "", .definition =
        \\CREATE OR REPLACE FUNCTION pg_catalog.ts_debug(document text, OUT alias text, OUT description text, OUT token text, OUT dictionaries regdictionary[], OUT dictionary regdictionary, OUT lexemes text[])
        \\ RETURNS SETOF record
        \\ LANGUAGE sql
        \\ STABLE PARALLEL SAFE STRICT
        \\BEGIN ATOMIC
        \\ SELECT ts_debug.alias,
        \\     ts_debug.description,
        \\     ts_debug.token,
        \\     ts_debug.dictionaries,
        \\     ts_debug.dictionary,
        \\     ts_debug.lexemes
        \\    FROM ts_debug(get_current_ts_config(), ts_debug.document) ts_debug(alias, description, token, dictionaries, dictionary, lexemes);
        \\END
        \\
    },
    // array_recv: Npgsql tells array types by their typreceive (U-06).
    .{ .oid = 2400, .name = "array_recv", .args = &.{ 2281, 26, 23 }, .result = 2277, .volatility = 's' },
    .{ .oid = 3839, .name = "pg_identify_object", .args = &.{ 26, 26, 23 }, .result = 2249, .volatility = 's' },
    text_parser.start, text_parser.next, text_parser.end, text_parser.lex_type,
    simple_template.init, simple_template.lexize,
    int4range_canonical, int8range_canonical, daterange_canonical,
    .{ .oid = 3778, .name = "pg_tablespace_location", .args = &.{26}, .result = 25, .volatility = 's' },
    // The built-in foreign-data wrapper validator (round 6, catalog lane):
    // fdwvalidator of CREATE FOREIGN DATA WRAPPER ... VALIDATOR.
    .{ .oid = 2316, .name = "postgresql_fdw_validator", .args = &.{ 1009, 26 }, .result = 16 },
    // regproc / regprocedure names of two built-ins (regproc.sql).
    .{ .oid = 1299, .name = "now", .args = &.{}, .result = 1184, .volatility = 's' },
    .{ .oid = 1705, .name = "abs", .args = &.{1700}, .result = 1700, .source = "numeric_abs" },
    // btree_index.sql orders the abs rows of pg_proc by proargtypes.
    .{ .oid = 1396, .name = "abs", .args = &.{20}, .result = 20, .source = "int8abs" },
    .{ .oid = 2162, .name = "pg_get_function_arguments", .args = &.{26}, .result = 25, .volatility = 's' },
    .{ .oid = 2165, .name = "pg_get_function_result", .args = &.{26}, .result = 25, .volatility = 's' },
    .{ .oid = 2232, .name = "pg_get_function_identity_arguments", .args = &.{26}, .result = 25, .volatility = 's' },
    .{ .oid = 6197, .name = "pg_get_function_sqlbody", .args = &.{26}, .result = 25, .volatility = 's' },
    .{ .oid = 715, .name = "lo_create", .args = &.{26}, .result = 26, .volatility = 'v', .source = "be_lo_create" },
    .{ .oid = 952, .name = "lo_open", .args = &.{ 26, 23 }, .result = 23, .volatility = 'v', .source = "be_lo_open" },
    .{ .oid = 953, .name = "lo_close", .args = &.{23}, .result = 23, .volatility = 'v', .source = "be_lo_close" },
    .{ .oid = 954, .name = "loread", .args = &.{ 23, 23 }, .result = 17, .volatility = 'v', .source = "be_loread" },
    .{ .oid = 955, .name = "lowrite", .args = &.{ 23, 17 }, .result = 23, .volatility = 'v', .source = "be_lowrite" },
    .{ .oid = 956, .name = "lo_lseek", .args = &.{ 23, 23, 23 }, .result = 23, .volatility = 'v', .source = "be_lo_lseek" },
    .{ .oid = 958, .name = "lo_tell", .args = &.{23}, .result = 23, .volatility = 'v', .source = "be_lo_tell" },
    .{ .oid = 3170, .name = "lo_lseek64", .args = &.{ 23, 20, 23 }, .result = 20, .volatility = 'v', .source = "be_lo_lseek64" },
    .{ .oid = 3171, .name = "lo_tell64", .args = &.{23}, .result = 20, .volatility = 'v', .source = "be_lo_tell64" },
    .{ .oid = 1004, .name = "lo_truncate", .args = &.{ 23, 23 }, .result = 23, .volatility = 'v', .source = "be_lo_truncate" },
    .{ .oid = 3172, .name = "lo_truncate64", .args = &.{ 23, 20 }, .result = 23, .volatility = 'v', .source = "be_lo_truncate64" },
    .{ .oid = 3460, .name = "lo_put", .args = &.{ 26, 20, 17 }, .result = 2278, .volatility = 'v', .source = "be_lo_put" },
    .{ .oid = 957, .name = "lo_creat", .args = &.{23}, .result = 26, .volatility = 'v', .source = "be_lo_creat" },
    .{ .oid = 964, .name = "lo_unlink", .args = &.{26}, .result = 23, .volatility = 'v', .source = "be_lo_unlink" },
    .{ .oid = 764, .name = "lo_import", .args = &.{25}, .result = 26, .volatility = 'v', .source = "be_lo_import", .owner_execute_only = true },
    .{ .oid = 767, .name = "lo_import", .args = &.{ 25, 26 }, .result = 26, .volatility = 'v', .source = "be_lo_import_with_oid", .owner_execute_only = true },
    .{ .oid = 765, .name = "lo_export", .args = &.{ 26, 25 }, .result = 23, .volatility = 'v', .source = "be_lo_export", .owner_execute_only = true },
    .{ .oid = 3457, .name = "lo_from_bytea", .args = &.{ 26, 17 }, .result = 26, .volatility = 'v', .source = "be_lo_from_bytea" },
    .{ .oid = 3458, .name = "lo_get", .args = &.{26}, .result = 17, .volatility = 'v', .source = "be_lo_get" },
    .{ .oid = 3459, .name = "lo_get", .args = &.{ 26, 20, 23 }, .result = 17, .volatility = 'v', .source = "be_lo_get_fragment" },
    .{ .oid = 6177, .name = "date_bin", .args = &.{ 1186, 1114, 1114 }, .result = 1114, .source = "timestamp_bin" },
    .{ .oid = 6178, .name = "date_bin", .args = &.{ 1186, 1184, 1184 }, .result = 1184, .source = "timestamptz_bin" },
} ++ monitor_callbacks ++ psql_described_callbacks ++ overlap_callbacks ++ wave7_callbacks ++ aggregate_support_callbacks ++ operator_support_callbacks ++ btree_support_callbacks ++ foreign_key_trigger_callbacks ++ index_support_callbacks;

/// Server-file built-ins PUBLIC may not execute and pg_monitor may
/// (catalog_objects.monitorRoutine; system_functions.sql). Round 19,
/// types lane: PostgreSQL 18.7's OIDs and signatures.
const monitor_callbacks = [_]BuiltinCallback{
    .{ .oid = 3800, .name = "pg_current_logfile", .args = &.{}, .result = 25, .volatility = 'v', .strict = false, .owner_execute_only = true },
    .{ .oid = 3801, .name = "pg_current_logfile", .args = &.{25}, .result = 25, .volatility = 'v', .strict = false, .source = "pg_current_logfile_1arg", .owner_execute_only = true },
    .{ .oid = 5031, .name = "pg_ls_archive_statusdir", .args = &.{}, .outs = &.{ 25, 20, 1184 }, .names = &.{ "name", "size", "modification" }, .result = 2249, .volatility = 'v', .retset = true, .owner_execute_only = true },
    .{ .oid = 6400, .name = "pg_ls_summariesdir", .args = &.{}, .outs = &.{ 25, 20, 1184 }, .names = &.{ "name", "size", "modification" }, .result = 2249, .volatility = 'v', .retset = true, .owner_execute_only = true },
    .{ .oid = 6270, .name = "pg_ls_logicalsnapdir", .args = &.{}, .outs = &.{ 25, 20, 1184 }, .names = &.{ "name", "size", "modification" }, .result = 2249, .volatility = 'v', .retset = true, .owner_execute_only = true },
    .{ .oid = 6271, .name = "pg_ls_logicalmapdir", .args = &.{}, .outs = &.{ 25, 20, 1184 }, .names = &.{ "name", "size", "modification" }, .result = 2249, .volatility = 'v', .retset = true, .owner_execute_only = true },
    .{ .oid = 6272, .name = "pg_ls_replslotdir", .args = &.{25}, .outs = &.{ 25, 20, 1184 }, .names = &.{ "slot_name", "name", "size", "modification" }, .result = 2249, .volatility = 'v', .retset = true, .owner_execute_only = true },
    .{ .oid = 3353, .name = "pg_ls_logdir", .args = &.{}, .outs = &.{ 25, 20, 1184 }, .names = &.{ "name", "size", "modification" }, .result = 2249, .volatility = 'v', .retset = true, .owner_execute_only = true },
    .{ .oid = 3354, .name = "pg_ls_waldir", .args = &.{}, .outs = &.{ 25, 20, 1184 }, .names = &.{ "name", "size", "modification" }, .result = 2249, .volatility = 'v', .retset = true, .owner_execute_only = true },
    .{ .oid = 5029, .name = "pg_ls_tmpdir", .args = &.{}, .outs = &.{ 25, 20, 1184 }, .names = &.{ "name", "size", "modification" }, .result = 2249, .volatility = 'v', .retset = true, .source = "pg_ls_tmpdir_noargs", .owner_execute_only = true },
    .{ .oid = 5030, .name = "pg_ls_tmpdir", .args = &.{26}, .outs = &.{ 25, 20, 1184 }, .names = &.{ "tablespace", "name", "size", "modification" }, .result = 2249, .volatility = 'v', .retset = true, .source = "pg_ls_tmpdir_1arg", .owner_execute_only = true },
    // PUBLIC may not execute these and pg_monitor is not granted them
    // (catalog_objects.serverRoutine; round 22, internals lane).
    .{ .oid = 2625, .name = "pg_ls_dir", .args = &.{25}, .result = 25, .volatility = 'v', .retset = true, .source = "pg_ls_dir_1arg", .owner_execute_only = true },
    .{ .oid = 3297, .name = "pg_ls_dir", .args = &.{ 25, 16, 16 }, .result = 25, .volatility = 'v', .retset = true, .owner_execute_only = true },
    .{ .oid = 2623, .name = "pg_stat_file", .args = &.{25}, .outs = &.{ 20, 1184, 1184, 1184, 1184, 16 }, .names = &.{ "filename", "size", "access", "modification", "change", "creation", "isdir" }, .result = 2249, .volatility = 'v', .source = "pg_stat_file_1arg", .owner_execute_only = true },
    .{ .oid = 3307, .name = "pg_stat_file", .args = &.{ 25, 16 }, .outs = &.{ 20, 1184, 1184, 1184, 1184, 16 }, .names = &.{ "filename", "missing_ok", "size", "access", "modification", "change", "creation", "isdir" }, .result = 2249, .volatility = 'v', .owner_execute_only = true },
    .{ .oid = 6316, .name = "pg_column_toast_chunk_id", .args = &.{2276}, .result = 26, .volatility = 's' },
    .{ .oid = 4543, .name = "pg_log_backend_memory_contexts", .args = &.{23}, .result = 16, .volatility = 'v', .owner_execute_only = true },
    .{ .oid = 6003, .name = "pg_replication_origin_create", .args = &.{25}, .result = 26, .volatility = 'v', .owner_execute_only = true },
    .{ .oid = 6004, .name = "pg_replication_origin_drop", .args = &.{25}, .result = 2278, .volatility = 'v', .owner_execute_only = true },
    .{ .oid = 6005, .name = "pg_replication_origin_oid", .args = &.{25}, .result = 26, .volatility = 's', .owner_execute_only = true },
    .{ .oid = 2856, .name = "pg_timezone_names", .args = &.{}, .outs = &.{ 25, 25, 1186, 16 }, .names = &.{ "name", "abbrev", "utc_offset", "is_dst" }, .result = 2249, .volatility = 's', .retset = true },
    .{ .oid = 3441, .name = "pg_control_system", .args = &.{}, .outs = &.{ 23, 23, 20, 1184 }, .names = &.{ "pg_control_version", "catalog_version_no", "system_identifier", "pg_control_last_modified" }, .result = 2249, .volatility = 'v' },
    .{ .oid = 3442, .name = "pg_control_checkpoint", .args = &.{}, .outs = &.{ 3220, 3220, 25, 23, 23, 16, 25, 26, 28, 28, 28, 26, 28, 28, 26, 28, 28, 1184 }, .names = &.{ "checkpoint_lsn", "redo_lsn", "redo_wal_file", "timeline_id", "prev_timeline_id", "full_page_writes", "next_xid", "next_oid", "next_multixact_id", "next_multi_offset", "oldest_xid", "oldest_xid_dbid", "oldest_active_xid", "oldest_multi_xid", "oldest_multi_dbid", "oldest_commit_ts_xid", "newest_commit_ts_xid", "checkpoint_time" }, .result = 2249, .volatility = 'v' },
    .{ .oid = 3443, .name = "pg_control_recovery", .args = &.{}, .outs = &.{ 3220, 23, 3220, 3220, 16 }, .names = &.{ "min_recovery_end_lsn", "min_recovery_end_timeline", "backup_start_lsn", "backup_end_lsn", "end_of_backup_record_required" }, .result = 2249, .volatility = 'v' },
    .{ .oid = 3444, .name = "pg_control_init", .args = &.{}, .outs = &.{ 23, 23, 23, 23, 23, 23, 23, 23, 23, 16, 23, 16 }, .names = &.{ "max_data_alignment", "database_block_size", "blocks_per_segment", "wal_block_size", "bytes_per_wal_segment", "max_identifier_length", "max_index_columns", "max_toast_chunk_size", "large_object_chunk_size", "float8_pass_by_value", "data_page_checksum_version", "default_char_signedness" }, .result = 2249, .volatility = 'v' },
    // pg_read_file / pg_read_binary_file: PUBLIC may not execute them
    // (catalog_objects.readFileRoutine).
    .{ .oid = 2624, .name = "pg_read_file", .args = &.{ 25, 20, 20 }, .result = 25, .volatility = 'v', .source = "pg_read_file_off_len", .owner_execute_only = true },
    .{ .oid = 3293, .name = "pg_read_file", .args = &.{ 25, 20, 20, 16 }, .result = 25, .volatility = 'v', .source = "pg_read_file_off_len_missing", .owner_execute_only = true },
    .{ .oid = 3826, .name = "pg_read_file", .args = &.{25}, .result = 25, .volatility = 'v', .source = "pg_read_file_all", .owner_execute_only = true },
    .{ .oid = 6208, .name = "pg_read_file", .args = &.{ 25, 16 }, .result = 25, .volatility = 'v', .source = "pg_read_file_all_missing", .owner_execute_only = true },
    .{ .oid = 3827, .name = "pg_read_binary_file", .args = &.{ 25, 20, 20 }, .result = 17, .volatility = 'v', .source = "pg_read_binary_file_off_len", .owner_execute_only = true },
    .{ .oid = 3295, .name = "pg_read_binary_file", .args = &.{ 25, 20, 20, 16 }, .result = 17, .volatility = 'v', .source = "pg_read_binary_file_off_len_missing", .owner_execute_only = true },
    .{ .oid = 3828, .name = "pg_read_binary_file", .args = &.{25}, .result = 17, .volatility = 'v', .source = "pg_read_binary_file_all", .owner_execute_only = true },
    .{ .oid = 6209, .name = "pg_read_binary_file", .args = &.{ 25, 16 }, .result = 17, .volatility = 'v', .source = "pg_read_binary_file_all_missing", .owner_execute_only = true },
};

/// The trigger functions of foreign keys' internal triggers (pg_trigger
/// tgfoid; round 13, ddl lane). Catalog rows only: the engine checks
/// foreign keys itself.
const foreign_key_trigger_callbacks = [_]BuiltinCallback{
    .{ .oid = 1644, .name = "RI_FKey_check_ins", .args = &.{}, .result = 2279, .volatility = 'v' },
    .{ .oid = 1645, .name = "RI_FKey_check_upd", .args = &.{}, .result = 2279, .volatility = 'v' },
    .{ .oid = 1646, .name = "RI_FKey_cascade_del", .args = &.{}, .result = 2279, .volatility = 'v' },
    .{ .oid = 1647, .name = "RI_FKey_cascade_upd", .args = &.{}, .result = 2279, .volatility = 'v' },
    .{ .oid = 1648, .name = "RI_FKey_restrict_del", .args = &.{}, .result = 2279, .volatility = 'v' },
    .{ .oid = 1649, .name = "RI_FKey_restrict_upd", .args = &.{}, .result = 2279, .volatility = 'v' },
    .{ .oid = 1650, .name = "RI_FKey_setnull_del", .args = &.{}, .result = 2279, .volatility = 'v' },
    .{ .oid = 1651, .name = "RI_FKey_setnull_upd", .args = &.{}, .result = 2279, .volatility = 'v' },
    .{ .oid = 1652, .name = "RI_FKey_setdefault_del", .args = &.{}, .result = 2279, .volatility = 'v' },
    .{ .oid = 1653, .name = "RI_FKey_setdefault_upd", .args = &.{}, .result = 2279, .volatility = 'v' },
    .{ .oid = 1654, .name = "RI_FKey_noaction_del", .args = &.{}, .result = 2279, .volatility = 'v' },
    .{ .oid = 1655, .name = "RI_FKey_noaction_upd", .args = &.{}, .result = 2279, .volatility = 'v' },
    // A deferrable UNIQUE / PRIMARY KEY / EXCLUDE constraint's internal
    // trigger function (round 18, plpgsql lane; catalog row only).
    .{ .oid = 1250, .name = "unique_key_recheck", .args = &.{}, .result = 2279, .volatility = 'v' },
    // trigfuncs.c (round 14, plpgsql lane): the engine runs it as a
    // trigger function (sql.sig builtinTrigger).
    .{ .oid = 1291, .name = "suppress_redundant_updates_trigger", .args = &.{}, .result = 2279, .volatility = 'v' },
    // tsvector_op.c (round 16): run by sql.sig tsvectorUpdateTrigger.
    .{ .oid = 3752, .name = "tsvector_update_trigger", .args = &.{}, .result = 2279, .volatility = 'v' },
    .{ .oid = 3753, .name = "tsvector_update_trigger_column", .args = &.{}, .result = 2279, .volatility = 'v' },
};

/// pg_proc rows of built-ins psql's \df describes (round 7, psqlmisc
/// lane; PostgreSQL 18.7's OIDs, signatures and prosrc). Catalog rows:
/// calls bind through the binder's own tables.
const psql_described_callbacks = [_]BuiltinCallback{
    // xml.c (CREATE OPERATOR || over xml).
    .{ .oid = 2900, .name = "xmlconcat2", .args = &.{ 142, 142 }, .result = 142, .strict = false },
    .{ .oid = 1347, .name = "exp", .args = &.{701}, .result = 701, .source = "dexp" },
    .{ .oid = 1732, .name = "exp", .args = &.{1700}, .result = 1700, .source = "numeric_exp" },
    .{ .oid = 1733, .name = "numeric_exp", .args = &.{1700}, .result = 1700 },
    .{ .oid = 1344, .name = "sqrt", .args = &.{701}, .result = 701, .source = "dsqrt" },
    .{ .oid = 1730, .name = "sqrt", .args = &.{1700}, .result = 1700, .source = "numeric_sqrt" },
    .{ .oid = 1731, .name = "numeric_sqrt", .args = &.{1700}, .result = 1700 },
    .{ .oid = 1035, .name = "aclinsert", .args = &.{ 1034, 1033 }, .result = 1034 },
    .{ .oid = 1036, .name = "aclremove", .args = &.{ 1034, 1033 }, .result = 1034 },
    .{ .oid = 1037, .name = "aclcontains", .args = &.{ 1034, 1033 }, .result = 16 },
    .{ .oid = 1686, .name = "pg_get_keywords", .args = &.{}, .outs = &.{ 25, 18, 16, 25, 25 }, .names = &.{ "word", "catcode", "barelabel", "catdesc", "baredesc" }, .result = 2249, .volatility = 's', .retset = true },
    .{ .oid = 1689, .name = "aclexplode", .args = &.{1034}, .outs = &.{ 26, 26, 25, 16 }, .names = &.{ "acl", "grantor", "grantee", "privilege_type", "is_grantable" }, .result = 2249, .volatility = 's', .retset = true },
    .{ .oid = 2250, .name = "has_database_privilege", .args = &.{ 19, 25, 25 }, .result = 16, .volatility = 's', .source = "has_database_privilege_name_name" },
    .{ .oid = 2251, .name = "has_database_privilege", .args = &.{ 19, 26, 25 }, .result = 16, .volatility = 's', .source = "has_database_privilege_name_id" },
    .{ .oid = 2252, .name = "has_database_privilege", .args = &.{ 26, 25, 25 }, .result = 16, .volatility = 's', .source = "has_database_privilege_id_name" },
    .{ .oid = 2253, .name = "has_database_privilege", .args = &.{ 26, 26, 25 }, .result = 16, .volatility = 's', .source = "has_database_privilege_id_id" },
    .{ .oid = 2254, .name = "has_database_privilege", .args = &.{ 25, 25 }, .result = 16, .volatility = 's', .source = "has_database_privilege_name" },
    .{ .oid = 2255, .name = "has_database_privilege", .args = &.{ 26, 25 }, .result = 16, .volatility = 's', .source = "has_database_privilege_id" },
    .{ .oid = 2236, .name = "bit_and", .args = &.{21}, .result = 21, .strict = false, .kind = 'a', .source = "aggregate_dummy" },
    .{ .oid = 2237, .name = "bit_or", .args = &.{21}, .result = 21, .strict = false, .kind = 'a', .source = "aggregate_dummy" },
    .{ .oid = 6164, .name = "bit_xor", .args = &.{21}, .result = 21, .strict = false, .kind = 'a', .source = "aggregate_dummy" },
};

/// btree support procedures ALTER OPERATOR FAMILY ... FUNCTION may name
/// (round 2, routines lane). Catalog rows only: indexes compare with the
/// store's typed comparator.
const btree_support_callbacks = [_]BuiltinCallback{
    .{ .oid = 2191, .name = "btint42cmp", .args = &.{ 23, 21 }, .result = 23 },
    .{ .oid = 5051, .name = "btequalimage", .args = &.{26}, .result = 16 },
    .{ .oid = 6403, .name = "btint4skipsupport", .args = &.{internal_type_oid}, .result = 2278 },
};

/// The support functions of the built-in btree and hash families
/// (pg_amproc; round 18, near lane): index_operator_data.sig. Catalog rows
/// only: indexes compare and hash with the store's typed functions.
const index_support_callbacks = blk: {
    const data = @import("index_operator_data.sig");
    var out: [data.support_functions.len]BuiltinCallback = undefined;
    for (data.support_functions, 0..) |f, index| out[index] = .{ .oid = f.oid, .name = f.name, .args = f.args, .result = f.result, .source = f.source, .volatility = f.volatility, .strict = f.strict };
    break :blk out;
};

/// pg_proc rows CREATE OPERATOR may name (round 2, routines lane):
/// factorial, and the selectivity estimators of RESTRICT (internal, oid,
/// internal, int4) and JOIN (internal, oid, internal, int2, internal).
/// The estimators are catalog rows only: no planner runs them.
const operator_support_callbacks = [_]BuiltinCallback{
    // CREATE OPERATOR ... (PROCEDURE = unnest, RIGHTARG = anyarray).
    .{ .oid = 2331, .name = "unnest", .args = &.{2277}, .result = 2283, .source = "array_unnest", .retset = true },
    .{ .oid = 1376, .name = "factorial", .args = &.{20}, .result = 1700, .source = "numeric_fac" },
    .{ .oid = 101, .name = "eqsel", .args = &.{ 2281, 26, 2281, 23 }, .result = 701, .volatility = 's' },
    .{ .oid = 102, .name = "neqsel", .args = &.{ 2281, 26, 2281, 23 }, .result = 701, .volatility = 's' },
    .{ .oid = 103, .name = "scalarltsel", .args = &.{ 2281, 26, 2281, 23 }, .result = 701, .volatility = 's' },
    .{ .oid = 104, .name = "scalargtsel", .args = &.{ 2281, 26, 2281, 23 }, .result = 701, .volatility = 's' },
    .{ .oid = 336, .name = "scalarlesel", .args = &.{ 2281, 26, 2281, 23 }, .result = 701, .volatility = 's' },
    .{ .oid = 337, .name = "scalargesel", .args = &.{ 2281, 26, 2281, 23 }, .result = 701, .volatility = 's' },
    .{ .oid = 139, .name = "areasel", .args = &.{ 2281, 26, 2281, 23 }, .result = 701, .volatility = 's' },
    .{ .oid = 1300, .name = "positionsel", .args = &.{ 2281, 26, 2281, 23 }, .result = 701, .volatility = 's' },
    .{ .oid = 1302, .name = "contsel", .args = &.{ 2281, 26, 2281, 23 }, .result = 701, .volatility = 's' },
    .{ .oid = 3437, .name = "matchingsel", .args = &.{ 2281, 26, 2281, 23 }, .result = 701, .volatility = 's' },
    .{ .oid = 105, .name = "eqjoinsel", .args = &.{ 2281, 26, 2281, 21, 2281 }, .result = 701, .volatility = 's' },
    .{ .oid = 106, .name = "neqjoinsel", .args = &.{ 2281, 26, 2281, 21, 2281 }, .result = 701, .volatility = 's' },
    .{ .oid = 107, .name = "scalarltjoinsel", .args = &.{ 2281, 26, 2281, 21, 2281 }, .result = 701, .volatility = 's' },
    .{ .oid = 108, .name = "scalargtjoinsel", .args = &.{ 2281, 26, 2281, 21, 2281 }, .result = 701, .volatility = 's' },
    .{ .oid = 386, .name = "scalarlejoinsel", .args = &.{ 2281, 26, 2281, 21, 2281 }, .result = 701, .volatility = 's' },
    .{ .oid = 398, .name = "scalargejoinsel", .args = &.{ 2281, 26, 2281, 21, 2281 }, .result = 701, .volatility = 's' },
    .{ .oid = 140, .name = "areajoinsel", .args = &.{ 2281, 26, 2281, 21, 2281 }, .result = 701, .volatility = 's' },
    .{ .oid = 1301, .name = "positionjoinsel", .args = &.{ 2281, 26, 2281, 21, 2281 }, .result = 701, .volatility = 's' },
    .{ .oid = 1303, .name = "contjoinsel", .args = &.{ 2281, 26, 2281, 21, 2281 }, .result = 701, .volatility = 's' },
    .{ .oid = 3438, .name = "matchingjoinsel", .args = &.{ 2281, 26, 2281, 21, 2281 }, .result = 701, .volatility = 's' },
};

/// pg_proc rows of the aggregate support functions CREATE AGGREGATE may
/// name (round 2, routines lane; PostgreSQL's OIDs, signatures and
/// strictness). 2281 is internal, 2276 "any", 2283 anyelement, 2275
/// cstring. The ones with an SQL-expressible body run through
/// routine_catalog.internalBody; the internal-state ones are catalog rows.
const aggregate_support_callbacks = [_]BuiltinCallback{
    .{ .oid = 1219, .name = "int8inc", .args = &.{20}, .result = 20 },
    .{ .oid = 2804, .name = "int8inc_any", .args = &.{ 20, 2276 }, .result = 20 },
    // sum(int4)'s transition (privileges.sql priv_testagg1, aggregates.sql
    // balk; round 16, security lane): not strict.
    .{ .oid = 1841, .name = "int4_sum", .args = &.{ 20, 23 }, .result = 20, .strict = false },
    .{ .oid = 1963, .name = "int4_avg_accum", .args = &.{ 1016, 23 }, .result = 1016 },
    .{ .oid = 1964, .name = "int8_avg", .args = &.{1016}, .result = 1700 },
    .{ .oid = 222, .name = "float8_accum", .args = &.{ 1022, 701 }, .result = 1022 },
    .{ .oid = 1830, .name = "float8_avg", .args = &.{1022}, .result = 701 },
    .{ .oid = 768, .name = "int4larger", .args = &.{ 23, 23 }, .result = 23 },
    .{ .oid = 769, .name = "int4smaller", .args = &.{ 23, 23 }, .result = 23 },
    .{ .oid = 1236, .name = "int8larger", .args = &.{ 20, 20 }, .result = 20 },
    .{ .oid = 1237, .name = "int8smaller", .args = &.{ 20, 20 }, .result = 20 },
    .{ .oid = 378, .name = "array_append", .args = &.{ 5078, 5077 }, .result = 5078, .strict = false },
    // array_larger / array_smaller (polymorphism.sql array_larger_accum).
    .{ .oid = 515, .name = "array_larger", .args = &.{ 2277, 2277 }, .result = 2277 },
    .{ .oid = 516, .name = "array_smaller", .args = &.{ 2277, 2277 }, .result = 2277 },
    .{ .oid = 1702, .name = "numeric_out", .args = &.{1700}, .result = 2275 },
    .{ .oid = 2858, .name = "numeric_avg_accum", .args = &.{ 2281, 1700 }, .result = 2281, .strict = false },
    .{ .oid = 1837, .name = "numeric_avg", .args = &.{2281}, .result = 1700, .strict = false },
    .{ .oid = 3337, .name = "numeric_avg_combine", .args = &.{ 2281, 2281 }, .result = 2281, .strict = false },
    .{ .oid = 2740, .name = "numeric_avg_serialize", .args = &.{2281}, .result = 17 },
    .{ .oid = 2741, .name = "numeric_avg_deserialize", .args = &.{ 17, 2281 }, .result = 2281 },
    .{ .oid = 3970, .name = "ordered_set_transition", .args = &.{ 2281, 2276 }, .result = 2281, .strict = false },
    .{ .oid = 3971, .name = "ordered_set_transition_multi", .args = &.{ 2281, 2276 }, .result = 2281, .strict = false, .variadic = true },
    .{ .oid = 3973, .name = "percentile_disc_final", .args = &.{ 2281, 701, 2283 }, .result = 2283, .strict = false },
    .{ .oid = 3987, .name = "rank_final", .args = &.{ 2281, 2276 }, .result = 20, .strict = false, .variadic = true },
};

/// pg_proc rows of the B11 wave 7 built-ins (functions lane,
/// functions_builtin.sig): native OIDs, volatility, strictness and C
/// symbols (prosrc); 2276 is "any", 2277 anyarray, 2283 anyelement.
const wave7_callbacks = [_]BuiltinCallback{
    .{ .oid = 2311, .name = "md5", .args = &.{25}, .result = 25, .source = "md5_text" },
    .{ .oid = 2321, .name = "md5", .args = &.{17}, .result = 25, .source = "md5_bytea" },
    .{ .oid = 3419, .name = "sha224", .args = &.{17}, .result = 17, .source = "sha224_bytea" },
    .{ .oid = 3420, .name = "sha256", .args = &.{17}, .result = 17, .source = "sha256_bytea" },
    .{ .oid = 3421, .name = "sha384", .args = &.{17}, .result = 17, .source = "sha384_bytea" },
    .{ .oid = 3422, .name = "sha512", .args = &.{17}, .result = 17, .source = "sha512_bytea" },
    .{ .oid = 1946, .name = "encode", .args = &.{ 17, 25 }, .result = 25, .source = "binary_encode" },
    .{ .oid = 1947, .name = "decode", .args = &.{ 25, 25 }, .result = 17, .source = "binary_decode" },
    .{ .oid = 3539, .name = "format", .args = &.{ 25, 2276 }, .result = 25, .volatility = 's', .strict = false, .source = "text_format" },
    .{ .oid = 3540, .name = "format", .args = &.{25}, .result = 25, .volatility = 's', .strict = false, .source = "text_format_nv" },
    .{ .oid = 3464, .name = "make_interval", .args = &.{ 23, 23, 23, 23, 23, 23, 701 }, .result = 1186 },
    .{ .oid = 438, .name = "num_nulls", .args = &.{2276}, .result = 23, .strict = false, .source = "pg_num_nulls" },
    .{ .oid = 440, .name = "num_nonnulls", .args = &.{2276}, .result = 23, .strict = false, .source = "pg_num_nonnulls" },
    .{ .oid = 1289, .name = "quote_nullable", .args = &.{25}, .result = 25, .strict = false },
    .{ .oid = 1290, .name = "quote_nullable", .args = &.{2283}, .result = 25, .volatility = 's', .strict = false, .language = 14, .source = "select pg_catalog.quote_nullable($1::pg_catalog.text)" },
    .{ .oid = 3153, .name = "array_to_json", .args = &.{2277}, .result = 114, .volatility = 's' },
    .{ .oid = 3154, .name = "array_to_json", .args = &.{ 2277, 16 }, .result = 114, .volatility = 's', .source = "array_to_json_pretty" },
    .{ .oid = 3968, .name = "json_typeof", .args = &.{114}, .result = 25 },
    .{ .oid = 3956, .name = "json_array_length", .args = &.{114}, .result = 23 },
    .{ .oid = 3217, .name = "jsonb_extract_path", .args = &.{ 3802, 1009 }, .result = 3802 },
    .{ .oid = 3940, .name = "jsonb_extract_path_text", .args = &.{ 3802, 1009 }, .result = 25 },
    .{ .oid = 3951, .name = "json_extract_path", .args = &.{ 114, 1009 }, .result = 114 },
    .{ .oid = 3953, .name = "json_extract_path_text", .args = &.{ 114, 1009 }, .result = 25 },
    .{ .oid = 1598, .name = "random", .args = &.{}, .result = 701, .volatility = 'v', .source = "drandom" },
    .{ .oid = 6339, .name = "random", .args = &.{ 23, 23 }, .result = 23, .volatility = 'v', .source = "int4random" },
    .{ .oid = 6340, .name = "random", .args = &.{ 20, 20 }, .result = 20, .volatility = 'v', .source = "int8random" },
    .{ .oid = 6341, .name = "random", .args = &.{ 1700, 1700 }, .result = 1700, .volatility = 'v', .source = "numeric_random" },
    .{ .oid = 6212, .name = "random_normal", .args = &.{ 701, 701 }, .result = 701, .volatility = 'v', .source = "drandom_normal" },
    .{ .oid = 1599, .name = "setseed", .args = &.{701}, .result = 2278, .volatility = 'v' },
    .{ .oid = 3432, .name = "gen_random_uuid", .args = &.{}, .result = 2950, .volatility = 'v' },
    .{ .oid = 6428, .name = "uuidv4", .args = &.{}, .result = 2950, .volatility = 'v', .source = "gen_random_uuid" },
    .{ .oid = 6429, .name = "uuidv7", .args = &.{}, .result = 2950, .volatility = 'v' },
    .{ .oid = 6430, .name = "uuidv7", .args = &.{1186}, .result = 2950, .volatility = 'v', .source = "uuidv7_interval" },
    .{ .oid = 6343, .name = "uuid_extract_version", .args = &.{2950}, .result = 21 },
    .{ .oid = 6342, .name = "uuid_extract_timestamp", .args = &.{2950}, .result = 1184 },
    .{ .oid = 2626, .name = "pg_sleep", .args = &.{701}, .result = 2278, .volatility = 'v' },
    .{ .oid = 3935, .name = "pg_sleep_for", .args = &.{1186}, .result = 2278, .volatility = 'v', .language = 14, .source = "select pg_catalog.pg_sleep(extract(epoch from pg_catalog.clock_timestamp() operator(pg_catalog.+) $1) operator(pg_catalog.-) extract(epoch from pg_catalog.clock_timestamp()))" },
    .{ .oid = 3936, .name = "pg_sleep_until", .args = &.{1184}, .result = 2278, .volatility = 'v', .language = 14, .source = "select pg_catalog.pg_sleep(extract(epoch from $1) operator(pg_catalog.-) extract(epoch from pg_catalog.clock_timestamp()))" },
    .{ .oid = 2943, .name = "txid_current", .args = &.{}, .result = 20, .volatility = 's', .source = "pg_current_xact_id" },
    .{ .oid = 3348, .name = "txid_current_if_assigned", .args = &.{}, .result = 20, .volatility = 's', .source = "pg_current_xact_id_if_assigned" },
    .{ .oid = 5059, .name = "pg_current_xact_id", .args = &.{}, .result = 5069, .volatility = 's' },
    .{ .oid = 5060, .name = "pg_current_xact_id_if_assigned", .args = &.{}, .result = 5069, .volatility = 's' },
    // PostgreSQL 18 (sequence_data.sig): regclass -> record (OUT int8, OUT bool).
    .{ .oid = 6427, .name = "pg_get_sequence_data", .args = &.{2205}, .outs = &.{ 20, 16 }, .names = &.{ "sequence_oid", "last_value", "is_called" }, .result = 2249, .volatility = 'v' },
    .{ .oid = 4032, .name = "pg_sequence_last_value", .args = &.{2205}, .result = 20, .volatility = 'v' },
    // sequence.c (sequence_data.sig): oid -> record of pg_sequence's row.
    .{ .oid = 3078, .name = "pg_sequence_parameters", .args = &.{26}, .outs = &.{ 20, 20, 20, 20, 16, 20, 26 }, .names = &.{ "sequence_oid", "start_value", "minimum_value", "maximum_value", "increment", "cycle_option", "cache_size", "data_type" }, .result = 2249, .volatility = 's' },

    // PostgreSQL 16 soft input checks (expr.sig inputCheck).
    .{ .oid = 6210, .name = "pg_input_is_valid", .args = &.{ 25, 25 }, .result = 16, .volatility = 's' },
    .{ .oid = 6211, .name = "pg_input_error_info", .args = &.{ 25, 25 }, .outs = &.{ 25, 25, 25, 25 }, .names = &.{ "value", "type_name", "message", "detail", "hint", "sql_error_code" }, .result = 2249, .volatility = 's' },
    // Text search ranking (U-30). websearch_to_tsquery(regconfig, text)
    // has no row: there is no regconfig type here (to_tsquery's
    // configuration is an untyped literal).
    .{ .oid = 3703, .name = "ts_rank", .args = &.{ 1021, 3614, 3615, 23 }, .result = 700, .source = "ts_rank_wttf" },
    .{ .oid = 3704, .name = "ts_rank", .args = &.{ 1021, 3614, 3615 }, .result = 700, .source = "ts_rank_wtt" },
    .{ .oid = 3705, .name = "ts_rank", .args = &.{ 3614, 3615, 23 }, .result = 700, .source = "ts_rank_ttf" },
    .{ .oid = 3706, .name = "ts_rank", .args = &.{ 3614, 3615 }, .result = 700, .source = "ts_rank_tt" },
    .{ .oid = 3707, .name = "ts_rank_cd", .args = &.{ 1021, 3614, 3615, 23 }, .result = 700, .source = "ts_rankcd_wttf" },
    .{ .oid = 3708, .name = "ts_rank_cd", .args = &.{ 1021, 3614, 3615 }, .result = 700, .source = "ts_rankcd_wtt" },
    .{ .oid = 3709, .name = "ts_rank_cd", .args = &.{ 3614, 3615, 23 }, .result = 700, .source = "ts_rankcd_ttf" },
    .{ .oid = 3710, .name = "ts_rank_cd", .args = &.{ 3614, 3615 }, .result = 700, .source = "ts_rankcd_tt" },
    .{ .oid = 5009, .name = "websearch_to_tsquery", .args = &.{25}, .result = 3615, .volatility = 's' },
};

const RangeEntry = struct { oid: u32, subtype: u32, multirange: u32, opclass: u32, canonical: u32 };

fn rangeEntry(comptime ty: types.DataType, multirange: u32, canonical: u32) RangeEntry {
    const subtype = comptime types.dataTypeOf(types.rangeSubtype(types.typeOfData(ty)).?);
    return .{
        .oid = types.typeOid(ty),
        .subtype = types.typeOid(subtype),
        .multirange = multirange,
        .opclass = @import("index_operator_catalog.sig").defaultBtreeOid(subtype),
        .canonical = canonical,
    };
}

// Multirange OIDs identify PostgreSQL's companion types for the stock
// cast filter. They do not register multirange values or casts.
pub const ranges = [_]RangeEntry{
    rangeEntry(.int4range, 4451, int4range_canonical.oid),
    rangeEntry(.numrange, 4532, 0),
    rangeEntry(.tsrange, 4533, 0),
    rangeEntry(.tstzrange, 4534, 0),
    rangeEntry(.daterange, 4535, daterange_canonical.oid),
    rangeEntry(.int8range, 4536, int8range_canonical.oid),
};
const pg_am_columns = [_]ViewColumn{ col("oid", .oid), col("amname", .name), col("amhandler", .regproc), col("amtype", .pg_internal_char) };
const pg_amop_columns = [_]ViewColumn{
    col("oid", .oid), col("amopfamily", .oid), col("amoplefttype", .oid), col("amoprighttype", .oid),
    col("amopstrategy", .int2), col("amoppurpose", .pg_internal_char), col("amopopr", .oid),
    col("amopmethod", .oid), col("amopsortfamily", .oid),
};
const pg_amproc_columns = [_]ViewColumn{
    col("oid", .oid), col("amprocfamily", .oid), col("amproclefttype", .oid), col("amprocrighttype", .oid),
    col("amprocnum", .int2), col("amproc", .regproc),
};
const pg_collation_columns = [_]ViewColumn{
    col("oid", .oid), col("collname", .name), col("collnamespace", .oid), col("collowner", .oid),
    col("collprovider", .pg_internal_char), col("collisdeterministic", .boolean), col("collencoding", .int4),
    // B11 wave 6 (collations lane).
    col("collcollate", .text), col("collctype", .text), col("colllocale", .text), col("collicurules", .text), col("collversion", .text),
};
const pg_tablespace_columns = [_]ViewColumn{
    col("oid", .oid), col("spcname", .name), col("spcowner", .oid),
    col("spcacl", types.arrayType(.aclitem).?), col("spcoptions", types.arrayType(.text).?),
};
const pg_foreign_table_columns = [_]ViewColumn{
    col("ftrelid", .oid), col("ftserver", .oid), col("ftoptions", types.arrayType(.text).?),
};
const pg_class_columns = [_]ViewColumn{
    col("oid", .oid), col("relname", .name), col("relnamespace", .oid), col("relkind", .pg_internal_char), col("relnatts", .int2),
    col("relchecks", .int2), col("relhasindex", .boolean), col("relhasrules", .boolean), col("relhastriggers", .boolean),
    col("relhassubclass", .boolean), col("relrowsecurity", .boolean), col("relforcerowsecurity", .boolean), col("relispartition", .boolean),
    col("reltablespace", .oid), col("reloftype", .oid), col("relpersistence", .pg_internal_char), col("relreplident", .pg_internal_char),
    col("reltoastrelid", .oid), col("relam", .oid), col("relispopulated", .boolean), col("relpartbound", .text),
    col("reltype", .oid), col("relowner", .oid), col("relpages", .int4), col("reltuples", .float4),
    col("relallvisible", .int4), col("relallfrozen", .int4), col("relfrozenxid", .xid), col("relminmxid", .xid),
    col("relfilenode", .oid),
    col("relacl", types.arrayType(.aclitem).?), col("reloptions", types.arrayType(.text).?),
};
pub const pg_class_filenode_column = pg_class_columns.len - 3;
pub const pg_class_acl_column = pg_class_columns.len - 2;
pub const pg_database_acl_column = pg_database_columns.len - 1;
pub const pg_class_options_column = pg_class_columns.len - 1;
const pg_attribute_columns = [_]ViewColumn{
    col("attrelid", .oid), col("attname", .name), col("atttypid", .oid), col("atttypmod", .int4),
    col("attnum", .int2), col("attnotnull", .boolean), col("attisdropped", .boolean),
    col("attidentity", .pg_internal_char), col("attgenerated", .pg_internal_char), col("atthasdef", .boolean),
    col("attcollation", .oid), col("attlen", .int2), col("attalign", .pg_internal_char),
    col("attstattarget", .int2), col("attstorage", .pg_internal_char), col("attislocal", .boolean), col("attinhcount", .int2),
    col("attoptions", types.arrayType(.text).?), col("attfdwoptions", types.arrayType(.text).?),
    col("attcompression", .pg_internal_char), col("atthasmissing", .boolean), col("attmissingval", types.catalog_anyarray),
    col("attacl", types.arrayType(.aclitem).?),
};
pub const pg_attribute_acl_column = pg_attribute_columns.len - 1;
/// int2vector / oidvector / pg_node_tree columns: int2[] / oid[] arrays
/// with lower bound 0 and text, with the wire identity their typmod marks
/// (B11 wave 6, catalog lane).
fn int2vector(name: []const u8) ViewColumn {
    return .{ .name = name, .ty = types.arrayType(.int2).?, .typmod = ast.int2vector_typmod };
}

fn oidvector(name: []const u8) ViewColumn {
    return .{ .name = name, .ty = types.arrayType(.oid).?, .typmod = ast.oidvector_typmod };
}

fn nodeTree(name: []const u8) ViewColumn {
    return .{ .name = name, .ty = .text, .typmod = ast.pg_node_tree_typmod };
}

const ast = @import("ast.sig");

const pg_index_columns = [_]ViewColumn{
    col("indexrelid", .oid), col("indrelid", .oid), col("indnatts", .int2), col("indnkeyatts", .int2),
    col("indisunique", .boolean), col("indnullsnotdistinct", .boolean), col("indisprimary", .boolean), col("indisexclusion", .boolean),
    col("indimmediate", .boolean), col("indisclustered", .boolean), col("indisvalid", .boolean), col("indcheckxmin", .boolean),
    col("indisready", .boolean), col("indislive", .boolean), col("indisreplident", .boolean),
    int2vector("indkey"), oidvector("indcollation"), oidvector("indclass"), int2vector("indoption"),
    nodeTree("indexprs"), nodeTree("indpred"),
};
const pg_constraint_columns = [_]ViewColumn{
    col("oid", .oid), col("conname", .name), col("connamespace", .oid), col("contype", .pg_internal_char),
    col("condeferrable", .boolean), col("condeferred", .boolean), col("conenforced", .boolean), col("convalidated", .boolean),
    col("conrelid", .oid), col("contypid", .oid), col("conindid", .oid), col("conparentid", .oid),
    col("confrelid", .oid), col("confupdtype", .pg_internal_char), col("confdeltype", .pg_internal_char), col("confmatchtype", .pg_internal_char),
    // PostgreSQL 18's order and the rest of its columns (B11 wave 6).
    col("conislocal", .boolean), col("coninhcount", .int2), col("connoinherit", .boolean), col("conperiod", .boolean),
    // B11 wave 5: the constrained and referenced columns (attnums).
    col("conkey", types.arrayType(.int2).?), col("confkey", types.arrayType(.int2).?),
    col("conpfeqop", types.arrayType(.oid).?), col("conppeqop", types.arrayType(.oid).?), col("conffeqop", types.arrayType(.oid).?),
    col("confdelsetcols", types.arrayType(.int2).?), col("conexclop", types.arrayType(.oid).?), nodeTree("conbin"),
};
const pg_depend_columns = [_]ViewColumn{
    col("classid", .oid), col("objid", .oid), col("objsubid", .int4),
    col("refclassid", .oid), col("refobjid", .oid), col("refobjsubid", .int4), col("deptype", .pg_internal_char),
};
const pg_shdepend_columns = [_]ViewColumn{
    col("dbid", .oid), col("classid", .oid), col("objid", .oid), col("objsubid", .int4),
    col("refclassid", .oid), col("refobjid", .oid), col("deptype", .pg_internal_char),
};
const pg_statistic_ext_columns = [_]ViewColumn{
    col("oid", .oid), col("stxrelid", .oid), col("stxname", .name), col("stxnamespace", .oid),
    col("stxowner", .oid), col("stxstattarget", .int2), int2vector("stxkeys"), col("stxkind", text_array), nodeTree("stxexprs"),
};
const pg_attrdef_columns = [_]ViewColumn{ col("oid", .oid), col("adrelid", .oid), col("adnum", .int2), nodeTree("adbin") };
const pg_sequence_columns = [_]ViewColumn{ col("seqrelid", .oid), col("seqtypid", .oid), col("seqstart", .int8), col("seqincrement", .int8), col("seqmax", .int8), col("seqmin", .int8), col("seqcache", .int8), col("seqcycle", .boolean) };
/// A TOAST table (create_toast_table).
const toast_chunks_columns = [_]ViewColumn{ col("chunk_id", .oid), col("chunk_seq", .int4), col("chunk_data", .bytea) };
const sequence_state_columns = [_]ViewColumn{ col("last_value", .int8), col("log_cnt", .int8), col("is_called", .boolean) };
const pg_indexes_columns = [_]ViewColumn{ col("schemaname", .name), col("tablename", .name), col("indexname", .name), col("tablespace", .name), col("indexdef", .text) };
const pg_views_columns = [_]ViewColumn{ col("schemaname", .name), col("viewname", .name), col("viewowner", .name), col("definition", .text) };
const pg_matviews_columns = [_]ViewColumn{ col("schemaname", .name), col("matviewname", .name), col("matviewowner", .name), col("tablespace", .name), col("hasindexes", .boolean), col("ispopulated", .boolean), col("definition", .text) };
const pg_inherits_columns = [_]ViewColumn{ col("inhrelid", .oid), col("inhparent", .oid), col("inhseqno", .int4), col("inhdetachpending", .boolean) };
const pg_proc_columns = [_]ViewColumn{
    col("oid", .oid), col("proname", .name), col("pronamespace", .oid), col("prokind", .pg_internal_char), col("prolang", .oid), col("provolatile", .pg_internal_char), col("proisstrict", .boolean), col("pronargs", .int2), col("prorettype", .oid), oidvector("proargtypes"), col("prosrc", .text), col("proowner", .oid), col("proacl", types.arrayType(.aclitem).?),
    col("proretset", .boolean), col("probin", .text), col("prosecdef", .boolean), col("proconfig", types.arrayType(.text).?),
    col("procost", .float4), col("prorows", .float4), col("proleakproof", .boolean), col("protrftypes", types.arrayType(.oid).?),
    col("proparallel", .pg_internal_char), col("prosupport", .regproc),
    // The parameter list in full (B11 wave 6, catalog lane): proargtypes
    // above is an oidvector.
    col("provariadic", .oid), col("pronargdefaults", .int2), col("proallargtypes", types.arrayType(.oid).?),
    col("proargmodes", types.arrayType(.pg_internal_char).?), col("proargnames", types.arrayType(.text).?),
    nodeTree("proargdefaults"), nodeTree("prosqlbody"),
};
const pg_init_privs_columns = [_]ViewColumn{ col("objoid", .oid), col("classoid", .oid), col("objsubid", .int4), col("privtype", .pg_internal_char), col("initprivs", types.arrayType(.aclitem).?) };
const pg_default_acl_columns = [_]ViewColumn{
    col("oid", .oid), col("defaclrole", .oid), col("defaclnamespace", .oid),
    col("defaclobjtype", .pg_internal_char), col("defaclacl", types.arrayType(.aclitem).?),
};
const pg_parameter_acl_columns = [_]ViewColumn{
    col("oid", .oid), col("parname", .text), col("paracl", types.arrayType(.aclitem).?),
};
const pg_conversion_columns = [_]ViewColumn{
    col("oid", .oid), col("conname", .name), col("connamespace", .oid), col("conowner", .oid),
    col("conforencoding", .int4), col("contoencoding", .int4), col("conproc", .regproc), col("condefault", .boolean),
};
/// pg_aggregate (PostgreSQL 18's columns; round 2, routines lane).
const pg_aggregate_columns = [_]ViewColumn{
    col("aggfnoid", .regproc), col("aggkind", .pg_internal_char), col("aggnumdirectargs", .int2), col("aggtransfn", .regproc),
    col("aggfinalfn", .regproc), col("aggcombinefn", .regproc), col("aggserialfn", .regproc), col("aggdeserialfn", .regproc),
    col("aggmtransfn", .regproc), col("aggminvtransfn", .regproc), col("aggmfinalfn", .regproc), col("aggfinalextra", .boolean),
    col("aggmfinalextra", .boolean), col("aggfinalmodify", .pg_internal_char), col("aggmfinalmodify", .pg_internal_char), col("aggsortop", .oid),
    col("aggtranstype", .oid), col("aggtransspace", .int4), col("aggmtranstype", .oid), col("aggmtransspace", .int4),
    col("agginitval", .text), col("aggminitval", .text),
};
const pg_range_columns = [_]ViewColumn{
    col("rngtypid", .oid), col("rngsubtype", .oid), col("rngmultitypid", .oid),
    col("rngcollation", .oid), col("rngsubopc", .oid), col("rngcanonical", .regproc), col("rngsubdiff", .regproc),
};
const pg_event_trigger_columns = [_]ViewColumn{
    col("oid", .oid), col("evtname", .name), col("evtevent", .name), col("evtowner", .oid),
    col("evtfoid", .oid), col("evtenabled", .pg_internal_char), col("evttags", types.arrayType(.text).?),
};
const pg_partitioned_table_columns = [_]ViewColumn{
    col("partrelid", .oid), col("partstrat", .pg_internal_char), col("partnatts", .int2), col("partdefid", .oid),
    col("partattrs", types.arrayType(.int2).?), col("partclass", types.arrayType(.oid).?),
    col("partcollation", types.arrayType(.oid).?), col("partexprs", .text),
};
const pg_cast_columns = [_]ViewColumn{ col("oid", .oid), col("castsource", .oid), col("casttarget", .oid), col("castfunc", .oid), col("castcontext", .pg_internal_char), col("castmethod", .pg_internal_char) };
const pg_transform_columns = [_]ViewColumn{ col("oid", .oid), col("trftype", .oid), col("trflang", .oid), col("trffromsql", .regproc), col("trftosql", .regproc) };
const pg_language_columns = [_]ViewColumn{ col("oid", .oid), col("lanname", .name), col("lanowner", .oid), col("lanispl", .boolean), col("lanpltrusted", .boolean), col("lanplcallfoid", .oid), col("laninline", .oid), col("lanvalidator", .oid), col("lanacl", types.arrayType(.aclitem).?) };
const pg_operator_columns = [_]ViewColumn{
    col("oid", .oid), col("oprname", .name), col("oprnamespace", .oid), col("oprowner", .oid),
    col("oprkind", .pg_internal_char), col("oprcanmerge", .boolean), col("oprcanhash", .boolean),
    col("oprleft", .oid), col("oprright", .oid), col("oprresult", .oid), col("oprcom", .oid),
    col("oprnegate", .oid), col("oprcode", .regproc), col("oprrest", .regproc), col("oprjoin", .regproc),
};
const pg_opclass_columns = [_]ViewColumn{
    col("oid", .oid), col("opcmethod", .oid), col("opcname", .name), col("opcnamespace", .oid),
    col("opcowner", .oid), col("opcfamily", .oid), col("opcintype", .oid), col("opcdefault", .boolean), col("opckeytype", .oid),
};
const pg_opfamily_columns = [_]ViewColumn{
    col("oid", .oid), col("opfmethod", .oid), col("opfname", .name), col("opfnamespace", .oid), col("opfowner", .oid),
};
const pg_ts_parser_columns = [_]ViewColumn{
    col("oid", .oid), col("prsname", .name), col("prsnamespace", .oid),
    col("prsstart", .regproc), col("prstoken", .regproc), col("prsend", .regproc),
    col("prsheadline", .regproc), col("prslextype", .regproc),
};
const pg_ts_template_columns = [_]ViewColumn{
    col("oid", .oid), col("tmplname", .name), col("tmplnamespace", .oid),
    col("tmplinit", .regproc), col("tmpllexize", .regproc),
};
const pg_ts_dict_columns = [_]ViewColumn{
    col("oid", .oid), col("dictname", .name), col("dictnamespace", .oid),
    col("dictowner", .oid), col("dicttemplate", .oid), col("dictinitoption", .text),
};
const pg_ts_config_map_columns = [_]ViewColumn{
    col("mapcfg", .oid), col("maptokentype", .int4), col("mapseqno", .int4), col("mapdict", .oid),
};
const pg_ts_config_columns = [_]ViewColumn{
    col("oid", .oid), col("cfgname", .name), col("cfgnamespace", .oid),
    col("cfgowner", .oid), col("cfgparser", .oid),
};

/// The built-in casts of pg_cast.dat (OID, source, target), for object
/// addresses, identities and descriptions; the pg_cast view lists the
/// implemented ones.
pub const builtin_casts = [_][3]u16{
    .{ 10000, 20, 21 }, .{ 10001, 20, 23 }, .{ 10002, 20, 700 }, .{ 10003, 20, 701 }, .{ 10004, 20, 1700 },
    .{ 10005, 21, 20 }, .{ 10006, 21, 23 }, .{ 10007, 21, 700 }, .{ 10008, 21, 701 }, .{ 10009, 21, 1700 },
    .{ 10010, 23, 20 }, .{ 10011, 23, 21 }, .{ 10012, 23, 700 }, .{ 10013, 23, 701 }, .{ 10014, 23, 1700 },
    .{ 10015, 700, 20 }, .{ 10016, 700, 21 }, .{ 10017, 700, 23 }, .{ 10018, 700, 701 }, .{ 10019, 700, 1700 },
    .{ 10020, 701, 20 }, .{ 10021, 701, 21 }, .{ 10022, 701, 23 }, .{ 10023, 701, 700 }, .{ 10024, 701, 1700 },
    .{ 10025, 1700, 20 }, .{ 10026, 1700, 21 }, .{ 10027, 1700, 23 }, .{ 10028, 1700, 700 }, .{ 10029, 1700, 701 },
    .{ 10030, 790, 1700 }, .{ 10031, 1700, 790 }, .{ 10032, 23, 790 }, .{ 10033, 20, 790 }, .{ 10034, 23, 16 },
    .{ 10035, 16, 23 }, .{ 10036, 5069, 28 }, .{ 10037, 20, 26 }, .{ 10038, 21, 26 }, .{ 10039, 23, 26 },
    .{ 10040, 26, 20 }, .{ 10041, 26, 23 }, .{ 10042, 26, 24 }, .{ 10043, 24, 26 }, .{ 10044, 20, 24 },
    .{ 10045, 21, 24 }, .{ 10046, 23, 24 }, .{ 10047, 24, 20 }, .{ 10048, 24, 23 }, .{ 10049, 24, 2202 },
    .{ 10050, 2202, 24 }, .{ 10051, 26, 2202 }, .{ 10052, 2202, 26 }, .{ 10053, 20, 2202 }, .{ 10054, 21, 2202 },
    .{ 10055, 23, 2202 }, .{ 10056, 2202, 20 }, .{ 10057, 2202, 23 }, .{ 10058, 26, 2203 }, .{ 10059, 2203, 26 },
    .{ 10060, 20, 2203 }, .{ 10061, 21, 2203 }, .{ 10062, 23, 2203 }, .{ 10063, 2203, 20 }, .{ 10064, 2203, 23 },
    .{ 10065, 2203, 2204 }, .{ 10066, 2204, 2203 }, .{ 10067, 26, 2204 }, .{ 10068, 2204, 26 }, .{ 10069, 20, 2204 },
    .{ 10070, 21, 2204 }, .{ 10071, 23, 2204 }, .{ 10072, 2204, 20 }, .{ 10073, 2204, 23 }, .{ 10074, 26, 2205 },
    .{ 10075, 2205, 26 }, .{ 10076, 20, 2205 }, .{ 10077, 21, 2205 }, .{ 10078, 23, 2205 }, .{ 10079, 2205, 20 },
    .{ 10080, 2205, 23 }, .{ 10081, 26, 4191 }, .{ 10082, 4191, 26 }, .{ 10083, 20, 4191 }, .{ 10084, 21, 4191 },
    .{ 10085, 23, 4191 }, .{ 10086, 4191, 20 }, .{ 10087, 4191, 23 }, .{ 10088, 26, 2206 }, .{ 10089, 2206, 26 },
    .{ 10090, 20, 2206 }, .{ 10091, 21, 2206 }, .{ 10092, 23, 2206 }, .{ 10093, 2206, 20 }, .{ 10094, 2206, 23 },
    .{ 10095, 26, 3734 }, .{ 10096, 3734, 26 }, .{ 10097, 20, 3734 }, .{ 10098, 21, 3734 }, .{ 10099, 23, 3734 },
    .{ 10100, 3734, 20 }, .{ 10101, 3734, 23 }, .{ 10102, 26, 3769 }, .{ 10103, 3769, 26 }, .{ 10104, 20, 3769 },
    .{ 10105, 21, 3769 }, .{ 10106, 23, 3769 }, .{ 10107, 3769, 20 }, .{ 10108, 3769, 23 }, .{ 10109, 25, 2205 },
    .{ 10110, 1043, 2205 }, .{ 10111, 26, 4096 }, .{ 10112, 4096, 26 }, .{ 10113, 20, 4096 }, .{ 10114, 21, 4096 },
    .{ 10115, 23, 4096 }, .{ 10116, 4096, 20 }, .{ 10117, 4096, 23 }, .{ 10118, 26, 4089 }, .{ 10119, 4089, 26 },
    .{ 10120, 20, 4089 }, .{ 10121, 21, 4089 }, .{ 10122, 23, 4089 }, .{ 10123, 4089, 20 }, .{ 10124, 4089, 23 },
    .{ 10125, 25, 1042 }, .{ 10126, 25, 1043 }, .{ 10127, 1042, 25 }, .{ 10128, 1042, 1043 }, .{ 10129, 1043, 25 },
    .{ 10130, 1043, 1042 }, .{ 10131, 18, 25 }, .{ 10132, 18, 1042 }, .{ 10133, 18, 1043 }, .{ 10134, 19, 25 },
    .{ 10135, 19, 1042 }, .{ 10136, 19, 1043 }, .{ 10137, 25, 18 }, .{ 10138, 1042, 18 }, .{ 10139, 1043, 18 },
    .{ 10140, 25, 19 }, .{ 10141, 1042, 19 }, .{ 10142, 1043, 19 }, .{ 10143, 21, 17 }, .{ 10144, 23, 17 },
    .{ 10145, 20, 17 }, .{ 10146, 17, 21 }, .{ 10147, 17, 23 }, .{ 10148, 17, 20 }, .{ 10149, 18, 23 },
    .{ 10150, 23, 18 }, .{ 10151, 194, 25 }, .{ 10152, 3361, 17 }, .{ 10153, 3361, 25 }, .{ 10154, 3402, 17 },
    .{ 10155, 3402, 25 }, .{ 10156, 5017, 17 }, .{ 10157, 5017, 25 }, .{ 10158, 1082, 1114 }, .{ 10159, 1082, 1184 },
    .{ 10160, 1083, 1186 }, .{ 10161, 1083, 1266 }, .{ 10162, 1114, 1082 }, .{ 10163, 1114, 1083 }, .{ 10164, 1114, 1184 },
    .{ 10165, 1184, 1082 }, .{ 10166, 1184, 1083 }, .{ 10167, 1184, 1114 }, .{ 10168, 1184, 1266 }, .{ 10169, 1186, 1083 },
    .{ 10170, 1266, 1083 }, .{ 10171, 600, 603 }, .{ 10172, 601, 600 }, .{ 10173, 602, 604 }, .{ 10174, 603, 600 },
    .{ 10175, 603, 601 }, .{ 10176, 603, 604 }, .{ 10177, 603, 718 }, .{ 10178, 604, 600 }, .{ 10179, 604, 602 },
    .{ 10180, 604, 603 }, .{ 10181, 604, 718 }, .{ 10182, 718, 600 }, .{ 10183, 718, 603 }, .{ 10184, 718, 604 },
    .{ 10185, 829, 774 }, .{ 10186, 774, 829 }, .{ 10187, 650, 869 }, .{ 10188, 869, 650 }, .{ 10189, 1560, 1562 },
    .{ 10190, 1562, 1560 }, .{ 10191, 20, 1560 }, .{ 10192, 23, 1560 }, .{ 10193, 1560, 20 }, .{ 10194, 1560, 23 },
    .{ 10195, 650, 25 }, .{ 10196, 869, 25 }, .{ 10197, 16, 25 }, .{ 10198, 142, 25 }, .{ 10199, 25, 142 },
    .{ 10200, 650, 1043 }, .{ 10201, 869, 1043 }, .{ 10202, 16, 1043 }, .{ 10203, 142, 1043 }, .{ 10204, 1043, 142 },
    .{ 10205, 650, 1042 }, .{ 10206, 869, 1042 }, .{ 10207, 16, 1042 }, .{ 10208, 142, 1042 }, .{ 10209, 1042, 142 },
    .{ 10210, 1042, 1042 }, .{ 10211, 1043, 1043 }, .{ 10212, 1083, 1083 }, .{ 10213, 1114, 1114 }, .{ 10214, 1184, 1184 },
    .{ 10215, 1186, 1186 }, .{ 10216, 1266, 1266 }, .{ 10217, 1560, 1560 }, .{ 10218, 1562, 1562 }, .{ 10219, 1700, 1700 },
    .{ 10220, 114, 3802 }, .{ 10221, 3802, 114 }, .{ 10222, 3802, 16 }, .{ 10223, 3802, 1700 }, .{ 10224, 3802, 21 },
    .{ 10225, 3802, 23 }, .{ 10226, 3802, 20 }, .{ 10227, 3802, 700 }, .{ 10228, 3802, 701 }, .{ 10229, 3904, 4451 },
    .{ 10230, 3926, 4536 }, .{ 10231, 3906, 4532 }, .{ 10232, 3912, 4535 }, .{ 10233, 3908, 4533 }, .{ 10234, 3910, 4534 },
};

/// The built-in conversions of pg_conversion.dat (all in pg_catalog), for
/// object addresses, identities and descriptions.
pub const builtin_conversions = [_]struct { oid: u32, name: []const u8 }{
    .{ .oid = 4402, .name = "koi8_r_to_mic" }, .{ .oid = 4403, .name = "mic_to_koi8_r" },
    .{ .oid = 4404, .name = "iso_8859_5_to_mic" }, .{ .oid = 4405, .name = "mic_to_iso_8859_5" },
    .{ .oid = 4406, .name = "windows_1251_to_mic" }, .{ .oid = 4407, .name = "mic_to_windows_1251" },
    .{ .oid = 4408, .name = "windows_866_to_mic" }, .{ .oid = 4409, .name = "mic_to_windows_866" },
    .{ .oid = 4410, .name = "koi8_r_to_windows_1251" }, .{ .oid = 4411, .name = "windows_1251_to_koi8_r" },
    .{ .oid = 4412, .name = "koi8_r_to_windows_866" }, .{ .oid = 4413, .name = "windows_866_to_koi8_r" },
    .{ .oid = 4414, .name = "windows_866_to_windows_1251" }, .{ .oid = 4415, .name = "windows_1251_to_windows_866" },
    .{ .oid = 4416, .name = "iso_8859_5_to_koi8_r" }, .{ .oid = 4417, .name = "koi8_r_to_iso_8859_5" },
    .{ .oid = 4418, .name = "iso_8859_5_to_windows_1251" }, .{ .oid = 4419, .name = "windows_1251_to_iso_8859_5" },
    .{ .oid = 4420, .name = "iso_8859_5_to_windows_866" }, .{ .oid = 4421, .name = "windows_866_to_iso_8859_5" },
    .{ .oid = 4422, .name = "euc_cn_to_mic" }, .{ .oid = 4423, .name = "mic_to_euc_cn" },
    .{ .oid = 4424, .name = "euc_jp_to_sjis" }, .{ .oid = 4425, .name = "sjis_to_euc_jp" },
    .{ .oid = 4426, .name = "euc_jp_to_mic" }, .{ .oid = 4427, .name = "sjis_to_mic" },
    .{ .oid = 4428, .name = "mic_to_euc_jp" }, .{ .oid = 4429, .name = "mic_to_sjis" },
    .{ .oid = 4430, .name = "euc_kr_to_mic" }, .{ .oid = 4431, .name = "mic_to_euc_kr" },
    .{ .oid = 4432, .name = "euc_tw_to_big5" }, .{ .oid = 4433, .name = "big5_to_euc_tw" },
    .{ .oid = 4434, .name = "euc_tw_to_mic" }, .{ .oid = 4435, .name = "big5_to_mic" },
    .{ .oid = 4436, .name = "mic_to_euc_tw" }, .{ .oid = 4437, .name = "mic_to_big5" },
    .{ .oid = 4438, .name = "iso_8859_2_to_mic" }, .{ .oid = 4439, .name = "mic_to_iso_8859_2" },
    .{ .oid = 4440, .name = "windows_1250_to_mic" }, .{ .oid = 4441, .name = "mic_to_windows_1250" },
    .{ .oid = 4442, .name = "iso_8859_2_to_windows_1250" }, .{ .oid = 4443, .name = "windows_1250_to_iso_8859_2" },
    .{ .oid = 4444, .name = "iso_8859_1_to_mic" }, .{ .oid = 4445, .name = "mic_to_iso_8859_1" },
    .{ .oid = 4446, .name = "iso_8859_3_to_mic" }, .{ .oid = 4447, .name = "mic_to_iso_8859_3" },
    .{ .oid = 4448, .name = "iso_8859_4_to_mic" }, .{ .oid = 4449, .name = "mic_to_iso_8859_4" },
    .{ .oid = 4452, .name = "big5_to_utf8" }, .{ .oid = 4453, .name = "utf8_to_big5" },
    .{ .oid = 4454, .name = "utf8_to_koi8_r" }, .{ .oid = 4455, .name = "koi8_r_to_utf8" },
    .{ .oid = 4456, .name = "utf8_to_koi8_u" }, .{ .oid = 4457, .name = "koi8_u_to_utf8" },
    .{ .oid = 4458, .name = "utf8_to_windows_866" }, .{ .oid = 4459, .name = "windows_866_to_utf8" },
    .{ .oid = 4460, .name = "utf8_to_windows_874" }, .{ .oid = 4461, .name = "windows_874_to_utf8" },
    .{ .oid = 4462, .name = "utf8_to_windows_1250" }, .{ .oid = 4463, .name = "windows_1250_to_utf8" },
    .{ .oid = 4464, .name = "utf8_to_windows_1251" }, .{ .oid = 4465, .name = "windows_1251_to_utf8" },
    .{ .oid = 4466, .name = "utf8_to_windows_1252" }, .{ .oid = 4467, .name = "windows_1252_to_utf8" },
    .{ .oid = 4468, .name = "utf8_to_windows_1253" }, .{ .oid = 4469, .name = "windows_1253_to_utf8" },
    .{ .oid = 4470, .name = "utf8_to_windows_1254" }, .{ .oid = 4471, .name = "windows_1254_to_utf8" },
    .{ .oid = 4472, .name = "utf8_to_windows_1255" }, .{ .oid = 4473, .name = "windows_1255_to_utf8" },
    .{ .oid = 4474, .name = "utf8_to_windows_1256" }, .{ .oid = 4475, .name = "windows_1256_to_utf8" },
    .{ .oid = 4476, .name = "utf8_to_windows_1257" }, .{ .oid = 4477, .name = "windows_1257_to_utf8" },
    .{ .oid = 4478, .name = "utf8_to_windows_1258" }, .{ .oid = 4479, .name = "windows_1258_to_utf8" },
    .{ .oid = 4480, .name = "euc_cn_to_utf8" }, .{ .oid = 4481, .name = "utf8_to_euc_cn" },
    .{ .oid = 4482, .name = "euc_jp_to_utf8" }, .{ .oid = 4483, .name = "utf8_to_euc_jp" },
    .{ .oid = 4484, .name = "euc_kr_to_utf8" }, .{ .oid = 4485, .name = "utf8_to_euc_kr" },
    .{ .oid = 4486, .name = "euc_tw_to_utf8" }, .{ .oid = 4487, .name = "utf8_to_euc_tw" },
    .{ .oid = 4488, .name = "gb18030_to_utf8" }, .{ .oid = 4489, .name = "utf8_to_gb18030" },
    .{ .oid = 4490, .name = "gbk_to_utf8" }, .{ .oid = 4491, .name = "utf8_to_gbk" },
    .{ .oid = 4492, .name = "utf8_to_iso_8859_2" }, .{ .oid = 4493, .name = "iso_8859_2_to_utf8" },
    .{ .oid = 4494, .name = "utf8_to_iso_8859_3" }, .{ .oid = 4495, .name = "iso_8859_3_to_utf8" },
    .{ .oid = 4496, .name = "utf8_to_iso_8859_4" }, .{ .oid = 4497, .name = "iso_8859_4_to_utf8" },
    .{ .oid = 4498, .name = "utf8_to_iso_8859_9" }, .{ .oid = 4499, .name = "iso_8859_9_to_utf8" },
    .{ .oid = 4500, .name = "utf8_to_iso_8859_10" }, .{ .oid = 4501, .name = "iso_8859_10_to_utf8" },
    .{ .oid = 4502, .name = "utf8_to_iso_8859_13" }, .{ .oid = 4503, .name = "iso_8859_13_to_utf8" },
    .{ .oid = 4504, .name = "utf8_to_iso_8859_14" }, .{ .oid = 4505, .name = "iso_8859_14_to_utf8" },
    .{ .oid = 4506, .name = "utf8_to_iso_8859_15" }, .{ .oid = 4507, .name = "iso_8859_15_to_utf8" },
    .{ .oid = 4508, .name = "utf8_to_iso_8859_16" }, .{ .oid = 4509, .name = "iso_8859_16_to_utf8" },
    .{ .oid = 4510, .name = "utf8_to_iso_8859_5" }, .{ .oid = 4511, .name = "iso_8859_5_to_utf8" },
    .{ .oid = 4512, .name = "utf8_to_iso_8859_6" }, .{ .oid = 4513, .name = "iso_8859_6_to_utf8" },
    .{ .oid = 4514, .name = "utf8_to_iso_8859_7" }, .{ .oid = 4515, .name = "iso_8859_7_to_utf8" },
    .{ .oid = 4516, .name = "utf8_to_iso_8859_8" }, .{ .oid = 4517, .name = "iso_8859_8_to_utf8" },
    .{ .oid = 4518, .name = "iso_8859_1_to_utf8" }, .{ .oid = 4519, .name = "utf8_to_iso_8859_1" },
    .{ .oid = 4520, .name = "johab_to_utf8" }, .{ .oid = 4521, .name = "utf8_to_johab" },
    .{ .oid = 4522, .name = "sjis_to_utf8" }, .{ .oid = 4523, .name = "utf8_to_sjis" },
    .{ .oid = 4524, .name = "uhc_to_utf8" }, .{ .oid = 4525, .name = "utf8_to_uhc" },
    .{ .oid = 4526, .name = "euc_jis_2004_to_utf8" }, .{ .oid = 4527, .name = "utf8_to_euc_jis_2004" },
    .{ .oid = 4528, .name = "shift_jis_2004_to_utf8" }, .{ .oid = 4529, .name = "utf8_to_shift_jis_2004" },
    .{ .oid = 4530, .name = "euc_jis_2004_to_shift_jis_2004" }, .{ .oid = 4531, .name = "shift_jis_2004_to_euc_jis_2004" },
};

/// Implemented cataloged casts that have no separately callable function.
/// PostgreSQL bootstrap OIDs identify these shared binary-coercion paths.
pub const binary_casts = [_]struct { oid: u32, source: types.DataType, target: types.DataType }{
    .{ .oid = 10088, .source = .oid, .target = .regtype },
    .{ .oid = 10089, .source = .regtype, .target = .oid },
    .{ .oid = 10126, .source = .text, .target = .varchar },
    .{ .oid = 10129, .source = .varchar, .target = .text },
    .{ .oid = 10181, .source = .cidr, .target = .inet },
    .{ .oid = 10183, .source = .bit, .target = .varbit },
    .{ .oid = 10184, .source = .varbit, .target = .bit },
};
const pg_trigger_columns = [_]ViewColumn{ col("oid", .oid), col("tgrelid", .oid), col("tgname", .name), col("tgfoid", .oid), col("tgtype", .int2), col("tgenabled", .pg_internal_char), col("tgisinternal", .boolean), col("tgnargs", .int2), col("tgparentid", .oid),
    // B11 wave 5: constraint triggers and transition tables.
    col("tgconstrrelid", .oid), col("tgconstraint", .oid), col("tgdeferrable", .boolean), col("tginitdeferred", .boolean), col("tgoldtable", .name), col("tgnewtable", .name) };
pub const rewrite_catalog: u32 = 2618;
const pg_rewrite_columns = [_]ViewColumn{ col("oid", .oid), col("rulename", .name), col("ev_class", .oid), col("ev_type", .pg_internal_char), col("ev_enabled", .pg_internal_char), col("is_instead", .boolean) };
const pg_rules_columns = [_]ViewColumn{ col("schemaname", .name), col("tablename", .name), col("rulename", .name), col("definition", .text) };

const oid_array = types.arrayType(.oid).?;
const name_array = types.arrayType(.name).?;
const text_array = types.arrayType(.text).?;
const pg_seclabel_columns = [_]ViewColumn{
    col("objoid", .oid), col("classoid", .oid), col("objsubid", .int4), col("provider", .text), col("label", .text),
};
const pg_shseclabel_columns = [_]ViewColumn{
    col("objoid", .oid), col("classoid", .oid), col("provider", .text), col("label", .text),
};
const pg_seclabels_columns = [_]ViewColumn{
    col("objoid", .oid), col("classoid", .oid), col("objsubid", .int4), col("objtype", .text),
    col("objnamespace", .oid), col("objname", .text), col("provider", .text), col("label", .text),
};
const pg_db_role_setting_columns = [_]ViewColumn{ col("setdatabase", .oid), col("setrole", .oid), col("setconfig", text_array) };
const pg_largeobject_columns = [_]ViewColumn{ col("loid", .oid), col("pageno", .int4), col("data", .bytea) };
const pg_largeobject_metadata_columns = [_]ViewColumn{
    col("oid", .oid), col("lomowner", .oid), col("lomacl", types.arrayType(.aclitem).?),
};
const pg_subscription_columns = [_]ViewColumn{
    col("oid", .oid), col("subdbid", .oid), col("subskiplsn", .pg_lsn), col("subname", .name),
    col("subowner", .oid), col("subenabled", .boolean), col("subbinary", .boolean),
    col("substream", .pg_internal_char), col("subtwophasestate", .pg_internal_char),
    col("subdisableonerr", .boolean), col("subpasswordrequired", .boolean), col("subrunasowner", .boolean),
    col("subfailover", .boolean), col("subconninfo", .text), col("subslotname", .name),
    col("subsynccommit", .text), col("subpublications", text_array), col("suborigin", .text),
};
const pg_roles_columns = [_]ViewColumn{ col("rolname", .name), col("rolsuper", .boolean), col("rolinherit", .boolean), col("rolcreaterole", .boolean), col("rolcreatedb", .boolean), col("rolcanlogin", .boolean), col("rolreplication", .boolean), col("rolconnlimit", .int4), col("rolpassword", .text), col("rolvaliduntil", .timestamptz), col("rolbypassrls", .boolean), col("rolconfig", text_array), col("oid", .oid) };
const pg_shadow_columns = [_]ViewColumn{ col("usename", .name), col("usesysid", .oid), col("usecreatedb", .boolean), col("usesuper", .boolean), col("userepl", .boolean), col("usebypassrls", .boolean), col("passwd", .text), col("valuntil", .timestamptz), col("useconfig", text_array) };
const pg_group_columns = [_]ViewColumn{ col("groname", .name), col("grosysid", .oid), col("grolist", oid_array) };
const pg_authid_columns = [_]ViewColumn{ col("oid", .oid), col("rolname", .name), col("rolsuper", .boolean), col("rolinherit", .boolean), col("rolcreaterole", .boolean), col("rolcreatedb", .boolean), col("rolcanlogin", .boolean), col("rolreplication", .boolean), col("rolbypassrls", .boolean), col("rolconnlimit", .int4), col("rolpassword", .text), col("rolvaliduntil", .timestamptz) };
const pg_auth_members_columns = [_]ViewColumn{ col("oid", .oid), col("roleid", .oid), col("member", .oid), col("grantor", .oid), col("admin_option", .boolean), col("inherit_option", .boolean), col("set_option", .boolean) };
const pg_policy_columns = [_]ViewColumn{ col("oid", .oid), col("polname", .name), col("polrelid", .oid), col("polcmd", .pg_internal_char), col("polpermissive", .boolean), col("polroles", oid_array), col("polqual", .text), col("polwithcheck", .text) };
const pg_policies_columns = [_]ViewColumn{ col("schemaname", .name), col("tablename", .name), col("policyname", .name), col("permissive", .text), col("roles", name_array), col("cmd", .text), col("qual", .text), col("with_check", .text) };
const pg_description_columns = [_]ViewColumn{ col("objoid", .oid), col("classoid", .oid), col("objsubid", .int4), col("description", .text) };
const pg_shdescription_columns = [_]ViewColumn{ col("objoid", .oid), col("classoid", .oid), col("description", .text) };
const pg_foreign_data_wrapper_columns = [_]ViewColumn{ col("oid", .oid), col("fdwname", .name), col("fdwowner", .oid), col("fdwhandler", .oid), col("fdwvalidator", .oid), col("fdwacl", types.arrayType(.aclitem).?), col("fdwoptions", text_array) };
const pg_foreign_server_columns = [_]ViewColumn{ col("oid", .oid), col("srvname", .name), col("srvowner", .oid), col("srvfdw", .oid), col("srvtype", .text), col("srvversion", .text), col("srvacl", text_array), col("srvoptions", text_array) };
const pg_user_mapping_columns = [_]ViewColumn{ col("oid", .oid), col("umuser", .oid), col("umserver", .oid), col("umoptions", text_array) };
const pg_publication_columns = [_]ViewColumn{ col("oid", .oid), col("pubname", .name), col("pubowner", .oid), col("puballtables", .boolean), col("pubinsert", .boolean), col("pubupdate", .boolean), col("pubdelete", .boolean), col("pubtruncate", .boolean), col("pubviaroot", .boolean), col("pubgencols", .text) };
const pg_publication_rel_columns = [_]ViewColumn{
    col("oid", .oid), col("prpubid", .oid), col("prrelid", .oid), col("prqual", .text), col("prattrs", types.arrayType(.int2).?),
};
const pg_publication_namespace_columns = [_]ViewColumn{ col("oid", .oid), col("pnpubid", .oid), col("pnnspid", .oid) };
const pg_extension_columns = [_]ViewColumn{ col("oid", .oid), col("extname", .name), col("extowner", .oid), col("extnamespace", .oid), col("extrelocatable", .boolean), col("extversion", .text), col("extconfig", oid_array), col("extcondition", text_array) };
/// pg_statistic (PostgreSQL 18.7, STATISTIC_NUM_SLOTS 5).
const pg_statistic_columns = [_]ViewColumn{
    col("starelid", .oid), col("staattnum", .int2), col("stainherit", .boolean), col("stanullfrac", .float4),
    col("stawidth", .int4), col("stadistinct", .float4),
    col("stakind1", .int2), col("stakind2", .int2), col("stakind3", .int2), col("stakind4", .int2), col("stakind5", .int2),
    col("staop1", .oid), col("staop2", .oid), col("staop3", .oid), col("staop4", .oid), col("staop5", .oid),
    col("stacoll1", .oid), col("stacoll2", .oid), col("stacoll3", .oid), col("stacoll4", .oid), col("stacoll5", .oid),
    col("stanumbers1", types.arrayType(.float4).?), col("stanumbers2", types.arrayType(.float4).?), col("stanumbers3", types.arrayType(.float4).?),
    col("stanumbers4", types.arrayType(.float4).?), col("stanumbers5", types.arrayType(.float4).?),
    col("stavalues1", types.catalog_anyarray), col("stavalues2", types.catalog_anyarray), col("stavalues3", types.catalog_anyarray),
    col("stavalues4", types.catalog_anyarray), col("stavalues5", types.catalog_anyarray),
};
/// pg_statistic_ext_data.h (PostgreSQL 18.7): the statistics of an extended
/// statistics object, stxdexpr one pg_statistic row per expression. The
/// text of the three multivariate kinds is what their types print.
const pg_statistic_ext_data_columns = [_]ViewColumn{
    col("stxoid", .oid), col("stxdinherit", .boolean),
    .{ .name = "stxdndistinct", .ty = .text, .typmod = ast.pg_ndistinct_typmod },
    .{ .name = "stxddependencies", .ty = .text, .typmod = ast.pg_dependencies_typmod },
    .{ .name = "stxdmcv", .ty = .text, .typmod = ast.pg_mcv_list_typmod },
    .{ .name = "stxdexpr", .ty = types.arrayType(.record).?, .typmod = ast.pg_statistic_array_typmod },
};
/// system_views.sql's pg_stats.
const pg_stats_columns = [_]ViewColumn{
    col("schemaname", .name), col("tablename", .name), col("attname", .name), col("inherited", .boolean),
    col("null_frac", .float4), col("avg_width", .int4), col("n_distinct", .float4),
    col("most_common_vals", types.catalog_anyarray), col("most_common_freqs", types.arrayType(.float4).?),
    col("histogram_bounds", types.catalog_anyarray), col("correlation", .float4),
    col("most_common_elems", types.catalog_anyarray), col("most_common_elem_freqs", types.arrayType(.float4).?),
    col("elem_count_histogram", types.arrayType(.float4).?), col("range_length_histogram", types.catalog_anyarray),
    col("range_empty_frac", .float4), col("range_bounds_histogram", types.catalog_anyarray),
};
const pg_available_extensions_columns = [_]ViewColumn{ col("name", .name), col("default_version", .text), col("installed_version", .text), col("comment", .text) };
const available_extensions_function_columns = [_]ViewColumn{ col("name", .name), col("default_version", .text), col("comment", .text) };
const pg_sequences_columns = [_]ViewColumn{ col("schemaname", .name), col("sequencename", .name), col("sequenceowner", .name), col("data_type", .regtype), col("start_value", .int8), col("min_value", .int8), col("max_value", .int8), col("increment_by", .int8), col("cycle", .boolean), col("cache_size", .int8), col("last_value", .int8) };
const pg_tables_columns = [_]ViewColumn{ col("schemaname", .name), col("tablename", .name), col("tableowner", .name), col("tablespace", .name), col("hasindexes", .boolean), col("hasrules", .boolean), col("hastriggers", .boolean), col("rowsecurity", .boolean) };

// Monitoring views (B12 wave 7, ddl-compat): PostgreSQL 18.7's columns.
const pg_stat_activity_columns = [_]ViewColumn{
    col("datid", .oid), col("datname", .name), col("pid", .int4), col("leader_pid", .int4), col("usesysid", .oid), col("usename", .name),
    col("application_name", .text), col("client_addr", .inet), col("client_hostname", .text), col("client_port", .int4),
    col("backend_start", .timestamptz), col("xact_start", .timestamptz), col("query_start", .timestamptz), col("state_change", .timestamptz),
    col("wait_event_type", .text), col("wait_event", .text), col("state", .text), col("backend_xid", .xid), col("backend_xmin", .xid),
    col("query_id", .int8), col("query", .text), col("backend_type", .text),
};
const pg_locks_columns = [_]ViewColumn{
    col("locktype", .text), col("database", .oid), col("relation", .oid), col("page", .int4), col("tuple", .int2), col("virtualxid", .text),
    col("transactionid", .xid), col("classid", .oid), col("objid", .oid), col("objsubid", .int2), col("virtualtransaction", .text), col("pid", .int4),
    col("mode", .text), col("granted", .boolean), col("fastpath", .boolean), col("waitstart", .timestamptz),
};
const pg_stat_tables_columns = [_]ViewColumn{
    col("relid", .oid), col("schemaname", .name), col("relname", .name), col("seq_scan", .int8), col("last_seq_scan", .timestamptz),
    col("seq_tup_read", .int8), col("idx_scan", .int8), col("last_idx_scan", .timestamptz), col("idx_tup_fetch", .int8), col("n_tup_ins", .int8),
    col("n_tup_upd", .int8), col("n_tup_del", .int8), col("n_tup_hot_upd", .int8), col("n_tup_newpage_upd", .int8), col("n_live_tup", .int8),
    col("n_dead_tup", .int8), col("n_mod_since_analyze", .int8), col("n_ins_since_vacuum", .int8), col("last_vacuum", .timestamptz),
    col("last_autovacuum", .timestamptz), col("last_analyze", .timestamptz), col("last_autoanalyze", .timestamptz), col("vacuum_count", .int8),
    col("autovacuum_count", .int8), col("analyze_count", .int8), col("autoanalyze_count", .int8), col("total_vacuum_time", .float8),
    col("total_autovacuum_time", .float8), col("total_analyze_time", .float8), col("total_autoanalyze_time", .float8),
};
const pg_statio_tables_columns = [_]ViewColumn{
    col("relid", .oid), col("schemaname", .name), col("relname", .name), col("heap_blks_read", .int8), col("heap_blks_hit", .int8),
    col("idx_blks_read", .int8), col("idx_blks_hit", .int8), col("toast_blks_read", .int8), col("toast_blks_hit", .int8),
    col("tidx_blks_read", .int8), col("tidx_blks_hit", .int8),
};
const pg_stat_progress_copy_columns = [_]ViewColumn{
    col("pid", .int4), col("datid", .oid), col("datname", .name), col("relid", .oid), col("command", .text), col("type", .text),
    col("bytes_processed", .int8), col("bytes_total", .int8), col("tuples_processed", .int8), col("tuples_excluded", .int8), col("tuples_skipped", .int8),
};
const pg_stat_database_columns = [_]ViewColumn{
    col("datid", .oid), col("datname", .name), col("numbackends", .int4), col("xact_commit", .int8), col("xact_rollback", .int8),
    col("blks_read", .int8), col("blks_hit", .int8), col("tup_returned", .int8), col("tup_fetched", .int8), col("tup_inserted", .int8),
    col("tup_updated", .int8), col("tup_deleted", .int8), col("conflicts", .int8), col("temp_files", .int8), col("temp_bytes", .int8),
    col("deadlocks", .int8), col("checksum_failures", .int8), col("checksum_last_failure", .timestamptz), col("blk_read_time", .float8),
    col("blk_write_time", .float8), col("session_time", .float8), col("active_time", .float8), col("idle_in_transaction_time", .float8),
    col("sessions", .int8), col("sessions_abandoned", .int8), col("sessions_fatal", .int8), col("sessions_killed", .int8),
    col("parallel_workers_to_launch", .int8), col("parallel_workers_launched", .int8), col("stats_reset", .timestamptz),
};
const pg_stat_indexes_columns = [_]ViewColumn{
    col("relid", .oid), col("indexrelid", .oid), col("schemaname", .name), col("relname", .name), col("indexrelname", .name),
    col("idx_scan", .int8), col("last_idx_scan", .timestamptz), col("idx_tup_read", .int8), col("idx_tup_fetch", .int8),
};
const pg_statio_indexes_columns = [_]ViewColumn{
    col("relid", .oid), col("indexrelid", .oid), col("schemaname", .name), col("relname", .name), col("indexrelname", .name),
    col("idx_blks_read", .int8), col("idx_blks_hit", .int8),
};

// Server statistics (operations lane 0.5.0, activity.ServerStats): one row.
const ramsql_stat_server_columns = [_]ViewColumn{
    col("server_start", .timestamptz), col("uptime_seconds", .float8), col("connections", .int8), col("max_connections", .int8),
    col("connections_total", .int8), col("admission_rejections", .int8), col("auth_failures", .int8), col("statements", .int8),
    col("xact_commit", .int8), col("xact_rollback", .int8), col("wal_bytes", .int8), col("wal_fsyncs", .int8),
    col("wal_fsync_avg_us", .int8), col("wal_fsync_max_us", .int8), col("checkpoints", .int8), col("checkpoints_abandoned", .int8),
    col("checkpoint_last_duration_us", .int8), col("checkpoint_last_stall_us", .int8), col("memory_refusals", .int8),
};
/// One row per memory region (activity.MemoryRegion).
const ramsql_stat_memory_columns = [_]ViewColumn{
    col("datid", .oid), col("datname", .name), col("region", .text), col("used_bytes", .int8), col("capacity_bytes", .int8),
};

const regtype_array = types.arrayType(.regtype).?;
const pg_prepared_statements_columns = [_]ViewColumn{ col("name", .text), col("statement", .text), col("prepare_time", .timestamptz), col("parameter_types", regtype_array),
    col("result_types", regtype_array), col("from_sql", .boolean), col("generic_plans", .int8), col("custom_plans", .int8) };
const pg_aios_columns = [_]ViewColumn{
    col("pid", .int4), col("io_id", .int4), col("io_generation", .int8), col("state", .text), col("operation", .text),
    col("off", .int8), col("length", .int8), col("target", .text), col("handle_data_len", .int2), col("raw_result", .int4),
    col("result", .text), col("target_desc", .text), col("f_sync", .boolean), col("f_localmem", .boolean), col("f_buffered", .boolean),
};
const pg_backend_memory_contexts_columns = [_]ViewColumn{
    col("name", .text), col("ident", .text), col("type", .text), col("level", .int4), col("path", types.arrayType(.int4).?),
    col("total_bytes", .int8), col("total_nblocks", .int8), col("free_bytes", .int8), col("free_chunks", .int8), col("used_bytes", .int8),
};
const pg_shmem_allocations_columns = [_]ViewColumn{ col("name", .text), col("off", .int8), col("size", .int8), col("allocated_size", .int8) };
const pg_shmem_allocations_numa_columns = [_]ViewColumn{ col("name", .text), col("numa_node", .int4), col("size", .int8) };
const pg_cursors_columns = [_]ViewColumn{ col("name", .text), col("statement", .text), col("is_holdable", .boolean), col("is_binary", .boolean), col("is_scrollable", .boolean), col("creation_time", .timestamptz) };

const pg_settings_columns = [_]ViewColumn{
    col("name", .text), col("setting", .text), col("unit", .text), col("category", .text), col("short_desc", .text),
    col("extra_desc", .text), col("context", .text), col("vartype", .text), col("source", .text), col("min_val", .text),
    col("max_val", .text), col("enumvals", text_array), col("boot_val", .text), col("reset_val", .text),
    col("sourcefile", .text), col("sourceline", .int4), col("pending_restart", .boolean),
};

pub fn viewColumns(view: View) []const ViewColumn {
    return switch (view) {
        .pg_type => &pg_type_columns,
        .pg_enum => &pg_enum_columns,
        .pg_database => &pg_database_columns,
        .pg_namespace => &pg_namespace_columns,
        .pg_am => &pg_am_columns,
        .pg_collation => &pg_collation_columns,
        .pg_class => &pg_class_columns,
        .pg_tablespace => &pg_tablespace_columns,
        .pg_foreign_table => &pg_foreign_table_columns,
        .pg_settings => &pg_settings_columns,
        .pg_cursors => &pg_cursors_columns,
        .pg_prepared_statements => &pg_prepared_statements_columns,
        .pg_aios => &pg_aios_columns,
        .pg_backend_memory_contexts => &pg_backend_memory_contexts_columns,
        .pg_shmem_allocations => &pg_shmem_allocations_columns,
        .pg_shmem_allocations_numa => &pg_shmem_allocations_numa_columns,
        .pg_attribute => &pg_attribute_columns,
        .pg_index => &pg_index_columns,
        .pg_constraint => &pg_constraint_columns,
        .pg_depend => &pg_depend_columns,
        .pg_shdepend => &pg_shdepend_columns,
        .pg_statistic_ext => &pg_statistic_ext_columns,
        .pg_attrdef => &pg_attrdef_columns,
        .pg_sequence => &pg_sequence_columns,
        .sequence_state => &sequence_state_columns,
        .toast_chunks => &toast_chunks_columns,
        .pg_indexes => &pg_indexes_columns,
        .pg_views => &pg_views_columns,
        .pg_matviews => &pg_matviews_columns,
        .pg_inherits => &pg_inherits_columns,
        .pg_proc => &pg_proc_columns,
        .pg_init_privs => &pg_init_privs_columns,
        .pg_default_acl => &pg_default_acl_columns,
        .pg_parameter_acl => &pg_parameter_acl_columns,
        .pg_conversion => &pg_conversion_columns,
        .pg_range => &pg_range_columns,
        .pg_aggregate => &pg_aggregate_columns,
        .pg_event_trigger => &pg_event_trigger_columns,
        .pg_partitioned_table => &pg_partitioned_table_columns,
        .pg_subscription => &pg_subscription_columns,
        .pg_seclabel => &pg_seclabel_columns,
        .pg_shseclabel => &pg_shseclabel_columns,
        .pg_seclabels => &pg_seclabels_columns,
        .pg_db_role_setting => &pg_db_role_setting_columns,
        .pg_amop => &pg_amop_columns,
        .pg_amproc => &pg_amproc_columns,
        .pg_largeobject => &pg_largeobject_columns,
        .pg_largeobject_metadata => &pg_largeobject_metadata_columns,
        .pg_cast => &pg_cast_columns,
        .pg_transform => &pg_transform_columns,
        .pg_language => &pg_language_columns,
        .pg_operator => &pg_operator_columns,
        .pg_opclass => &pg_opclass_columns,
        .pg_opfamily => &pg_opfamily_columns,
        .pg_ts_parser => &pg_ts_parser_columns,
        .pg_ts_template => &pg_ts_template_columns,
        .pg_ts_dict => &pg_ts_dict_columns,
        .pg_ts_config => &pg_ts_config_columns,
        .pg_ts_config_map => &pg_ts_config_map_columns,
        .pg_trigger => &pg_trigger_columns,
        .pg_rewrite => &pg_rewrite_columns,
        .pg_rules => &pg_rules_columns,
        .pg_roles => &pg_roles_columns,
        .pg_authid => &pg_authid_columns,
        .pg_user, .pg_shadow => &pg_shadow_columns,
        .pg_group => &pg_group_columns,
        .pg_auth_members => &pg_auth_members_columns,
        .pg_policy => &pg_policy_columns,
        .pg_policies => &pg_policies_columns,
        .pg_description => &pg_description_columns,
        .pg_shdescription => &pg_shdescription_columns,
        .pg_foreign_data_wrapper => &pg_foreign_data_wrapper_columns,
        .pg_foreign_server => &pg_foreign_server_columns,
        .pg_user_mapping => &pg_user_mapping_columns,
        .pg_publication => &pg_publication_columns,
        .pg_publication_rel => &pg_publication_rel_columns,
        .pg_publication_namespace => &pg_publication_namespace_columns,
        .pg_extension => &pg_extension_columns,
        .pg_tables => &pg_tables_columns,
        .pg_sequences => &pg_sequences_columns,
        .pg_stat_activity => &pg_stat_activity_columns,
        .pg_locks => &pg_locks_columns,
        .pg_stat_all_tables, .pg_stat_user_tables => &pg_stat_tables_columns,
        .pg_statio_all_tables, .pg_statio_user_tables => &pg_statio_tables_columns,
        .pg_stat_database => &pg_stat_database_columns,
        .pg_stat_progress_copy => &pg_stat_progress_copy_columns,
        .pg_stat_all_indexes, .pg_stat_user_indexes => &pg_stat_indexes_columns,
        .pg_statio_all_indexes, .pg_statio_user_indexes => &pg_statio_indexes_columns,
        .pg_available_extensions => &pg_available_extensions_columns,
        .available_extensions_function => &available_extensions_function_columns,
        .pg_statistic => &pg_statistic_columns,
        .pg_stats => &pg_stats_columns,
        .pg_statistic_ext_data => &pg_statistic_ext_data_columns,
        .ramsql_stat_server => &ramsql_stat_server_columns,
        .ramsql_stat_memory => &ramsql_stat_memory_columns,
        else => information_schema.columnsOf(view),
    };
}

/// pg_catalog views resolve unqualified (pg_catalog is searched first);
/// information_schema views only when qualified.
pub fn findView(schema: ?[]const u8, name: []const u8) ?View {
    const catalog_views = [_]View{ .pg_type, .pg_enum, .pg_namespace, .pg_am, .pg_collation, .pg_class, .pg_settings, .pg_attribute, .pg_index, .pg_constraint, .pg_depend, .pg_statistic_ext, .pg_attrdef, .pg_sequence, .pg_indexes, .pg_views, .pg_matviews, .pg_inherits, .pg_proc, .pg_trigger, .pg_rewrite, .pg_rules,
        .pg_tablespace, .pg_foreign_table, .pg_roles, .pg_authid, .pg_auth_members, .pg_policy, .pg_policies, .pg_description, .pg_shdescription, .pg_foreign_data_wrapper, .pg_foreign_server, .pg_publication, .pg_publication_rel, .pg_publication_namespace, .pg_extension, .pg_tables,
        .pg_init_privs, .pg_cast, .pg_transform, .pg_language, .pg_operator, .pg_opclass, .pg_opfamily, .pg_ts_parser, .pg_ts_template, .pg_ts_dict, .pg_ts_config, .pg_default_acl, .pg_conversion, .pg_range, .pg_event_trigger, .pg_partitioned_table, .pg_subscription,
        .pg_seclabel, .pg_shseclabel, .pg_seclabels, .pg_db_role_setting, .pg_amop, .pg_amproc, .pg_largeobject, .pg_largeobject_metadata, .pg_parameter_acl,
        .pg_user, .pg_shadow, .pg_group, .pg_aggregate,
        .pg_cursors, .pg_prepared_statements, .pg_ts_config_map, .pg_user_mapping, .pg_sequences, .pg_shdepend,
        .pg_stat_progress_copy,
        .pg_stat_activity, .pg_locks, .pg_stat_all_tables, .pg_stat_user_tables, .pg_statio_all_tables, .pg_statio_user_tables,
        .pg_stat_database, .pg_stat_all_indexes, .pg_stat_user_indexes, .pg_statio_all_indexes, .pg_statio_user_indexes,
        .pg_available_extensions, .pg_statistic, .pg_stats, .pg_statistic_ext_data,
        .pg_aios, .pg_backend_memory_contexts, .pg_shmem_allocations, .pg_shmem_allocations_numa };
    comptime {
        for (catalog_views) |view| {
            const tag = @tagName(view);
            if (tag.len < 3 or tag[0] != 'p' or tag[1] != 'g' or tag[2] != '_') @compileError("findView's prefix check needs every pg_catalog view named pg_*");
        }
    }
    // Every relation name of every statement comes here first; a name
    // without the pg_ prefix all these views share skips the scan of
    // their names (B12 wave 7, per-statement cost).
    const pg_named = name.len >= 3 and name[0] == 'p' and name[1] == 'g' and name[2] == '_';
    const qualified = schema orelse {
        if (pg_named) for (catalog_views) |view| if (types.same(@tagName(view), name)) return view;
        return serverView(name);
    };
    if (types.same(qualified, "pg_catalog")) {
        if (!pg_named) return serverView(name);
        for (catalog_views) |view| if (types.same(@tagName(view), name)) return view;
    } else if (types.same(qualified, "information_schema")) {
        return information_schema.find(name);
    }
    return null;
}

/// The server statistics views (pg_catalog, resolved unqualified).
fn serverView(name: []const u8) ?View {
    if (name.len < 7 or (name[0] != 'r' and name[0] != 'R')) return null;
    for ([_]View{ .ramsql_stat_server, .ramsql_stat_memory }) |view| if (types.same(@tagName(view), name)) return view;
    return null;
}

/// PostgreSQL bootstrap identities for implemented pg_catalog relations.
/// These are catalog constants, unlike initdb-assigned ordinary view OIDs.
pub const bootstrap_relations = [_]struct { view: View, oid: u32 }{
    .{ .view = .pg_type, .oid = 1247 }, .{ .view = .pg_attribute, .oid = 1249 },
    .{ .view = .pg_proc, .oid = 1255 }, .{ .view = .pg_class, .oid = 1259 },
    .{ .view = .pg_cast, .oid = 2605 }, .{ .view = .pg_language, .oid = 2612 },
    .{ .view = .pg_init_privs, .oid = 3394 }, .{ .view = .pg_transform, .oid = 3576 },
    .{ .view = .pg_default_acl, .oid = 826 },
    .{ .view = .pg_parameter_acl, .oid = 6243 },
    .{ .view = .pg_conversion, .oid = 2607 },
    .{ .view = .pg_range, .oid = 3541 },
    .{ .view = .pg_aggregate, .oid = 2600 },
    .{ .view = .pg_event_trigger, .oid = 3466 },
    .{ .view = .pg_partitioned_table, .oid = 3350 },
    .{ .view = .pg_subscription, .oid = 6100 },
    .{ .view = .pg_seclabel, .oid = 3596 },
    .{ .view = .pg_shseclabel, .oid = 3592 },
    .{ .view = .pg_db_role_setting, .oid = 2964 },
    .{ .view = .pg_amop, .oid = 2602 }, .{ .view = .pg_amproc, .oid = 2603 },
    .{ .view = .pg_largeobject, .oid = 2613 }, .{ .view = .pg_largeobject_metadata, .oid = 2995 },
    .{ .view = .pg_operator, .oid = 2617 },
    .{ .view = .pg_opclass, .oid = 2616 }, .{ .view = .pg_opfamily, .oid = 2753 },
    .{ .view = .pg_ts_parser, .oid = 3601 },
    .{ .view = .pg_ts_template, .oid = 3764 },
    .{ .view = .pg_ts_dict, .oid = 3600 },
    .{ .view = .pg_ts_config, .oid = 3602 },
    .{ .view = .pg_ts_config_map, .oid = 3603 },
    .{ .view = .pg_tablespace, .oid = 1213 }, .{ .view = .pg_foreign_table, .oid = 3118 },
    .{ .view = .pg_authid, .oid = 1260 }, .{ .view = .pg_auth_members, .oid = 1261 },
    .{ .view = .pg_shdepend, .oid = 1214 },
    .{ .view = .pg_statistic, .oid = 2619 }, .{ .view = .pg_statistic_ext_data, .oid = 3429 },
    .{ .view = .pg_database, .oid = 1262 }, .{ .view = .pg_foreign_server, .oid = 1417 },
    .{ .view = .pg_user_mapping, .oid = 1418 },
    .{ .view = .pg_sequence, .oid = 2224 }, .{ .view = .pg_foreign_data_wrapper, .oid = 2328 },
    .{ .view = .pg_shdescription, .oid = 2396 }, .{ .view = .pg_am, .oid = 2601 },
    .{ .view = .pg_attrdef, .oid = attrdef_catalog }, .{ .view = .pg_constraint, .oid = constraint_catalog },
    .{ .view = .pg_depend, .oid = 2608 }, .{ .view = .pg_description, .oid = 2609 }, .{ .view = .pg_index, .oid = 2610 },
    .{ .view = .pg_inherits, .oid = 2611 }, .{ .view = .pg_namespace, .oid = 2615 },
    .{ .view = .pg_rewrite, .oid = rewrite_catalog }, .{ .view = .pg_trigger, .oid = 2620 },
    .{ .view = .pg_extension, .oid = 3079 }, .{ .view = .pg_policy, .oid = 3256 },
    .{ .view = .pg_statistic_ext, .oid = 3381 }, .{ .view = .pg_enum, .oid = 3501 },
    .{ .view = .pg_collation, .oid = 3456 }, .{ .view = .pg_publication, .oid = 6104 },
    .{ .view = .pg_publication_rel, .oid = 6106 }, .{ .view = .pg_publication_namespace, .oid = 6237 },
};

/// initdb-assigned OIDs (PostgreSQL 18.7) of system views that regclass
/// and the privilege inquiries name (heap_create_with_catalog: the view,
/// then its array and row types, as the _<view> rows above list).
pub const system_view_relations = [_]struct { view: View, oid: u32 }{
    .{ .view = .pg_shmem_allocations, .oid = 12134 }, .{ .view = .pg_shmem_allocations_numa, .oid = 12138 },
    .{ .view = .pg_backend_memory_contexts, .oid = 12142 }, .{ .view = .pg_aios, .oid = 12355 },
};

pub fn systemViewOid(view: View) ?u32 {
    for (system_view_relations) |relation| if (relation.view == view) return relation.oid;
    return null;
}

/// pg_class.reltype of a system catalog: the row types PostgreSQL fixes
/// with BKI_ROWTYPE_OID (pg_type.h etc.); the other catalogs' row types
/// get initdb-assigned OIDs, which this engine does not list (0).
pub fn bootstrapRowType(relation: u32) u32 {
    return switch (relation) {
        1247 => 71, // pg_type
        1249 => 75, // pg_attribute
        1255 => 81, // pg_proc
        1259 => 83, // pg_class
        1260 => 2842, // pg_authid
        1261 => 2843, // pg_auth_members
        1262 => 1248, // pg_database
        3592 => 4066, // pg_shseclabel
        6100 => 6101, // pg_subscription
        else => 0,
    };
}

pub fn bootstrapRelationOid(view: View) ?u32 {
    for (bootstrap_relations) |relation| {
        if (relation.view == view) return relation.oid;
    }
    return null;
}

pub fn Catalog(comptime config: types.Config) type {
    // Relation rows (tables, sequences and schemas) visible at once: one
    // row id each.
    const relation_capacity = config.tables + config.sequences + config.schemas;
    // Inline catalogs hold one attribute row for every column of every
    // table slot. With external_schema the relations are bound at run time
    // (bindRelations) and sized by the schema budget instead.
    const rows = if (config.external_schema) 1 else @max(config.tables * config.columns, relation_capacity);
    const cat_config: types.Config = .{
        .tables = 1,
        .columns = 6,
        .rows_per_table = rows,
        .name_bytes = config.name_bytes,
        .text_bytes = @max(config.name_bytes, 8),
        .integer_bits = 64,
        .tx_writes = 1,
        .external_storage = config.external_schema,
    };
    const CV = types.Values(cat_config);
    const SC = storage.Storage(cat_config);
    return struct {
        const Self = @This();
        pub const Storage = SC;
        pub const Cell = CV.Cell;

        relations: [4]SC.Table = @splat(.{}),
        databases: ?DatabaseCatalogProvider = null,

        pub fn findSystemView(self: *const Self, schema: ?[]const u8, name: []const u8) ?View {
            if (self.databases != null and types.same(schema orelse "pg_catalog", "pg_catalog") and types.same(name, "pg_database")) return .pg_database;
            return findView(schema, name);
        }

        pub fn relation(self: *Self, which: Relation) *SC.Table {
            return &self.relations[@intFromEnum(which)];
        }

        pub fn relationConst(self: *const Self, which: Relation) *const SC.Table {
            return &self.relations[@intFromEnum(which)];
        }

        fn text(value: []const u8) CV.Cell {
            var out: CV.Text = .{ .len = value.len };
            @memcpy(out.bytes[0..value.len], value);
            return .{ .text = out };
        }

        fn int(value: i64) CV.Cell {
            return .{ .integer = value };
        }

        /// One catalog version created or marked by a statement.
        pub const Change = struct { relation: Relation, version: u32 };

        /// Room for one relation's catalog rows.
        pub const max_changes = 1 + config.columns;

        /// A visible relation row: kind 'r' (table) or 'S' (sequence) and
        /// its table or sequence slot.
        pub const Found = struct { kind: u8, slot: usize };

        fn sequenceRow(slot: usize) u64 {
            return config.tables + slot + 1;
        }

        fn schemaRow(slot: usize) u64 {
            return config.tables + config.sequences + slot + 1;
        }

        /// A user schema: cat_relations row (oid, name, 'n', 0, slot).
        pub fn createSchema(self: *Self, slot: usize, oid: u32, name: []const u8, xmin: storage.TxRef, cid: u32, csn: u64, horizon: u64, out: *[max_changes]Change) Error!usize {
            const cells = [_]CV.Cell{ int(oid), text(name), text("n"), int(0), int(@intCast(slot)) };
            out[0] = .{ .relation = .relations, .version = try self.addVersion(.relations, schemaRow(slot), &cells, xmin, cid, csn, horizon) };
            return 1;
        }

        pub fn dropSchema(self: *Self, slot: usize, snap: storage.Snapshot, xmax: storage.TxRef, cid: u32, csn: u64, out: *[max_changes]Change) usize {
            const relations = self.relation(.relations);
            const version = visibleRow(relations, schemaRow(slot), snap) orelse return 0;
            mark(relations, version, xmax, cid, csn);
            out[0] = .{ .relation = .relations, .version = version };
            return 1;
        }

        /// ALTER SCHEMA RENAME after dropSchema marked the old version: the
        /// schema keeps its row, a new version of it holds the new name.
        pub fn renameSchema(self: *Self, slot: usize, oid: u32, name: []const u8, xmin: storage.TxRef, cid: u32, csn: u64, horizon: u64, out: *[max_changes]Change) Error!void {
            const relations = self.relation(.relations);
            SC.ensureVersions(relations, 1, horizon) catch return error.CatalogCapacity;
            const row = SC.findRow(relations, schemaRow(slot)) orelse return self.addRenamed(slot, oid, name, xmin, cid, csn, horizon, out);
            const cells = [_]CV.Cell{ int(oid), text(name), text("n"), int(0), int(@intCast(slot)) };
            out[0] = .{ .relation = .relations, .version = SC.createVersion(relations, .{ .row = row, .xmin = xmin, .cid = cid, .csn = csn, .older = relations.rows[row].newest }, &cells) };
        }

        /// The old version was reclaimed already (replay, no reader left).
        fn addRenamed(self: *Self, slot: usize, oid: u32, name: []const u8, xmin: storage.TxRef, cid: u32, csn: u64, horizon: u64, out: *[max_changes]Change) Error!void {
            _ = try self.createSchema(slot, oid, name, xmin, cid, csn, horizon, out);
        }

        /// The name a schema's row version holds (ALTER SCHEMA RENAME puts
        /// the old one back when it is undone).
        pub fn schemaVersionName(self: *const Self, version: u32) CV.Name {
            var row_scratch: SC.VersionRowScratch = undefined;
            const cells = SC.borrowVersionRow(self.relationConst(.relations), version, &row_scratch);
            const value = cells[1].text.slice();
            var out: CV.Name = .{};
            out.len = @min(value.len, out.bytes.len);
            @memcpy(out.bytes[0..out.len], value[0..out.len]);
            return out;
        }

        pub const SchemaFound = struct { oid: u32, slot: usize };

        /// A user schema named `name` visible to `snap`.
        pub fn findSchema(self: *const Self, name: []const u8, snap: storage.Snapshot) ?SchemaFound {
            const relations = self.relationConst(.relations);
            var row_scratch: SC.VersionRowScratch = undefined;
            for (0..relations.row_high) |row| {
                const version = SC.visibleAt(relations, row, snap) orelse continue;
                const cells = SC.borrowVersionRow(relations, version, &row_scratch);
                if (cells[2].text.bytes[0] != 'n' or !sameName(&cells[1], name)) continue;
                return .{ .oid = @intCast(cells[0].integer), .slot = @intCast(cells[4].integer) };
            }
            return null;
        }

        /// The name of user schema `oid` visible to `snap`, copied into
        /// `out` (null when there is none or it does not fit).
        pub fn schemaName(self: *const Self, oid: u32, snap: storage.Snapshot, out: []u8) ?[]const u8 {
            const relations = self.relationConst(.relations);
            var row_scratch: SC.VersionRowScratch = undefined;
            for (0..relations.row_high) |row| {
                const version = SC.visibleAt(relations, row, snap) orelse continue;
                const cells = SC.borrowVersionRow(relations, version, &row_scratch);
                if (cells[2].text.bytes[0] != 'n' or cells[0].integer != oid or cells[1] != .text) continue;
                const name = cells[1].text.slice();
                if (name.len > out.len) return null;
                @memcpy(out[0..name.len], name);
                return out[0..name.len];
            }
            return null;
        }

        /// Relation rows visible to `from` and not to `to` (or, with
        /// `changed`, whose visible version differs): a command's dropped
        /// or written relations. Schemas are kind 'n' with their OID as
        /// the slot.
        pub fn relationDiff(self: *const Self, from: storage.Snapshot, to: storage.Snapshot, changed: bool, out: *[relation_rows]Found) usize {
            const relations = self.relationConst(.relations);
            var row_scratch: SC.VersionRowScratch = undefined;
            var count: usize = 0;
            for (0..relations.row_high) |row| {
                const version = SC.visibleAt(relations, row, from) orelse continue;
                const other = SC.visibleAt(relations, row, to);
                if (other != null and !(changed and other.? != version)) continue;
                const cells = SC.borrowVersionRow(relations, version, &row_scratch);
                const kind = cells[2].text.bytes[0];
                out[count] = .{ .kind = kind, .slot = @intCast(if (kind == 'n') cells[0].integer else cells[4].integer) };
                count += 1;
            }
            return count;
        }

        /// Every user schema visible to `snap`, in catalog row order.
        pub fn visibleSchemas(self: *const Self, snap: storage.Snapshot, out: *[relation_rows]SchemaFound) usize {
            const relations = self.relationConst(.relations);
            var row_scratch: SC.VersionRowScratch = undefined;
            var count: usize = 0;
            for (0..relations.row_high) |row| {
                const version = SC.visibleAt(relations, row, snap) orelse continue;
                const cells = SC.borrowVersionRow(relations, version, &row_scratch);
                if (cells[2].text.bytes[0] != 'n') continue;
                out[count] = .{ .oid = @intCast(cells[0].integer), .slot = @intCast(cells[4].integer) };
                count += 1;
            }
            return count;
        }

        /// A live transaction other than the snapshot's own with an
        /// uncommitted relation row in namespace `namespace`.
        pub fn namespaceCreator(self: *const Self, namespace: u32, snap: storage.Snapshot) ?u16 {
            const relations = self.relationConst(.relations);
            var row_scratch: SC.VersionRowScratch = undefined;
            for (relations.versions[0..relations.version_high], 0..) |*version, index| {
                if (version.rowLink() == 0 or version.xmin_csn != 0 or snap.own(version.xmin)) continue;
                if (version.xmax.epoch != 0) continue;
                const cells = SC.borrowVersionRow(relations, index, &row_scratch);
                if (cells[3] == .integer and cells[3].integer == namespace and cells[2].text.bytes[0] != 'n') return version.xmin.slot;
            }
            return null;
        }

        /// cat_relations (relkind S) and cat_sequences rows for a sequence slot.
        pub fn createSequence(self: *Self, slot: usize, seq: anytype, xmin: storage.TxRef, cid: u32, csn: u64, horizon: u64, out: *[max_changes]Change) Error!usize {
            var count: usize = 0;
            errdefer for (out[0..count]) |change| SC.reclaimVersion(self.relation(change.relation), change.version);
            const oid: i64 = seq.oid;
            const relation_cells = [_]CV.Cell{ int(oid), text(seq.name.slice()), text("S"), int(seq.namespace), int(@intCast(slot)) };
            out[count] = .{ .relation = .relations, .version = try self.addVersion(.relations, sequenceRow(slot), &relation_cells, xmin, cid, csn, horizon) };
            count += 1;
            const spec = seq.spec;
            const cells = [_]CV.Cell{ int(oid), int(spec.start), int(spec.increment), int(spec.max), int(spec.min), .{ .boolean = spec.cycle } };
            out[count] = .{ .relation = .sequences, .version = try self.addVersion(.sequences, slot + 1, &cells, xmin, cid, csn, horizon) };
            count += 1;
            return count;
        }

        pub fn dropSequence(self: *Self, slot: usize, snap: storage.Snapshot, xmax: storage.TxRef, cid: u32, csn: u64, out: *[max_changes]Change) usize {
            var count: usize = 0;
            const relations = self.relation(.relations);
            if (visibleRow(relations, sequenceRow(slot), snap)) |version| {
                mark(relations, version, xmax, cid, csn);
                out[count] = .{ .relation = .relations, .version = version };
                count += 1;
            }
            const sequences = self.relation(.sequences);
            if (visibleRow(sequences, slot + 1, snap)) |version| {
                mark(sequences, version, xmax, cid, csn);
                out[count] = .{ .relation = .sequences, .version = version };
                count += 1;
            }
            return count;
        }

        /// Relations (tables, sequences, schemas) one snapshot can see.
        pub const relation_rows = relation_capacity;

        /// Whether sequence slot `slot`'s relation row is visible to
        /// `snap` (one hashed row probe; pg_get_sequence_data).
        pub fn sequenceVisible(self: *const Self, slot: usize, snap: storage.Snapshot) bool {
            return visibleRow(self.relationConst(.relations), sequenceRow(slot), snap) != null;
        }

        /// The schema of sequence slot `slot` as `snap` sees it (null: not
        /// visible).
        pub fn sequenceNamespace(self: *const Self, slot: usize, snap: storage.Snapshot) ?u32 {
            const relations = self.relationConst(.relations);
            const version = visibleRow(relations, sequenceRow(slot), snap) orelse return null;
            var row_scratch: SC.VersionRowScratch = undefined;
            const cells = SC.borrowVersionRow(relations, version, &row_scratch);
            return @intCast(cells[3].integer);
        }

        /// Every relation (table or sequence) visible to `snap`, in
        /// catalog row order. Schemas are listed by visibleSchemas.
        pub fn visibleRelations(self: *const Self, snap: storage.Snapshot, out: *[relation_rows]Found) usize {
            const relations = self.relationConst(.relations);
            var row_scratch: SC.VersionRowScratch = undefined;
            var count: usize = 0;
            for (0..relations.row_high) |row| {
                const version = SC.visibleAt(relations, row, snap) orelse continue;
                const cells = SC.borrowVersionRow(relations, version, &row_scratch);
                if (cells[2].text.bytes[0] == 'n') continue;
                out[count] = .{ .kind = cells[2].text.bytes[0], .slot = @intCast(cells[4].integer) };
                count += 1;
            }
            return count;
        }

        /// Any relation (table or sequence) named `name` in the public
        /// schema (the default search_path) visible to `snap`.
        pub fn find(self: *const Self, name: []const u8, snap: storage.Snapshot) ?Found {
            return self.findIn(public_namespace, name, snap);
        }

        /// A table or sequence named `name` in schema `namespace`.
        pub fn findIn(self: *const Self, namespace: u32, name: []const u8, snap: storage.Snapshot) ?Found {
            const relations = self.relationConst(.relations);
            var row_scratch: SC.VersionRowScratch = undefined;
            for (0..relations.row_high) |row| {
                const version = SC.visibleAt(relations, row, snap) orelse continue;
                const cells = SC.borrowVersionRow(relations, version, &row_scratch);
                if (cells[2].text.bytes[0] == 'n' or cells[3].integer != namespace) continue;
                if (sameName(&cells[1], name)) return .{ .kind = cells[2].text.bytes[0], .slot = @intCast(cells[4].integer) };
            }
            return null;
        }

        fn addVersion(self: *Self, which: Relation, rowid: u64, cells: []const CV.Cell, xmin: storage.TxRef, cid: u32, csn: u64, horizon: u64) Error!u32 {
            const table = self.relation(which);
            SC.ensureVersions(table, 1, horizon) catch return error.CatalogCapacity;
            SC.ensureRowSlot(table, horizon) catch return error.CatalogCapacity;
            if (SC.findRow(table, rowid) != null) _ = SC.vacuum(table, horizon);
            if (SC.findRow(table, rowid) != null) return error.CatalogCapacity;
            const slot = SC.allocRow(table, rowid);
            return SC.createVersion(table, .{ .row = slot, .xmin = xmin, .cid = cid, .csn = csn }, cells);
        }

        /// Writes cat_relations and cat_attributes rows for a table slot.
        /// `csn` 0 leaves them uncommitted (owned by xmin); replay passes the
        /// record's csn. On error every version created here is freed.
        pub fn create(self: *Self, slot: usize, table: anytype, xmin: storage.TxRef, cid: u32, csn: u64, horizon: u64, out: *[max_changes]Change) Error!usize {
            var count: usize = 0;
            errdefer for (out[0..count]) |change| SC.reclaimVersion(self.relation(change.relation), change.version);
            const oid: i64 = table.oid;
            const kind = [1]u8{table.relkind};
            const relation_cells = [_]CV.Cell{ int(oid), text(table.name.slice()), text(&kind), int(table.namespace), int(@intCast(slot)) };
            out[count] = .{ .relation = .relations, .version = try self.addVersion(.relations, slot + 1, &relation_cells, xmin, cid, csn, horizon) };
            count += 1;
            for (table.columns[0..table.column_count], 0..) |*column, index| {
                const cells = [_]CV.Cell{ int(oid), int(@intCast(index + 1)), text(column.name.slice()), int(types.typeOid(column.data_type)), .{ .boolean = column.not_null }, .{ .boolean = column.primary_key } };
                out[count] = .{ .relation = .attributes, .version = try self.addVersion(.attributes, slot * config.columns + index + 1, &cells, xmin, cid, csn, horizon) };
                count += 1;
            }
            return count;
        }

        fn visibleRow(table: *const SC.Table, rowid: u64, snap: storage.Snapshot) ?u32 {
            const slot = SC.findRow(table, rowid) orelse return null;
            return SC.visibleAt(table, slot, snap);
        }

        /// Marks a table slot's visible catalog rows deleted by xmax.
        pub fn drop(self: *Self, slot: usize, column_count: usize, snap: storage.Snapshot, xmax: storage.TxRef, cid: u32, csn: u64, out: *[max_changes]Change) usize {
            var count: usize = 0;
            const relations = self.relation(.relations);
            if (visibleRow(relations, slot + 1, snap)) |version| {
                mark(relations, version, xmax, cid, csn);
                out[count] = .{ .relation = .relations, .version = version };
                count += 1;
            }
            const attributes = self.relation(.attributes);
            for (0..column_count) |index| {
                if (visibleRow(attributes, slot * config.columns + index + 1, snap)) |version| {
                    mark(attributes, version, xmax, cid, csn);
                    out[count] = .{ .relation = .attributes, .version = version };
                    count += 1;
                }
            }
            return count;
        }

        fn mark(table: *SC.Table, version: u32, xmax: storage.TxRef, cid: u32, csn: u64) void {
            table.versions[version].xmax = xmax;
            table.versions[version].xmax_cid = cid;
            table.versions[version].xmax_csn = csn;
        }

        fn sameName(cell: *const CV.Cell, name: []const u8) bool {
            return cell.* == .text and types.same(cell.text.slice(), name);
        }

        /// Table slot whose relation row named `name` is visible to `snap`.
        pub fn lookup(self: *const Self, name: []const u8, snap: storage.Snapshot) ?usize {
            const found = self.find(name, snap) orelse return null;
            return if (found.kind == 'r' or found.kind == 'm' or found.kind == 'p' or found.kind == 'v') found.slot else null;
        }

        /// A live transaction other than the snapshot's own that has an
        /// uncommitted relation row with this name.
        pub fn creator(self: *const Self, name: []const u8, snap: storage.Snapshot) ?u16 {
            return self.creatorIn(null, name, snap);
        }

        pub fn creatorIn(self: *const Self, namespace: ?u32, name: []const u8, snap: storage.Snapshot) ?u16 {
            const relations = self.relationConst(.relations);
            for (relations.versions[0..relations.version_high], 0..) |*version, index| {
                if (version.rowLink() == 0 or version.xmin_csn != 0 or snap.own(version.xmin)) continue;
                if (version.xmax.epoch != 0) continue;
                var temporary: CV.Cell = undefined;
                if (!sameName(SC.borrowVersionCell(relations, index, 1, &temporary), name)) continue;
                if (namespace) |requested| {
                    if (SC.borrowVersionCell(relations, index, 3, &temporary).integer != requested) continue;
                }
                return version.xmin.slot;
            }
            return null;
        }

        /// Column definitions of a slot as cat_attributes holds them.
        pub fn attributeCount(self: *const Self, slot: usize, snap: storage.Snapshot) usize {
            const attributes = self.relationConst(.attributes);
            var count: usize = 0;
            for (0..config.columns) |index| {
                if (visibleRow(attributes, slot * config.columns + index + 1, snap) != null) count += 1;
            }
            return count;
        }

        pub fn stamp(self: *Self, change: Change, csn: u64, creation: bool) void {
            const version = &self.relation(change.relation).versions[change.version];
            if (creation) version.xmin_csn = csn else version.xmax_csn = csn;
        }

        /// Undoes one change of an aborting (sub)transaction.
        pub fn undo(self: *Self, change: Change, creation: bool) void {
            const table = self.relation(change.relation);
            if (creation) {
                SC.reclaimVersion(table, change.version);
            } else {
                table.versions[change.version].xmax = .{};
                table.versions[change.version].xmax_cid = 0;
                table.versions[change.version].xmax_csn = 0;
            }
        }

        /// Reclaims dead catalog versions at the horizon.
        pub fn vacuum(self: *Self, horizon: u64) usize {
            var freed: usize = 0;
            for (&self.relations) |*table| freed += SC.vacuum(table, horizon);
            return freed;
        }

        /// Live (committed or pending) catalog versions, for leak checks.
        pub fn versions(self: *const Self) usize {
            var count: usize = 0;
            for (&self.relations) |*table| count += table.version_used;
            return count;
        }

        pub fn pending(self: *const Self) usize {
            var count: usize = 0;
            for (&self.relations) |*table| count += SC.stats(table).pending;
            return count;
        }

        // ---- runtime-bound relations (Config.external_schema) --------------

        /// Row capacity of each catalog relation: cat_relations holds a row
        /// per table, sequence and schema; cat_attributes one per column
        /// of every table definition (the copy an ALTER builds and dropped
        /// tables until reclaimed included); cat_sequences one per sequence.
        /// Each relation keeps two versions per row (an update or a drop in
        /// flight) and vacuums at the horizon when they are used up.
        /// Schema memory for `tables` tables with `columns` columns in all
        /// and `view_bytes` bytes of stored view text in all.
        pub const Budget = struct { tables: usize, columns: usize, view_bytes: usize = 0 };

        pub fn relationRows(budget: Budget, which: Relation) usize {
            return switch (which) {
                .relations => @max(1, @min(budget.tables, config.tables) + config.sequences + config.schemas),
                .attributes => @max(1, budget.columns),
                .attrdef => 1,
                .sequences => @max(1, config.sequences),
            };
        }

        const relation_parts = 4;

        fn appendPart(cursor: *usize, comptime T: type, count: usize) Error!usize {
            const aligned = math.add(usize, cursor.*, @alignOf(T) - 1) catch return error.InvalidParameterValue;
            const offset = aligned & ~(@as(usize, @alignOf(T)) - 1);
            const size = math.mul(usize, count, @sizeOf(T)) catch return error.InvalidParameterValue;
            cursor.* = math.add(usize, offset, size) catch return error.InvalidParameterValue;
            return offset;
        }

        fn view(comptime T: type, bytes: []u8, offset: usize, count: usize) []T {
            return @as([*]T, @ptrCast(@alignCast(bytes.ptr + offset)))[0..count];
        }

        const Layout = struct { offsets: [4][relation_parts]usize, rows: [4]usize, slots: [4][2]usize, bytes: usize };

        fn layout(budget: Budget, base: usize) Error!Layout {
            var out: Layout = undefined;
            var cursor = base;
            for (0..4) |which| {
                const count = relationRows(budget, @enumFromInt(which));
                if (count > 0x3fffffff) return error.InvalidParameterValue;
                const version_count = 2 * count;
                out.rows[which] = count;
                out.slots[which] = .{ try storage.HashLoad.half.slotsFor(count), try storage.HashLoad.half.slotsFor(version_count) };
                out.offsets[which][0] = try appendPart(&cursor, SC.RowSlot, count);
                out.offsets[which][1] = try appendPart(&cursor, SC.Version, version_count);
                out.offsets[which][2] = try appendPart(&cursor, u32, out.slots[which][0]);
                out.offsets[which][3] = try appendPart(&cursor, u32, out.slots[which][1]);
            }
            out.bytes = cursor - base;
            return out;
        }

        /// Bytes bindRelations takes for `budget` (from a 16-byte aligned start).
        pub fn relationBytes(budget: Budget) Error!usize {
            if (comptime !config.external_schema) return 0;
            return (try layout(budget, 0)).bytes;
        }

        /// Binds the four catalog relations to the front of `bytes` (fresh
        /// catalog only; returns the bytes used). Inline catalogs bind none.
        pub fn bindRelations(self: *Self, bytes: []u8, budget: Budget) Error!usize {
            if (comptime !config.external_schema) return 0;
            for (&self.relations) |*table| if (table.version_used != 0 or table.row_used != 0) return error.InvalidParameterValue;
            const plan = try layout(budget, @intFromPtr(bytes.ptr));
            if (bytes.len < plan.bytes) return error.WorkspaceCapacity;
            const base = @intFromPtr(bytes.ptr);
            for (&self.relations, 0..) |*table, which| {
                const offsets = plan.offsets[which];
                const count = plan.rows[which];
                const backing: SC.Backing = .{
                    .rows = view(SC.RowSlot, bytes, offsets[0] - base, count),
                    .versions = view(SC.Version, bytes, offsets[1] - base, 2 * count),
                    .row_index = view(u32, bytes, offsets[2] - base, plan.slots[which][0]),
                    .key_index = view(u32, bytes, offsets[3] - base, plan.slots[which][1]),
                };
                if (!backing.valid()) return error.InvalidParameterValue;
                SC.bindBacking(table, backing);
                @memset(table.row_index, 0);
                @memset(table.key_index, 0);
            }
            return plan.bytes;
        }

        /// Whether `source`'s rows fit this catalog's bound relations.
        pub fn copyFits(self: *const Self, source: *const Self) bool {
            if (comptime !config.external_schema) return true;
            for (&self.relations, &source.relations) |*into, *from| {
                if (into.rows.len < from.row_high or into.versions.len < from.version_high or into.row_index.len == 0) return false;
            }
            return true;
        }

        /// A copy of `source` in this catalog's own memory (checked with
        /// copyFits for runtime-bound relations).
        pub fn copyFrom(self: *Self, source: *const Self) void {
            if (comptime !config.external_schema) {
                self.* = source.*;
                return;
            }
            self.databases = source.databases;
            for (&self.relations, &source.relations) |*into, *from| {
                into.live = from.live;
                into.pending_create = from.pending_create;
                into.pending_drop = from.pending_drop;
                into.dead_csn = from.dead_csn;
                SC.copyTable(into, from);
            }
        }

        /// Bytes of the bound relations' storage (diagnostics).
        pub fn boundBytes(self: *const Self) usize {
            if (comptime !config.external_schema) return 0;
            var bytes: usize = 0;
            for (&self.relations) |*table| bytes += table.rows.len * @sizeOf(SC.RowSlot) + table.versions.len * @sizeOf(SC.Version) +
                (table.row_index.len + table.key_index.len) * @sizeOf(u32);
            return bytes;
        }

    };
}
