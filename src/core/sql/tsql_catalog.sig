//! SQL Server's catalog over the engine's (Layer 0, tsql lane): the sys and
//! INFORMATION_SCHEMA views as EF Core's scaffolding, SSMS-style scripts and
//! drivers read them. Each is the text of a derived table over pg_catalog,
//! written where the statement names the view, so they are always what the
//! tables are and cost nothing until used.
//!
//! Schema `public` is shown as `dbo`; what the dialect keeps for itself
//! (schema sys, `$ci` indexes) is not shown. A column the engine has no
//! answer for is absent, so reading it is SQL Server's error 207 and not an
//! invented value.
const std = @import("std");
const tsql_types = @import("tsql_types.sig");

const Entry = struct { name: []const u8, text: []const u8 };

/// The derived table `sys.<name>` stands for, null for a view not offered.
pub fn view(name: []const u8) ?[]const u8 {
    for (views) |entry| if (std.mem.eql(u8, entry.name, name)) return entry.text;
    return null;
}

/// The derived table `INFORMATION_SCHEMA.<name>` stands for.
pub fn information(name: []const u8) ?[]const u8 {
    for (information_views) |entry| if (std.mem.eql(u8, entry.name, name)) return entry.text;
    return null;
}

fn id(comptime column: []const u8) []const u8 {
    return "CAST(CAST(" ++ column ++ " AS bigint) AS integer)";
}

fn txt(comptime column: []const u8) []const u8 {
    return "CAST(" ++ column ++ " AS text)";
}

/// Relations scripts may see, in namespace alias `n`.
const user_schema = "n.nspname NOT LIKE 'pg\\_%' AND n.nspname NOT IN ('information_schema', 'sys')";
const temp_or_user = "(" ++ user_schema ++ " OR n.oid = pg_my_temp_schema())";
const schema_name = "CASE n.nspname WHEN 'public' THEN 'dbo' ELSE CAST(n.nspname AS text) END";
const class_join = "pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace";
const never = "CAST(NULL AS timestamp(3))";
const collation = "'SQL_Latin1_General_CP1_CI_AS'";

/// sys.types' rows (tsql_types.rows) as VALUES.
const type_rows = blk: {
    @setEvalBranchQuota(100000);
    var text: []const u8 = "";
    for (tsql_types.rows, 0..) |row, index| {
        text = text ++ (if (index == 0) "" else ", ") ++ std.fmt.comptimePrint("('{s}', {d}, {d}, {d}, {d}, {d}, {s})", .{
            row.name, row.system, row.user, row.length, row.precision, row.scale, if (row.collation) collation else "NULL",
        });
    }
    break :blk text;
};

const types = "(SELECT v.name, CAST(v.s AS smallint) AS system_type_id, CAST(v.u AS integer) AS user_type_id, 4 AS schema_id, CAST(NULL AS integer) AS principal_id, " ++
    "CAST(v.l AS smallint) AS max_length, CAST(v.p AS smallint) AS precision, CAST(v.c AS smallint) AS scale, CAST(v.k AS text) AS collation_name, (v.name <> 'timestamp') AS is_nullable, " ++
    "false AS is_user_defined, false AS is_assembly_type, 0 AS default_object_id, 0 AS rule_object_id, false AS is_table_type FROM (VALUES " ++ type_rows ++ ") AS v (name, s, u, l, p, c, k))";

/// A type's SQL Server name: a `sys` domain's own, else by the engine's type.
const type_name = "CASE WHEN tn.nspname = 'sys' AND t.typtype = 'd' THEN CASE split_part(CAST(t.typname AS text), '(', 1) WHEN 'rowversion' THEN 'timestamp' ELSE split_part(CAST(t.typname AS text), '(', 1) END " ++
    "ELSE CASE CAST(t.typname AS text) WHEN 'bool' THEN 'bit' WHEN 'int2' THEN 'smallint' WHEN 'int4' THEN 'int' WHEN 'int8' THEN 'bigint' WHEN 'numeric' THEN 'decimal' WHEN 'float8' THEN 'float' " ++
    "WHEN 'float4' THEN 'real' WHEN 'date' THEN 'date' WHEN 'time' THEN 'time' WHEN 'timestamp' THEN 'datetime2' WHEN 'timestamptz' THEN 'datetimeoffset' WHEN 'bpchar' THEN 'nchar' " ++
    "WHEN 'bytea' THEN 'varbinary' WHEN 'uuid' THEN 'uniqueidentifier' WHEN 'xml' THEN 'xml' ELSE 'nvarchar' END END";

/// The declared length, -1 for (max): in a `sys` domain's name, else in the
/// modifier.
const type_size = "CASE WHEN tn.nspname = 'sys' AND CAST(t.typname AS text) LIKE '%(%' THEN CAST(rtrim(split_part(CAST(t.typname AS text), '(', 2), ')') AS integer) " ++
    "WHEN t.typname IN ('varchar', 'bpchar') AND a.atttypmod > 4 THEN a.atttypmod - 4 ELSE -1 END";

/// Every column with its type's parts: s size, m modifier, y type name.
const raw_columns = "(SELECT c.oid AS rel, c.relkind AS rk, a.attname, a.attnum, a.attnotnull, a.attidentity, a.attgenerated, a.atthasdef, a.attcollation, a.atttypmod AS m, " ++
    type_name ++ " AS y, " ++ type_size ++ " AS s FROM " ++ class_join ++ " JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped " ++
    "JOIN pg_catalog.pg_type t ON t.oid = a.atttypid JOIN pg_catalog.pg_namespace tn ON tn.oid = t.typnamespace WHERE c.relkind IN ('r', 'v', 'p') AND " ++ temp_or_user ++ ")";

const time_scale = "CASE WHEN r.m IN (-1, 6) THEN 7 ELSE r.m END";

const columns = "(SELECT " ++ id("r.rel") ++ " AS object_id, " ++ txt("r.attname") ++ " AS name, CAST(r.attnum AS integer) AS column_id, ty.system_type_id, ty.user_type_id, " ++
    "CAST(CASE WHEN r.y IN ('nvarchar', 'nchar') THEN CASE WHEN r.s = -1 THEN -1 ELSE r.s * 2 END WHEN r.y IN ('varchar', 'char', 'varbinary', 'binary') THEN r.s " ++
    "WHEN r.y = 'decimal' AND r.m <> -1 THEN CASE WHEN ((r.m - 4) >> 16) <= 9 THEN 5 WHEN ((r.m - 4) >> 16) <= 19 THEN 9 WHEN ((r.m - 4) >> 16) <= 28 THEN 13 ELSE 17 END ELSE ty.max_length END AS smallint) AS max_length, " ++
    "CAST(CASE r.y WHEN 'decimal' THEN CASE WHEN r.m = -1 THEN 38 ELSE (r.m - 4) >> 16 END WHEN 'datetime2' THEN 20 + " ++ time_scale ++ " WHEN 'datetimeoffset' THEN 27 + " ++ time_scale ++
    " WHEN 'time' THEN 9 + " ++ time_scale ++ " ELSE ty.precision END AS smallint) AS precision, " ++
    "CAST(CASE WHEN r.y = 'decimal' THEN CASE WHEN r.m = -1 THEN 10 ELSE (r.m - 4) & 65535 END WHEN r.y IN ('datetime2', 'datetimeoffset', 'time') THEN " ++ time_scale ++ " ELSE ty.scale END AS smallint) AS scale, " ++
    "CASE WHEN ty.collation_name IS NOT NULL THEN CASE WHEN r.attcollation = 950 THEN 'Latin1_General_BIN2' ELSE ty.collation_name END END AS collation_name, " ++
    "NOT r.attnotnull AS is_nullable, false AS is_ansi_padded, false AS is_rowguidcol, (CAST(r.attidentity AS text) <> '') AS is_identity, (CAST(r.attgenerated AS text) <> '') AS is_computed, " ++
    "false AS is_filestream, false AS is_replicated, false AS is_xml_document, 0 AS xml_collection_id, " ++
    "CASE WHEN r.atthasdef AND CAST(r.attgenerated AS text) = '' THEN " ++ id("d.oid") ++ " ELSE 0 END AS default_object_id, 0 AS rule_object_id, false AS is_sparse, false AS is_column_set, " ++
    "CAST(0 AS smallint) AS generated_always_type, 'NOT_APPLICABLE' AS generated_always_type_desc, false AS is_hidden, false AS is_masked, CAST(NULL AS integer) AS encryption_type, CAST(NULL AS integer) AS graph_type FROM " ++ raw_columns ++
    " r JOIN " ++ types ++ " ty ON ty.name = r.y LEFT JOIN pg_catalog.pg_attrdef d ON d.adrelid = r.rel AND d.adnum = r.attnum)";

const schemas = "(SELECT CASE n.nspname WHEN 'public' THEN 'dbo' ELSE CAST(n.nspname AS text) END AS name, CASE n.nspname WHEN 'sys' THEN 4 ELSE " ++ id("n.oid") ++
    " END AS schema_id, 1 AS principal_id FROM pg_catalog.pg_namespace n WHERE n.nspname NOT LIKE 'pg\\_%' AND n.nspname <> 'information_schema')";

/// A stored procedure's row (sys.tsql_modules).
const module_schema = "(SELECT " ++ id("_n.oid") ++ " FROM pg_catalog.pg_namespace _n WHERE _n.nspname = m.schema_name)";

/// name, object_id, schema_id, parent_object_id, type, type_desc of every
/// object, constraints included.
const object_rows = "SELECT " ++ txt("c.relname") ++ " AS name, " ++ id("c.oid") ++ " AS object_id, " ++ id("n.oid") ++ " AS schema_id, 0 AS parent_object_id, " ++
    "CASE CAST(c.relkind AS text) WHEN 'v' THEN 'V' WHEN 'S' THEN 'SO' ELSE 'U' END AS type, CASE CAST(c.relkind AS text) WHEN 'v' THEN 'VIEW' WHEN 'S' THEN 'SEQUENCE_OBJECT' ELSE 'USER_TABLE' END AS type_desc, " ++
    never ++ " AS create_date FROM " ++ class_join ++ " WHERE c.relkind IN ('r', 'v', 'p', 'S') AND " ++ user_schema ++ " AND NOT (c.relkind = 'S' AND EXISTS (SELECT 1 FROM pg_catalog.pg_depend _d WHERE _d.objid = c.oid AND _d.deptype = 'i')) " ++
    "UNION ALL SELECT " ++ txt("k.conname") ++ ", " ++ id("k.oid") ++ ", " ++ id("n.oid") ++ ", " ++ id("k.conrelid") ++ ", CASE CAST(k.contype AS text) WHEN 'p' THEN 'PK' WHEN 'u' THEN 'UQ' WHEN 'f' THEN 'F' ELSE 'C' END, " ++
    "CASE CAST(k.contype AS text) WHEN 'p' THEN 'PRIMARY_KEY_CONSTRAINT' WHEN 'u' THEN 'UNIQUE_CONSTRAINT' WHEN 'f' THEN 'FOREIGN_KEY_CONSTRAINT' ELSE 'CHECK_CONSTRAINT' END, " ++ never ++
    " FROM pg_catalog.pg_constraint k JOIN pg_catalog.pg_namespace n ON n.oid = k.connamespace WHERE k.contype IN ('p', 'u', 'f', 'c') AND k.conrelid <> 0 AND " ++ user_schema ++
    " UNION ALL SELECT d.name, d.object_id, d.schema_id, d.parent_object_id, 'D', 'DEFAULT_CONSTRAINT', " ++ never ++ " FROM " ++ default_constraints ++ " d " ++
    "UNION ALL SELECT m.name, m.id, " ++ module_schema ++ ", 0, 'P', 'SQL_STORED_PROCEDURE', m.created FROM sys.tsql_modules m WHERE m.kind = 'P'";

const objects = "(SELECT o.name, o.object_id, CAST(NULL AS integer) AS principal_id, o.schema_id, o.parent_object_id, o.type, o.type_desc, o.create_date, o.create_date AS modify_date, false AS is_ms_shipped, false AS is_published, false AS is_schema_published FROM (" ++ object_rows ++ ") o)";

const tables = "(SELECT " ++ txt("c.relname") ++ " AS name, " ++ id("c.oid") ++ " AS object_id, CAST(NULL AS integer) AS principal_id, " ++ id("n.oid") ++ " AS schema_id, 0 AS parent_object_id, 'U' AS type, 'USER_TABLE' AS type_desc, " ++
    never ++ " AS create_date, " ++ never ++ " AS modify_date, false AS is_ms_shipped, CAST(c.relnatts AS integer) AS max_column_id_used, false AS is_replicated, false AS is_filetable, false AS is_external, false AS is_node, false AS is_edge, " ++
    "false AS is_memory_optimized, CAST(0 AS smallint) AS durability, 'SCHEMA_AND_DATA' AS durability_desc, CAST(0 AS smallint) AS temporal_type, 'NON_TEMPORAL_TABLE' AS temporal_type_desc, CAST(NULL AS integer) AS history_table_id, CAST(0 AS smallint) AS lock_escalation, " ++
    "CAST(NULL AS integer) AS history_retention_period, CAST(NULL AS integer) AS history_retention_period_unit, 0 AS lob_data_space_id FROM " ++ class_join ++ " WHERE c.relkind IN ('r', 'p') AND " ++ temp_or_user ++ ")";

const views_view = "(SELECT " ++ txt("c.relname") ++ " AS name, " ++ id("c.oid") ++ " AS object_id, CAST(NULL AS integer) AS principal_id, " ++ id("n.oid") ++ " AS schema_id, 0 AS parent_object_id, 'V' AS type, 'VIEW' AS type_desc, " ++
    never ++ " AS create_date, " ++ never ++ " AS modify_date, false AS is_ms_shipped, false AS with_check_option FROM " ++ class_join ++ " WHERE c.relkind = 'v' AND " ++ user_schema ++ ")";

const procedures = "(SELECT m.name, m.id AS object_id, CAST(NULL AS integer) AS principal_id, " ++ module_schema ++ " AS schema_id, 0 AS parent_object_id, 'P' AS type, 'SQL_STORED_PROCEDURE' AS type_desc, m.created AS create_date, m.created AS modify_date, false AS is_ms_shipped " ++
    "FROM sys.tsql_modules m WHERE m.kind = 'P')";

const sql_modules = "(SELECT CASE m.kind WHEN 'P' THEN m.id ELSE (SELECT " ++ id("c.oid") ++ " FROM " ++ class_join ++ " WHERE c.relkind = 'v' AND n.nspname = m.schema_name AND lower(CAST(c.relname AS text)) = lower(m.name)) END AS object_id, m.definition, true AS uses_ansi_nulls, true AS uses_quoted_identifier, false AS is_schema_bound FROM sys.tsql_modules m)";

const default_constraints = "(SELECT COALESCE(k.name, 'DF__' || CAST(c.relname AS text) || '__' || CAST(a.attname AS text)) AS name, " ++ id("d.oid") ++ " AS object_id, CAST(NULL AS integer) AS principal_id, " ++ id("n.oid") ++ " AS schema_id, " ++ id("c.oid") ++
    " AS parent_object_id, 'D' AS type, 'DEFAULT_CONSTRAINT' AS type_desc, false AS is_ms_shipped, CAST(a.attnum AS integer) AS parent_column_id, COALESCE(k.definition, '(' || pg_get_expr(d.adbin, d.adrelid) || ')') AS definition, (k.name IS NULL) AS is_system_named FROM " ++
    class_join ++ " JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped AND CAST(a.attgenerated AS text) = '' JOIN pg_catalog.pg_attrdef d ON d.adrelid = c.oid AND d.adnum = a.attnum " ++
    "LEFT JOIN sys.tsql_defaults k ON k.table_id = c.oid AND k.column_name = CAST(a.attname AS text) WHERE " ++ temp_or_user ++ ")";

const computed_columns = "(SELECT _c.*, pg_get_expr(_d.adbin, _d.adrelid) AS definition, true AS uses_database_collation, true AS is_persisted FROM " ++ columns ++
    " _c JOIN pg_catalog.pg_attrdef _d ON " ++ id("_d.adrelid") ++ " = _c.object_id AND CAST(_d.adnum AS integer) = _c.column_id WHERE _c.is_computed)";

const identity_columns = "(SELECT _c.*, CAST(_s.seqstart AS bigint) AS seed_value, CAST(_s.seqincrement AS bigint) AS increment_value, pg_sequence_last_value(_s.seqrelid) AS last_value, false AS is_not_for_replication FROM " ++ columns ++
    " _c JOIN pg_catalog.pg_depend _d ON _d.deptype = 'i' AND " ++ id("_d.refobjid") ++ " = _c.object_id AND _d.refobjsubid = _c.column_id JOIN pg_catalog.pg_sequence _s ON _s.seqrelid = _d.objid WHERE _c.is_identity)";

const visible_index = "ic.relname NOT LIKE '%$ci'";
const index_join = "pg_catalog.pg_index i JOIN pg_catalog.pg_class ic ON ic.oid = i.indexrelid JOIN pg_catalog.pg_class c ON c.oid = i.indrelid JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace";

const indexes = "(SELECT " ++ id("c.oid") ++ " AS object_id, " ++ txt("ic.relname") ++ " AS name, " ++ id("ic.oid") ++ " AS index_id, CASE WHEN i.indisprimary THEN 1 ELSE 2 END AS type, CASE WHEN i.indisprimary THEN 'CLUSTERED' ELSE 'NONCLUSTERED' END AS type_desc, " ++
    "i.indisunique AS is_unique, 1 AS data_space_id, false AS ignore_dup_key, i.indisprimary AS is_primary_key, EXISTS (SELECT 1 FROM pg_catalog.pg_constraint k WHERE k.conindid = i.indexrelid AND k.contype = 'u') AS is_unique_constraint, " ++
    "CAST(0 AS smallint) AS fill_factor, false AS is_padded, false AS is_disabled, false AS is_hypothetical, true AS allow_row_locks, true AS allow_page_locks, (i.indpred IS NOT NULL) AS has_filter, " ++
    "CASE WHEN i.indpred IS NOT NULL THEN pg_get_expr(i.indpred, i.indrelid) END AS filter_definition, false AS auto_created FROM " ++ index_join ++ " WHERE " ++ visible_index ++ " AND " ++ temp_or_user ++ ")";

const index_columns = "(SELECT " ++ id("i.indrelid") ++ " AS object_id, " ++ id("i.indexrelid") ++ " AS index_id, CAST(u.o AS integer) AS index_column_id, CAST(u.k AS integer) AS column_id, " ++
    "CAST(CASE WHEN u.o <= i.indnkeyatts THEN u.o ELSE 0 END AS smallint) AS key_ordinal, CAST(0 AS smallint) AS partition_ordinal, " ++
    "(u.o <= i.indnkeyatts AND (CAST((string_to_array(CAST(i.indoption AS text), ' '))[CAST(u.o AS integer)] AS integer) & 1) = 1) AS is_descending_key, (u.o > i.indnkeyatts) AS is_included_column FROM " ++ index_join ++
    " CROSS JOIN LATERAL unnest(string_to_array(CAST(i.indkey AS text), ' ')) WITH ORDINALITY AS u (k, o) WHERE " ++ visible_index ++ " AND " ++ temp_or_user ++ ")";

const constraint_head = "SELECT " ++ txt("k.conname") ++ " AS name, " ++ id("k.oid") ++ " AS object_id, CAST(NULL AS integer) AS principal_id, " ++ id("n.oid") ++ " AS schema_id, " ++ id("k.conrelid") ++ " AS parent_object_id, false AS is_ms_shipped, ";
const constraint_from = " FROM pg_catalog.pg_constraint k JOIN pg_catalog.pg_namespace n ON n.oid = k.connamespace WHERE k.conrelid <> 0 AND " ++ user_schema ++ " AND k.contype ";

const key_constraints = "(" ++ constraint_head ++ "CASE CAST(k.contype AS text) WHEN 'p' THEN 'PK' ELSE 'UQ' END AS type, CASE CAST(k.contype AS text) WHEN 'p' THEN 'PRIMARY_KEY_CONSTRAINT' ELSE 'UNIQUE_CONSTRAINT' END AS type_desc, " ++
    id("k.conindid") ++ " AS unique_index_id, false AS is_system_named" ++ constraint_from ++ "IN ('p', 'u'))";

const check_constraints = "(" ++ constraint_head ++ "'C' AS type, 'CHECK_CONSTRAINT' AS type_desc, 0 AS parent_column_id, substr(pg_get_constraintdef(k.oid), 7) AS definition, NOT k.convalidated AS is_not_trusted, false AS is_disabled, false AS is_not_for_replication, false AS is_system_named" ++
    constraint_from ++ "= 'c')";

fn action(comptime column: []const u8, comptime words: bool) []const u8 {
    return if (words)
        "CASE CAST(" ++ column ++ " AS text) WHEN 'c' THEN 'CASCADE' WHEN 'n' THEN 'SET_NULL' WHEN 'd' THEN 'SET_DEFAULT' ELSE 'NO_ACTION' END"
    else
        "CAST(CASE CAST(" ++ column ++ " AS text) WHEN 'c' THEN 1 WHEN 'n' THEN 2 WHEN 'd' THEN 3 ELSE 0 END AS smallint)";
}

const foreign_keys = "(" ++ constraint_head ++ "'F' AS type, 'FOREIGN_KEY_CONSTRAINT' AS type_desc, " ++ id("k.confrelid") ++ " AS referenced_object_id, " ++ id("k.conindid") ++ " AS key_index_id, false AS is_disabled, false AS is_not_for_replication, NOT k.convalidated AS is_not_trusted, " ++
    action("k.confdeltype", false) ++ " AS delete_referential_action, " ++ action("k.confdeltype", true) ++ " AS delete_referential_action_desc, " ++ action("k.confupdtype", false) ++ " AS update_referential_action, " ++ action("k.confupdtype", true) ++
    " AS update_referential_action_desc, false AS is_system_named" ++ constraint_from ++ "= 'f')";

const foreign_key_columns = "(SELECT " ++ id("k.oid") ++ " AS constraint_object_id, CAST(u.o AS integer) AS constraint_column_id, " ++ id("k.conrelid") ++ " AS parent_object_id, CAST(u.a AS integer) AS parent_column_id, " ++ id("k.confrelid") ++
    " AS referenced_object_id, CAST(u.b AS integer) AS referenced_column_id FROM pg_catalog.pg_constraint k JOIN pg_catalog.pg_namespace n ON n.oid = k.connamespace CROSS JOIN LATERAL unnest(k.conkey, k.confkey) WITH ORDINALITY AS u (a, b, o) WHERE k.contype = 'f' AND " ++ user_schema ++ ")";

const sequences = "(SELECT " ++ txt("c.relname") ++ " AS name, " ++ id("c.oid") ++ " AS object_id, CAST(NULL AS integer) AS principal_id, " ++ id("n.oid") ++ " AS schema_id, 0 AS parent_object_id, 'SO' AS type, 'SEQUENCE_OBJECT' AS type_desc, false AS is_ms_shipped, " ++
    "s.seqstart AS start_value, s.seqincrement AS increment, s.seqmin AS minimum_value, s.seqmax AS maximum_value, s.seqcycle AS is_cycling, (s.seqcache > 1) AS is_cached, CAST(s.seqcache AS integer) AS cache_size, " ++
    "CAST(CASE s.seqtypid WHEN 21 THEN 52 WHEN 23 THEN 56 ELSE 127 END AS smallint) AS system_type_id, CASE s.seqtypid WHEN 21 THEN 52 WHEN 23 THEN 56 ELSE 127 END AS user_type_id, CAST(CASE s.seqtypid WHEN 21 THEN 5 WHEN 23 THEN 10 ELSE 19 END AS smallint) AS precision, CAST(0 AS smallint) AS scale, " ++
    "COALESCE(pg_sequence_last_value(c.oid), s.seqstart) AS current_value, false AS is_exhausted FROM " ++ class_join ++ " JOIN pg_catalog.pg_sequence s ON s.seqrelid = c.oid WHERE " ++ user_schema ++
    " AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend _d WHERE _d.objid = c.oid AND _d.deptype = 'i'))";

const extended_properties = "(SELECT CAST(1 AS smallint) AS class, 'OBJECT_OR_COLUMN' AS class_desc, " ++ id("e.objoid") ++ " AS major_id, CAST(e.objsubid AS integer) AS minor_id, 'MS_Description' AS name, e.description AS value FROM pg_catalog.pg_description e WHERE e.classoid = 1259)";

const triggers = "(SELECT " ++ txt("g.tgname") ++ " AS name, " ++ id("g.oid") ++ " AS object_id, CAST(1 AS smallint) AS parent_class, " ++ id("g.tgrelid") ++ " AS parent_id, 'TR' AS type, 'SQL_TRIGGER' AS type_desc, false AS is_ms_shipped, (CAST(g.tgenabled AS text) = 'D') AS is_disabled, false AS is_instead_of_trigger " ++
    "FROM pg_catalog.pg_trigger g JOIN pg_catalog.pg_class c ON c.oid = g.tgrelid JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE NOT g.tgisinternal AND g.tgname NOT LIKE 'tsql\\_row\\_%' AND " ++ user_schema ++ ")";

/// The one a TDS login reaches, under the name the login knows it by: a
/// cluster lists it as postgres.
const databases = "(SELECT " ++ txt("current_database()") ++ " AS name, 5 AS database_id, CAST(NULL AS integer) AS source_database_id, " ++ never ++ " AS create_date, CAST(160 AS smallint) AS compatibility_level, " ++ collation ++
    " AS collation_name, CAST(0 AS smallint) AS user_access, 'MULTI_USER' AS user_access_desc, false AS is_read_only, false AS is_auto_close_on, CAST(0 AS smallint) AS state, 'ONLINE' AS state_desc, false AS is_in_standby, " ++
    "CAST(1 AS smallint) AS snapshot_isolation_state, 'ON' AS snapshot_isolation_state_desc, true AS is_read_committed_snapshot_on, false AS is_fulltext_enabled, false AS is_encrypted FROM pg_catalog.pg_database d WHERE d.datname = current_database() OR " ++
    "(d.datname = 'postgres' AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_database o WHERE o.datname = current_database())))";

const partitions = "(SELECT i.object_id, i.index_id, 1 AS partition_number, CAST(GREATEST(c.reltuples, 0) AS bigint) AS rows, CAST(0 AS smallint) AS data_compression, 'NONE' AS data_compression_desc FROM (SELECT object_id, CASE type WHEN 1 THEN 1 ELSE index_id END AS index_id FROM " ++ indexes ++
    " _i) i JOIN pg_catalog.pg_class c ON " ++ id("c.oid") ++ " = i.object_id)";

const principals = "(SELECT " ++ txt("r.rolname") ++ " AS name, " ++ id("r.oid") ++ " AS principal_id, CASE WHEN r.rolcanlogin THEN 'S' ELSE 'R' END AS type, CASE WHEN r.rolcanlogin THEN 'SQL_USER' ELSE 'DATABASE_ROLE' END AS type_desc, 'dbo' AS default_schema_name, false AS is_fixed_role FROM pg_catalog.pg_roles r)";

/// Views of things there are none of here, with the columns joins need.
const no_periods = "(SELECT CAST(NULL AS text) AS name, 0 AS object_id, 0 AS period_type, 0 AS start_column_id, 0 AS end_column_id WHERE false)";
const no_parameters = "(SELECT 0 AS object_id, CAST(NULL AS text) AS name, 0 AS parameter_id, 0 AS system_type_id, 0 AS user_type_id, 0 AS max_length, false AS is_output WHERE false)";
const no_synonyms = "(SELECT CAST(NULL AS text) AS name, 0 AS object_id, 0 AS schema_id, CAST(NULL AS text) AS base_object_name WHERE false)";
const no_table_types = "(SELECT CAST(NULL AS text) AS name, 0 AS user_type_id, 0 AS schema_id, 0 AS type_table_object_id WHERE false)";

const views = [_]Entry{
    .{ .name = "types", .text = types },                             .{ .name = "columns", .text = columns },
    .{ .name = "all_columns", .text = columns },                     .{ .name = "schemas", .text = schemas },
    .{ .name = "objects", .text = objects },                         .{ .name = "all_objects", .text = objects },
    .{ .name = "tables", .text = tables },                           .{ .name = "views", .text = views_view },
    .{ .name = "all_views", .text = views_view },                    .{ .name = "procedures", .text = procedures },
    .{ .name = "sql_modules", .text = sql_modules },                 .{ .name = "all_sql_modules", .text = sql_modules },
    .{ .name = "default_constraints", .text = default_constraints }, .{ .name = "computed_columns", .text = computed_columns },
    .{ .name = "identity_columns", .text = identity_columns },       .{ .name = "indexes", .text = indexes },
    .{ .name = "index_columns", .text = index_columns },             .{ .name = "key_constraints", .text = key_constraints },
    .{ .name = "check_constraints", .text = check_constraints },     .{ .name = "foreign_keys", .text = foreign_keys },
    .{ .name = "foreign_key_columns", .text = foreign_key_columns }, .{ .name = "sequences", .text = sequences },
    .{ .name = "extended_properties", .text = extended_properties }, .{ .name = "triggers", .text = triggers },
    .{ .name = "databases", .text = databases },                     .{ .name = "partitions", .text = partitions },
    .{ .name = "database_principals", .text = principals },          .{ .name = "periods", .text = no_periods },
    .{ .name = "parameters", .text = no_parameters },                .{ .name = "synonyms", .text = no_synonyms },
    .{ .name = "table_types", .text = no_table_types },
};

// ---- INFORMATION_SCHEMA ------------------------------------------------------

const info_name = "current_database() AS \"TABLE_CATALOG\", " ++ schema_name ++ " AS \"TABLE_SCHEMA\", " ++ txt("c.relname") ++ " AS \"TABLE_NAME\"";

const info_tables = "(SELECT " ++ info_name ++ ", CASE CAST(c.relkind AS text) WHEN 'v' THEN 'VIEW' ELSE 'BASE TABLE' END AS \"TABLE_TYPE\" FROM " ++ class_join ++ " WHERE c.relkind IN ('r', 'p', 'v') AND " ++ user_schema ++ ")";

const info_views = "(SELECT " ++ info_name ++ ", (SELECT m.definition FROM sys.tsql_modules m WHERE m.kind = 'V' AND m.schema_name = n.nspname AND lower(m.name) = lower(CAST(c.relname AS text))) AS \"VIEW_DEFINITION\", 'NONE' AS \"CHECK_OPTION\", 'NO' AS \"IS_UPDATABLE\" FROM " ++ class_join ++
    " WHERE c.relkind = 'v' AND " ++ user_schema ++ ")";

const info_columns = "(SELECT " ++ info_name ++ ", _c.name AS \"COLUMN_NAME\", _c.column_id AS \"ORDINAL_POSITION\", _k.definition AS \"COLUMN_DEFAULT\", CASE WHEN _c.is_nullable THEN 'YES' ELSE 'NO' END AS \"IS_NULLABLE\", _t.name AS \"DATA_TYPE\", " ++
    "CASE WHEN _t.name IN ('nvarchar', 'nchar') THEN CASE WHEN _c.max_length = -1 THEN -1 ELSE _c.max_length / 2 END WHEN _t.name IN ('varchar', 'char', 'varbinary', 'binary') THEN CAST(_c.max_length AS integer) END AS \"CHARACTER_MAXIMUM_LENGTH\", " ++
    "CASE WHEN _t.name IN ('nvarchar', 'nchar', 'varchar', 'char', 'varbinary', 'binary') THEN CAST(_c.max_length AS integer) END AS \"CHARACTER_OCTET_LENGTH\", " ++
    "CASE WHEN _t.name IN ('tinyint', 'smallint', 'int', 'bigint', 'decimal', 'numeric', 'money', 'smallmoney', 'float', 'real') THEN _c.precision END AS \"NUMERIC_PRECISION\", " ++
    "CAST(CASE WHEN _t.name IN ('tinyint', 'smallint', 'int', 'bigint', 'decimal', 'numeric', 'money', 'smallmoney') THEN 10 WHEN _t.name IN ('float', 'real') THEN 2 END AS smallint) AS \"NUMERIC_PRECISION_RADIX\", " ++
    "CASE WHEN _t.name IN ('tinyint', 'smallint', 'int', 'bigint', 'decimal', 'numeric', 'money', 'smallmoney') THEN CAST(_c.scale AS integer) END AS \"NUMERIC_SCALE\", " ++
    "CASE WHEN _t.name IN ('date', 'time', 'datetime', 'datetime2', 'smalldatetime', 'datetimeoffset') THEN _c.scale END AS \"DATETIME_PRECISION\", CASE WHEN _t.name IN ('nvarchar', 'nchar') THEN 'UNICODE' WHEN _t.name IN ('varchar', 'char') THEN 'iso_1' END AS \"CHARACTER_SET_NAME\", " ++
    "_c.collation_name AS \"COLLATION_NAME\", CAST(NULL AS text) AS \"DOMAIN_NAME\" FROM " ++ class_join ++ " JOIN " ++ columns ++ " _c ON _c.object_id = " ++ id("c.oid") ++ " JOIN " ++ types ++ " _t ON _t.user_type_id = _c.user_type_id LEFT JOIN " ++ default_constraints ++
    " _k ON _k.parent_object_id = _c.object_id AND _k.parent_column_id = _c.column_id WHERE " ++ user_schema ++ ")";

const constraint_name = "current_database() AS \"CONSTRAINT_CATALOG\", " ++ schema_name ++ " AS \"CONSTRAINT_SCHEMA\", " ++ txt("k.conname") ++ " AS \"CONSTRAINT_NAME\"";
const constraint_tables = " FROM pg_catalog.pg_constraint k JOIN pg_catalog.pg_class c ON c.oid = k.conrelid JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace";

const info_constraints = "(SELECT " ++ constraint_name ++ ", " ++ info_name ++ ", CASE CAST(k.contype AS text) WHEN 'p' THEN 'PRIMARY KEY' WHEN 'u' THEN 'UNIQUE' WHEN 'f' THEN 'FOREIGN KEY' ELSE 'CHECK' END AS \"CONSTRAINT_TYPE\", 'NO' AS \"IS_DEFERRABLE\", 'NO' AS \"INITIALLY_DEFERRED\"" ++
    constraint_tables ++ " WHERE k.contype IN ('p', 'u', 'f', 'c') AND " ++ user_schema ++ ")";

const info_keys = "(SELECT " ++ constraint_name ++ ", " ++ info_name ++ ", " ++ txt("a.attname") ++ " AS \"COLUMN_NAME\", CAST(u.o AS integer) AS \"ORDINAL_POSITION\"" ++ constraint_tables ++
    " CROSS JOIN LATERAL unnest(k.conkey) WITH ORDINALITY AS u (a, o) JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum = u.a WHERE k.contype IN ('p', 'u', 'f') AND " ++ user_schema ++ ")";

const info_usage = "(SELECT " ++ info_name ++ ", " ++ txt("a.attname") ++ " AS \"COLUMN_NAME\", " ++ constraint_name ++ constraint_tables ++
    " CROSS JOIN LATERAL unnest(k.conkey) AS u (a) JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum = u.a WHERE k.contype IN ('p', 'u', 'f', 'c') AND " ++ user_schema ++ ")";

const info_references = "(SELECT " ++ constraint_name ++ ", current_database() AS \"UNIQUE_CONSTRAINT_CATALOG\", CASE un.nspname WHEN 'public' THEN 'dbo' ELSE CAST(un.nspname AS text) END AS \"UNIQUE_CONSTRAINT_SCHEMA\", " ++ txt("ui.relname") ++ " AS \"UNIQUE_CONSTRAINT_NAME\", 'SIMPLE' AS \"MATCH_OPTION\", replace(" ++
    action("k.confupdtype", true) ++ ", '_', ' ') AS \"UPDATE_RULE\", replace(" ++ action("k.confdeltype", true) ++ ", '_', ' ') AS \"DELETE_RULE\"" ++ constraint_tables ++
    " JOIN pg_catalog.pg_class ui ON ui.oid = k.conindid JOIN pg_catalog.pg_namespace un ON un.oid = ui.relnamespace WHERE k.contype = 'f' AND " ++ user_schema ++ ")";

const info_checks = "(SELECT " ++ constraint_name ++ ", substr(pg_get_constraintdef(k.oid), 7) AS \"CHECK_CLAUSE\"" ++ constraint_tables ++ " WHERE k.contype = 'c' AND " ++ user_schema ++ ")";

const info_schemata = "(SELECT current_database() AS \"CATALOG_NAME\", _s.name AS \"SCHEMA_NAME\", 'dbo' AS \"SCHEMA_OWNER\", 'iso_1' AS \"DEFAULT_CHARACTER_SET_NAME\" FROM " ++ schemas ++ " _s)";

const info_routines = "(SELECT current_database() AS \"SPECIFIC_CATALOG\", CASE m.schema_name WHEN 'public' THEN 'dbo' ELSE m.schema_name END AS \"SPECIFIC_SCHEMA\", m.name AS \"SPECIFIC_NAME\", current_database() AS \"ROUTINE_CATALOG\", CASE m.schema_name WHEN 'public' THEN 'dbo' ELSE m.schema_name END AS \"ROUTINE_SCHEMA\", " ++
    "m.name AS \"ROUTINE_NAME\", 'PROCEDURE' AS \"ROUTINE_TYPE\", m.definition AS \"ROUTINE_DEFINITION\", m.created AS \"CREATED\" FROM sys.tsql_modules m WHERE m.kind = 'P')";

const information_views = [_]Entry{
    .{ .name = "tables", .text = info_tables },                             .{ .name = "views", .text = info_views },
    .{ .name = "columns", .text = info_columns },                           .{ .name = "table_constraints", .text = info_constraints },
    .{ .name = "key_column_usage", .text = info_keys },                     .{ .name = "constraint_column_usage", .text = info_usage },
    .{ .name = "referential_constraints", .text = info_references },        .{ .name = "check_constraints", .text = info_checks },
    .{ .name = "schemata", .text = info_schemata },                         .{ .name = "routines", .text = info_routines },
};

// ---- the catalog procedures drivers call --------------------------------------

/// A driver's catalog procedure as T-SQL over the views above; its
/// parameters are variables of the names it gives them.
pub const Procedure = struct { name: []const u8, parameters: []const []const u8, body: []const u8 };

const odbc_type = "CASE t.name WHEN 'bit' THEN -7 WHEN 'tinyint' THEN -6 WHEN 'smallint' THEN 5 WHEN 'int' THEN 4 WHEN 'bigint' THEN -5 WHEN 'decimal' THEN 3 WHEN 'numeric' THEN 2 WHEN 'money' THEN 3 WHEN 'smallmoney' THEN 3 WHEN 'float' THEN 6 WHEN 'real' THEN 7 " ++
    "WHEN 'char' THEN 1 WHEN 'varchar' THEN 12 WHEN 'nchar' THEN -8 WHEN 'nvarchar' THEN -9 WHEN 'binary' THEN -2 WHEN 'timestamp' THEN -2 WHEN 'varbinary' THEN -3 WHEN 'uniqueidentifier' THEN -11 WHEN 'xml' THEN -152 WHEN 'date' THEN -9 WHEN 'time' THEN -9 WHEN 'datetime2' THEN -9 WHEN 'datetimeoffset' THEN -9 ELSE 11 END";

const columns_body = "SELECT DB_NAME() AS TABLE_QUALIFIER, SCHEMA_NAME(o.schema_id) AS TABLE_OWNER, o.name AS TABLE_NAME, c.name AS COLUMN_NAME, CAST(" ++ odbc_type ++ " AS smallint) AS DATA_TYPE, " ++
    "t.name + CASE WHEN c.is_identity = 1 THEN ' identity' ELSE '' END AS TYPE_NAME, CASE WHEN t.name IN ('nvarchar', 'nchar') AND c.max_length > 0 THEN c.max_length / 2 WHEN c.max_length = -1 THEN 0 WHEN t.name IN ('varchar', 'char', 'varbinary', 'binary') THEN c.max_length ELSE CAST(c.precision AS int) END AS [PRECISION], " ++
    "CASE WHEN c.max_length = -1 THEN 0 ELSE CAST(c.max_length AS int) END AS LENGTH, CASE WHEN t.name IN ('nvarchar', 'nchar', 'varchar', 'char', 'varbinary', 'binary', 'float', 'real', 'bit', 'uniqueidentifier', 'xml') THEN NULL ELSE c.scale END AS SCALE, " ++
    "CAST(CASE WHEN t.name IN ('tinyint', 'smallint', 'int', 'bigint', 'decimal', 'numeric', 'money', 'smallmoney', 'float', 'real') THEN 10 END AS smallint) AS RADIX, CAST(CASE WHEN c.is_nullable = 1 THEN 1 ELSE 0 END AS smallint) AS NULLABLE, CAST(NULL AS varchar(254)) AS REMARKS, d.definition AS COLUMN_DEF, " ++
    "CAST(" ++ odbc_type ++ " AS smallint) AS SQL_DATA_TYPE, CAST(NULL AS smallint) AS SQL_DATETIME_SUB, CASE WHEN t.name IN ('nvarchar', 'nchar', 'varchar', 'char', 'varbinary', 'binary') AND c.max_length > 0 THEN CAST(c.max_length AS int) END AS CHAR_OCTET_LENGTH, c.column_id AS ORDINAL_POSITION, CASE WHEN c.is_nullable = 1 THEN 'YES' ELSE 'NO' END AS IS_NULLABLE, " ++
    "CAST(0 AS tinyint) AS SS_DATA_TYPE, c.is_sparse AS SS_IS_SPARSE, c.is_column_set AS SS_IS_COLUMN_SET, c.is_computed AS SS_IS_COMPUTED, c.is_identity AS SS_IS_IDENTITY, CAST(NULL AS nvarchar(128)) AS SS_UDT_CATALOG_NAME, CAST(NULL AS nvarchar(128)) AS SS_UDT_SCHEMA_NAME, CAST(NULL AS nvarchar(128)) AS SS_UDT_ASSEMBLY_TYPE_NAME, " ++
    "CAST(NULL AS nvarchar(128)) AS SS_XML_SCHEMACOLLECTION_CATALOG_NAME, CAST(NULL AS nvarchar(128)) AS SS_XML_SCHEMACOLLECTION_SCHEMA_NAME, CAST(NULL AS nvarchar(128)) AS SS_XML_SCHEMACOLLECTION_NAME " ++
    "FROM sys.objects o JOIN sys.columns c ON c.object_id = o.object_id JOIN sys.types t ON t.user_type_id = c.user_type_id LEFT JOIN sys.default_constraints d ON d.parent_object_id = c.object_id AND d.parent_column_id = c.column_id " ++
    "WHERE (@table_name IS NULL OR o.name LIKE @table_name) AND (@table_owner IS NULL OR SCHEMA_NAME(o.schema_id) LIKE @table_owner) AND (@column_name IS NULL OR c.name LIKE @column_name) ORDER BY TABLE_OWNER, TABLE_NAME, ORDINAL_POSITION";

const columns_parameters = &[_][]const u8{ "table_name", "table_owner", "table_qualifier", "column_name", "NameScope", "ODBCVer", "fUsePattern" };

const foreign_body = "SELECT DB_NAME() AS PKTABLE_QUALIFIER, SCHEMA_NAME(p.schema_id) AS PKTABLE_OWNER, p.name AS PKTABLE_NAME, pc.name AS PKCOLUMN_NAME, DB_NAME() AS FKTABLE_QUALIFIER, SCHEMA_NAME(t.schema_id) AS FKTABLE_OWNER, t.name AS FKTABLE_NAME, tc.name AS FKCOLUMN_NAME, " ++
    "CAST(k.constraint_column_id AS smallint) AS KEY_SEQ, CAST(CASE f.update_referential_action WHEN 1 THEN 0 WHEN 0 THEN 1 ELSE f.update_referential_action END AS smallint) AS UPDATE_RULE, CAST(CASE f.delete_referential_action WHEN 1 THEN 0 WHEN 0 THEN 1 ELSE f.delete_referential_action END AS smallint) AS DELETE_RULE, " ++
    "f.name AS FK_NAME, (SELECT i.name FROM sys.indexes i WHERE i.object_id = p.object_id AND i.is_primary_key = 1) AS PK_NAME, CAST(7 AS smallint) AS DEFERRABILITY FROM sys.foreign_keys f JOIN sys.foreign_key_columns k ON k.constraint_object_id = f.object_id JOIN sys.tables t ON t.object_id = f.parent_object_id JOIN sys.tables p ON p.object_id = f.referenced_object_id " ++
    "JOIN sys.columns tc ON tc.object_id = t.object_id AND tc.column_id = k.parent_column_id JOIN sys.columns pc ON pc.object_id = p.object_id AND pc.column_id = k.referenced_column_id WHERE (@pktable_name IS NULL OR p.name = @pktable_name) AND (@pktable_owner IS NULL OR SCHEMA_NAME(p.schema_id) = @pktable_owner) " ++
    "AND (@fktable_name IS NULL OR t.name = @fktable_name) AND (@fktable_owner IS NULL OR SCHEMA_NAME(t.schema_id) = @fktable_owner) ORDER BY FKTABLE_OWNER, FKTABLE_NAME, FK_NAME, KEY_SEQ";

/// What SqlBulkCopy asks for: each column's collation in COLMETADATA's bytes
/// (tds_wire.sig, `collation`), NULL for a column without one.
const collations_body = "SELECT column_id AS colid, name, CASE WHEN collation_name IS NOT NULL THEN CAST(0x0904D00034 AS binary(5)) END AS tds_collation_100, collation_name AS collation_100 FROM sys.all_columns WHERE object_id = OBJECT_ID(@object) ORDER BY column_id";

/// What sp_datatype_info says of each type, as ODBC 3 names them (SQL Server
/// 2022's own answers). ODBC's SQLGetTypeInfo asks for them as it connects.
const OdbcType = struct {
    name: []const u8,
    kind: i16,
    precision: i32,
    prefix: ?[]const u8 = null,
    suffix: ?[]const u8 = null,
    create: ?[]const u8 = null,
    nullable: i16 = 1,
    cased: i16 = 0,
    search: i16,
    unsigned: ?i16 = null,
    money: i16 = 0,
    identity: ?i16 = null,
    low: ?i16 = null,
    high: ?i16 = null,
    sql: ?i16 = null,
    subcode: ?i16 = null,
    radix: ?i32 = null,
    user: i16 = 0,
};
const odbc_types = [_]OdbcType{
    .{ .name = "datetimeoffset", .kind = -155, .precision = 34, .prefix = "'", .suffix = "'", .create = "scale", .search = 3, .low = 0, .high = 7, .subcode = 0 },
    .{ .name = "time", .kind = -154, .precision = 16, .prefix = "'", .suffix = "'", .create = "scale", .search = 3, .low = 0, .high = 7, .subcode = 0 },
    .{ .name = "xml", .kind = -152, .precision = 0, .prefix = "N'", .suffix = "'", .cased = 1, .search = 0 },
    .{ .name = "uniqueidentifier", .kind = -11, .precision = 36, .prefix = "'", .suffix = "'", .search = 2 },
    .{ .name = "ntext", .kind = -10, .precision = 1073741823, .prefix = "N'", .suffix = "'", .search = 1 },
    .{ .name = "nvarchar", .kind = -9, .precision = 4000, .prefix = "N'", .suffix = "'", .create = "max length", .search = 3 },
    .{ .name = "sysname", .kind = -9, .precision = 128, .prefix = "N'", .suffix = "'", .nullable = 0, .search = 3, .user = 18 },
    .{ .name = "nchar", .kind = -8, .precision = 4000, .prefix = "N'", .suffix = "'", .create = "length", .search = 3 },
    .{ .name = "bit", .kind = -7, .precision = 1, .search = 2, .low = 0, .high = 0, .user = 16 },
    .{ .name = "tinyint", .kind = -6, .precision = 3, .search = 2, .unsigned = 1, .identity = 0, .low = 0, .high = 0, .radix = 10, .user = 5 },
    .{ .name = "tinyint identity", .kind = -6, .precision = 3, .nullable = 0, .search = 2, .unsigned = 1, .identity = 1, .low = 0, .high = 0, .radix = 10, .user = 5 },
    .{ .name = "bigint", .kind = -5, .precision = 19, .search = 2, .unsigned = 0, .identity = 0, .low = 0, .high = 0, .radix = 10 },
    .{ .name = "bigint identity", .kind = -5, .precision = 19, .nullable = 0, .search = 2, .unsigned = 0, .identity = 1, .low = 0, .high = 0, .radix = 10 },
    .{ .name = "image", .kind = -4, .precision = 2147483647, .prefix = "0x", .search = 0, .user = 20 },
    .{ .name = "varbinary", .kind = -3, .precision = 8000, .prefix = "0x", .create = "max length", .search = 2, .user = 4 },
    .{ .name = "binary", .kind = -2, .precision = 8000, .prefix = "0x", .create = "length", .search = 2, .user = 3 },
    .{ .name = "timestamp", .kind = -2, .precision = 8, .prefix = "0x", .nullable = 0, .search = 2, .user = 80 },
    .{ .name = "text", .kind = -1, .precision = 2147483647, .prefix = "'", .suffix = "'", .search = 1, .user = 19 },
    .{ .name = "char", .kind = 1, .precision = 8000, .prefix = "'", .suffix = "'", .create = "length", .search = 3, .user = 1 },
    .{ .name = "numeric", .kind = 2, .precision = 38, .create = "precision,scale", .search = 2, .unsigned = 0, .identity = 0, .low = 0, .high = 38, .radix = 10, .user = 10 },
    .{ .name = "numeric() identity", .kind = 2, .precision = 38, .create = "precision", .nullable = 0, .search = 2, .unsigned = 0, .identity = 1, .low = 0, .high = 0, .radix = 10, .user = 10 },
    .{ .name = "decimal", .kind = 3, .precision = 38, .create = "precision,scale", .search = 2, .unsigned = 0, .identity = 0, .low = 0, .high = 38, .radix = 10, .user = 24 },
    .{ .name = "money", .kind = 3, .precision = 19, .prefix = "$", .search = 2, .unsigned = 0, .identity = 0, .low = 4, .high = 4, .radix = 10, .money = 1, .user = 11 },
    .{ .name = "smallmoney", .kind = 3, .precision = 10, .prefix = "$", .search = 2, .unsigned = 0, .identity = 0, .low = 4, .high = 4, .radix = 10, .money = 1, .user = 21 },
    .{ .name = "decimal() identity", .kind = 3, .precision = 38, .create = "precision", .nullable = 0, .search = 2, .unsigned = 0, .identity = 1, .low = 0, .high = 0, .radix = 10, .user = 24 },
    .{ .name = "int", .kind = 4, .precision = 10, .search = 2, .unsigned = 0, .identity = 0, .low = 0, .high = 0, .radix = 10, .user = 7 },
    .{ .name = "int identity", .kind = 4, .precision = 10, .nullable = 0, .search = 2, .unsigned = 0, .identity = 1, .low = 0, .high = 0, .radix = 10, .user = 7 },
    .{ .name = "smallint", .kind = 5, .precision = 5, .search = 2, .unsigned = 0, .identity = 0, .low = 0, .high = 0, .radix = 10, .user = 6 },
    .{ .name = "smallint identity", .kind = 5, .precision = 5, .nullable = 0, .search = 2, .unsigned = 0, .identity = 1, .low = 0, .high = 0, .radix = 10, .user = 6 },
    .{ .name = "float", .kind = 6, .precision = 53, .search = 2, .unsigned = 0, .identity = 0, .radix = 2, .user = 8 },
    .{ .name = "real", .kind = 7, .precision = 24, .search = 2, .unsigned = 0, .identity = 0, .radix = 2, .user = 23 },
    .{ .name = "varchar", .kind = 12, .precision = 8000, .prefix = "'", .suffix = "'", .create = "max length", .search = 3, .user = 2 },
    .{ .name = "date", .kind = 91, .precision = 10, .prefix = "'", .suffix = "'", .search = 3, .high = 0, .subcode = 1, .sql = 9 },
    .{ .name = "datetime2", .kind = 93, .precision = 27, .prefix = "'", .suffix = "'", .create = "scale", .search = 3, .low = 0, .high = 7, .subcode = 3, .sql = 9 },
    .{ .name = "datetime", .kind = 93, .precision = 23, .prefix = "'", .suffix = "'", .search = 3, .low = 3, .high = 3, .subcode = 3, .sql = 9, .user = 12 },
    .{ .name = "smalldatetime", .kind = 93, .precision = 16, .prefix = "'", .suffix = "'", .search = 3, .low = 0, .high = 0, .subcode = 3, .sql = 9, .user = 22 },
};

/// The types as the clients of a version know them: before 2008 (90) the new
/// date types are text, before 2005 (80) xml is too.
fn typesBody(comptime level: u8) []const u8 {
    @setEvalBranchQuota(200000);
    const quoted = struct {
        fn text(comptime value: ?[]const u8) []const u8 {
            const plain = value orelse return "NULL";
            var out: []const u8 = "'";
            for (plain) |byte| out = out ++ (if (byte == '\'') "''" else &[_]u8{byte});
            return out ++ "'";
        }
        fn number(comptime value: anytype) []const u8 {
            return if (value) |known| std.fmt.comptimePrint("{d}", .{known}) else "NULL";
        }
    };
    var text: []const u8 = "";
    for (odbc_types, 0..) |given, index| {
        var row = given;
        const recent = for ([_][]const u8{ "date", "time", "datetime2", "datetimeoffset" }) |name| {
            if (std.mem.eql(u8, name, row.name)) break true;
        } else false;
        if (level < 100 and recent) {
            row.kind = -9;
            row.sql = null;
            row.create = null;
            row.low = null;
            row.high = null;
            row.subcode = null;
        }
        if (level < 90 and std.mem.eql(u8, row.name, "xml")) {
            row.kind = -10;
            row.precision = 1073741823;
        }
        const n = quoted.number;
        text = text ++ (if (index == 0) "('" else ", ('") ++ row.name ++ "', " ++ n(@as(?i16, row.kind)) ++ ", " ++ n(@as(?i32, row.precision)) ++ ", " ++ quoted.text(row.prefix) ++ ", " ++ quoted.text(row.suffix) ++ ", " ++ quoted.text(row.create) ++ ", " ++
            n(@as(?i16, row.nullable)) ++ ", " ++ n(@as(?i16, row.cased)) ++ ", " ++ n(@as(?i16, row.search)) ++ ", " ++ n(row.unsigned) ++ ", " ++ n(@as(?i16, row.money)) ++ ", " ++ n(row.identity) ++ ", " ++ n(row.low) ++ ", " ++ n(row.high) ++ ", " ++
            n(@as(?i16, row.sql orelse row.kind)) ++ ", " ++ n(row.subcode) ++ ", " ++ n(row.radix) ++ ", " ++ n(@as(?i16, row.user)) ++ ")";
    }
    // ODBC 2 has other numbers for the date types and counts a FLOAT's
    // digits in decimal. Driver 18 asks as version 4.
    const kind = "CASE WHEN CAST(@ODBCVer AS int) >= 3 THEN t.k WHEN t.k = 91 THEN 9 WHEN t.k = 93 THEN 11 ELSE t.k END";
    return "SELECT CAST(t.n AS nvarchar(128)) AS TYPE_NAME, CAST(" ++ kind ++ " AS smallint) AS DATA_TYPE, CAST(CASE WHEN CAST(@ODBCVer AS int) >= 3 THEN t.p WHEN t.k = 6 THEN 15 WHEN t.k = 7 THEN 7 ELSE t.p END AS int) AS [PRECISION], " ++
        "CAST(t.lp AS varchar(32)) AS LITERAL_PREFIX, CAST(t.ls AS varchar(32)) AS LITERAL_SUFFIX, CAST(t.cp AS varchar(32)) AS CREATE_PARAMS, CAST(t.nu AS smallint) AS NULLABLE, CAST(t.cs AS smallint) AS CASE_SENSITIVE, CAST(t.se AS smallint) AS SEARCHABLE, " ++
        "CAST(t.un AS smallint) AS UNSIGNED_ATTRIBUTE, CAST(t.mo AS smallint) AS MONEY, CAST(t.ai AS smallint) AS AUTO_INCREMENT, CAST(t.n AS nvarchar(128)) AS LOCAL_TYPE_NAME, CAST(t.lo AS smallint) AS MINIMUM_SCALE, CAST(t.hi AS smallint) AS MAXIMUM_SCALE, " ++
        "CAST(t.sq AS smallint) AS SQL_DATA_TYPE, CAST(t.su AS smallint) AS SQL_DATETIME_SUB, CAST(CASE WHEN CAST(@ODBCVer AS int) >= 3 OR t.ra IS NULL THEN t.ra ELSE 10 END AS int) AS NUM_PREC_RADIX, CAST(NULL AS smallint) AS INTERVAL_PRECISION, CAST(t.us AS smallint) AS USERTYPE " ++
        "FROM (VALUES " ++ text ++ ") AS t (n, k, p, lp, ls, cp, nu, cs, se, un, mo, ai, lo, hi, sq, su, ra, us) WHERE COALESCE(@data_type, '0') = '0' OR CAST(@data_type AS int) = " ++ kind ++ " ORDER BY DATA_TYPE, AUTO_INCREMENT, MONEY, USERTYPE";
}

const types_parameters = &[_][]const u8{ "data_type", "ODBCVer" };

pub const procedures_list = [_]Procedure{
    .{ .name = "sp_datatype_info", .parameters = types_parameters, .body = typesBody(80) },
    .{ .name = "sp_datatype_info_90", .parameters = types_parameters, .body = typesBody(90) },
    .{ .name = "sp_datatype_info_100", .parameters = types_parameters, .body = typesBody(100) },
    .{ .name = "sp_tablecollations_100", .parameters = &.{"object"}, .body = collations_body },
    .{ .name = "sp_tablecollations_90", .parameters = &.{"object"}, .body = collations_body },
    .{ .name = "sp_tables", .parameters = &.{ "table_name", "table_owner", "table_qualifier", "table_type", "fUsePattern" }, .body = "SELECT DB_NAME() AS TABLE_QUALIFIER, SCHEMA_NAME(o.schema_id) AS TABLE_OWNER, o.name AS TABLE_NAME, CASE o.type WHEN 'V' THEN 'VIEW' ELSE 'TABLE' END AS TABLE_TYPE, CAST(NULL AS varchar(254)) AS REMARKS FROM sys.objects o " ++
        "WHERE o.type IN ('U', 'V') AND (@table_name IS NULL OR o.name LIKE @table_name) AND (@table_owner IS NULL OR SCHEMA_NAME(o.schema_id) LIKE @table_owner) AND (@table_type IS NULL OR CHARINDEX(CASE o.type WHEN 'V' THEN '''VIEW''' ELSE '''TABLE''' END, @table_type) > 0) ORDER BY TABLE_TYPE, TABLE_OWNER, TABLE_NAME" },
    .{ .name = "sp_columns", .parameters = columns_parameters, .body = columns_body },
    .{ .name = "sp_columns_100", .parameters = columns_parameters, .body = columns_body },
    .{ .name = "sp_columns_170", .parameters = columns_parameters, .body = columns_body },
    .{ .name = "sp_pkeys", .parameters = &.{ "table_name", "table_owner", "table_qualifier" }, .body = "SELECT DB_NAME() AS TABLE_QUALIFIER, SCHEMA_NAME(t.schema_id) AS TABLE_OWNER, t.name AS TABLE_NAME, c.name AS COLUMN_NAME, k.key_ordinal AS KEY_SEQ, i.name AS PK_NAME FROM sys.indexes i JOIN sys.tables t ON t.object_id = i.object_id " ++
        "JOIN sys.index_columns k ON k.object_id = i.object_id AND k.index_id = i.index_id JOIN sys.columns c ON c.object_id = k.object_id AND c.column_id = k.column_id WHERE i.is_primary_key = 1 AND t.name = @table_name AND (@table_owner IS NULL OR SCHEMA_NAME(t.schema_id) = @table_owner) ORDER BY TABLE_OWNER, TABLE_NAME, KEY_SEQ" },
    .{ .name = "sp_fkeys", .parameters = &.{ "pktable_name", "pktable_owner", "pktable_qualifier", "fktable_name", "fktable_owner", "fktable_qualifier" }, .body = foreign_body },
    .{ .name = "sp_databases", .parameters = &.{}, .body = "SELECT name AS DATABASE_NAME, CAST(NULL AS int) AS DATABASE_SIZE, CAST(NULL AS varchar(254)) AS REMARKS FROM sys.databases ORDER BY name" },
    .{ .name = "sp_helptext", .parameters = &.{"objname"}, .body = "SELECT m.definition AS Text FROM sys.sql_modules m JOIN sys.objects o ON o.object_id = m.object_id WHERE o.name = PARSENAME(@objname, 1)" },
};

/// The statements that make schema sys: the dialect's types and the two
/// tables tsql_ddl.sig keeps names and sources in. Every user of the
/// database shares them.
pub const setup = [_][]const u8{
    "CREATE SCHEMA IF NOT EXISTS sys",
    "GRANT USAGE, CREATE ON SCHEMA sys TO PUBLIC",
    "CREATE DOMAIN sys.tinyint AS smallint CHECK (VALUE BETWEEN 0 AND 255)",
    "CREATE DOMAIN sys.money AS numeric(19, 4)",
    "CREATE DOMAIN sys.smallmoney AS numeric(10, 4)",
    "CREATE DOMAIN sys.\"datetime\" AS timestamp(3)",
    "CREATE DOMAIN sys.smalldatetime AS timestamp(0)",
    "CREATE DOMAIN sys.\"rowversion\" AS bytea",
    "CREATE SEQUENCE sys.tsql_rowversions",
    "GRANT USAGE ON SEQUENCE sys.tsql_rowversions TO PUBLIC",
    "CREATE TABLE sys.tsql_modules (id integer PRIMARY KEY GENERATED ALWAYS AS IDENTITY (START WITH 2000000000), schema_name text NOT NULL, name text NOT NULL, kind text NOT NULL, definition text NOT NULL, created timestamp(3) NOT NULL DEFAULT CAST(now() AT TIME ZONE 'UTC' AS timestamp(3)))",
    "GRANT SELECT, INSERT, DELETE ON sys.tsql_modules TO PUBLIC",
    // Last: its presence says that all of them are there.
    "CREATE TABLE sys.tsql_defaults (table_id oid NOT NULL, column_name text NOT NULL, name text, definition text NOT NULL)",
    "GRANT SELECT, INSERT, UPDATE, DELETE ON sys.tsql_defaults TO PUBLIC",
};
