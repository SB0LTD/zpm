//! MySQL's administrative statements (dialect-only;
//! docs/SQL_MYSQL_DIALECT.md): SHOW, DESCRIBE, EXPLAIN, SET, USE and
//! transaction control, and the tables of MySQL's information_schema.
//!
//! An information_schema table is a derived table over the engine's own
//! pg_catalog, so it lists what exists under the statement's snapshot. A
//! SHOW statement is rewritten to a query over those tables.
const std = @import("std");
const types = @import("types.sig");
const lexer = @import("mysql_lexer.sig");
const dates = @import("mysql_datetime.sig");
const functions = @import("mysql_functions.sig");
const session_module = @import("mysql_session.sig");
const model = @import("mysql_types.sig");
const translate = @import("mysql_translate.sig");
const calls = @import("mysql_calls.sig");
const dml = @import("mysql_dml.sig");

const Translator = translate.Translator;
const Expr = translate.Expr;
const Name = Translator.Name;
const TableName = Translator.TableName;
const Error = types.Error;
const eql = std.ascii.eqlIgnoreCase;

// ---- information_schema -------------------------------------------------

const Kind = enum { text, integer, date };
const Field = struct { []const u8, Kind };
const Table = struct { name: []const u8, fields: []const Field, sql: []const u8 };

/// Schemas a MySQL client sees, and their MySQL names.
const user_schema = "n.nspname NOT IN ('pg_catalog', 'information_schema', 'ramsql_mysql') AND n.nspname NOT LIKE 'pg\\_%'";
const database = "CASE n.nspname::text WHEN 'public' THEN 'ramsql' ELSE n.nspname::text END";
/// An index's MySQL name: `table.key` without its table.
const key_name = "CASE WHEN i.indisprimary THEN 'PRIMARY' WHEN position('.' in x.relname::text) > 0 THEN substr(x.relname::text, position('.' in x.relname::text) + 1) ELSE x.relname::text END";
/// The unique index that keeps a case-insensitive primary key.
const companion = "(NOT i.indisprimary AND x.relname::text LIKE '%.PRIMARY')";
const constraint_name = "CASE WHEN k.contype = 'p' THEN 'PRIMARY' WHEN k.contype = 'u' AND position('.' in k.conname::text) > 0 THEN substr(k.conname::text, position('.' in k.conname::text) + 1) ELSE k.conname::text END";
/// Every index element with its column.
const elements = "SELECT i.indrelid, i.indexrelid, i.indisunique, i.indisprimary, i.indnkeyatts, i.indoption, g.n, pg_get_indexdef(i.indexrelid, g.n, true) AS def FROM pg_catalog.pg_index i, generate_series(1, i.indnkeyatts::int) AS g(n)";
/// Whether constraint k is a foreign key that waits for its table
/// (mysql_functions.sig, waiting_mark).
const waiting_key = "(k.contype = 'c' AND NOT k.conenforced AND mysql_foreign_part(pg_get_constraintdef(k.oid), 6, 1) IS NOT NULL)";
/// The foreign keys, those that wait for their table among them: `parts`
/// (the number of columns) is NULL for a CHECK that is no foreign key.
const foreign_keys = "SELECT k.conname::text AS name, k.confrelid, k.conindid, " ++ database ++ " AS db, c.relname::text AS tab, pg_get_constraintdef(k.oid) AS def, mysql_foreign_part(pg_get_constraintdef(k.oid), 6, 1)::int AS parts FROM pg_catalog.pg_constraint k JOIN pg_catalog.pg_class c ON c.oid = k.conrelid JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE (k.contype = 'f' OR (k.contype = 'c' AND NOT k.conenforced)) AND " ++ user_schema;
/// The database of the table that f references. The definition names its
/// schema only when a search would not find the table.
const referenced_database = "coalesce((SELECT " ++ database ++ " FROM pg_catalog.pg_class r JOIN pg_catalog.pg_namespace n ON n.oid = r.relnamespace WHERE r.oid = f.confrelid), CASE mysql_foreign_part(f.def, 1, 1) WHEN 'public' THEN 'ramsql' ELSE mysql_foreign_part(f.def, 1, 1) END)";

/// Columns of a table that has no rows here.
fn empty(comptime fields: []const Field) []const u8 {
    comptime {
        var sql: []const u8 = "SELECT ";
        for (fields, 0..) |field, index| sql = sql ++ (if (index == 0) "" else ", ") ++ (if (field[1] == .integer) "NULL::bigint" else if (field[1] == .date) "NULL::timestamp" else "NULL::text");
        return sql ++ " WHERE false";
    }
}

const routine_fields = [_]Field{ .{ "SPECIFIC_NAME", .text }, .{ "ROUTINE_CATALOG", .text }, .{ "ROUTINE_SCHEMA", .text }, .{ "ROUTINE_NAME", .text }, .{ "ROUTINE_TYPE", .text }, .{ "DATA_TYPE", .text }, .{ "ROUTINE_DEFINITION", .text }, .{ "CREATED", .date }, .{ "LAST_ALTERED", .date }, .{ "ROUTINE_COMMENT", .text }, .{ "DEFINER", .text } };
const trigger_fields = [_]Field{ .{ "TRIGGER_CATALOG", .text }, .{ "TRIGGER_SCHEMA", .text }, .{ "TRIGGER_NAME", .text }, .{ "EVENT_MANIPULATION", .text }, .{ "EVENT_OBJECT_SCHEMA", .text }, .{ "EVENT_OBJECT_TABLE", .text }, .{ "ACTION_STATEMENT", .text }, .{ "ACTION_TIMING", .text }, .{ "CREATED", .date }, .{ "SQL_MODE", .text }, .{ "DEFINER", .text } };
const event_fields = [_]Field{ .{ "EVENT_CATALOG", .text }, .{ "EVENT_SCHEMA", .text }, .{ "EVENT_NAME", .text }, .{ "DEFINER", .text }, .{ "EVENT_DEFINITION", .text }, .{ "STATUS", .text } };
const partition_fields = [_]Field{ .{ "TABLE_CATALOG", .text }, .{ "TABLE_SCHEMA", .text }, .{ "TABLE_NAME", .text }, .{ "PARTITION_NAME", .text }, .{ "PARTITION_METHOD", .text }, .{ "TABLE_ROWS", .integer } };
const parameter_fields = [_]Field{ .{ "SPECIFIC_CATALOG", .text }, .{ "SPECIFIC_SCHEMA", .text }, .{ "SPECIFIC_NAME", .text }, .{ "ORDINAL_POSITION", .integer }, .{ "PARAMETER_MODE", .text }, .{ "PARAMETER_NAME", .text }, .{ "DATA_TYPE", .text } };
const plugin_fields = [_]Field{ .{ "PLUGIN_NAME", .text }, .{ "PLUGIN_STATUS", .text }, .{ "PLUGIN_TYPE", .text }, .{ "PLUGIN_LIBRARY", .text }, .{ "PLUGIN_LICENSE", .text } };

const collations = "SELECT * FROM (VALUES ('utf8mb4_0900_ai_ci', 'utf8mb4', 255::bigint, 'Yes'), ('utf8mb4_general_ci', 'utf8mb4', 45, ''), ('utf8mb4_unicode_ci', 'utf8mb4', 224, ''), ('utf8mb4_unicode_520_ci', 'utf8mb4', 246, ''), ('utf8mb4_bin', 'utf8mb4', 46, ''), ('utf8mb4_0900_bin', 'utf8mb4', 309, ''), ('utf8mb3_general_ci', 'utf8mb3', 33, 'Yes'), ('utf8mb3_unicode_ci', 'utf8mb3', 192, ''), ('utf8mb3_bin', 'utf8mb3', 83, ''), ('latin1_swedish_ci', 'latin1', 8, 'Yes'), ('ascii_general_ci', 'ascii', 11, 'Yes'), ('binary', 'binary', 63, 'Yes')) AS v(a, b, c, d)";

const tables = [_]Table{
    .{
        .name = "SCHEMATA",
        .fields = &.{ .{ "CATALOG_NAME", .text }, .{ "SCHEMA_NAME", .text }, .{ "DEFAULT_CHARACTER_SET_NAME", .text }, .{ "DEFAULT_COLLATION_NAME", .text }, .{ "SQL_PATH", .text }, .{ "DEFAULT_ENCRYPTION", .text } },
        .sql = "SELECT 'def', " ++ database ++ ", 'utf8mb4', 'utf8mb4_0900_ai_ci', NULL::text, 'NO' FROM pg_catalog.pg_namespace n WHERE n.nspname = 'information_schema' OR (" ++ user_schema ++ ")",
    },
    .{
        .name = "TABLES",
        .fields = &.{
            .{ "TABLE_CATALOG", .text },   .{ "TABLE_SCHEMA", .text },    .{ "TABLE_NAME", .text },   .{ "TABLE_TYPE", .text },      .{ "ENGINE", .text },
            .{ "VERSION", .integer },      .{ "ROW_FORMAT", .text },      .{ "TABLE_ROWS", .integer }, .{ "AVG_ROW_LENGTH", .integer }, .{ "DATA_LENGTH", .integer },
            .{ "MAX_DATA_LENGTH", .integer }, .{ "INDEX_LENGTH", .integer }, .{ "DATA_FREE", .integer }, .{ "AUTO_INCREMENT", .integer }, .{ "CREATE_TIME", .date },
            .{ "UPDATE_TIME", .date },     .{ "CHECK_TIME", .date },      .{ "TABLE_COLLATION", .text }, .{ "CHECKSUM", .integer },     .{ "CREATE_OPTIONS", .text },
            .{ "TABLE_COMMENT", .text },
        },
        .sql = "SELECT 'def', " ++ database ++ ", c.relname::text, CASE WHEN c.relkind IN ('v', 'm') THEN 'VIEW' ELSE 'BASE TABLE' END, CASE WHEN c.relkind NOT IN ('v', 'm') THEN 'InnoDB' END, CASE WHEN c.relkind NOT IN ('v', 'm') THEN 10::bigint END, CASE WHEN c.relkind NOT IN ('v', 'm') THEN 'Dynamic' END, " ++
            "CASE WHEN c.relkind NOT IN ('v', 'm') THEN greatest(c.reltuples, 0)::bigint END, CASE WHEN c.relkind = 'r' THEN (pg_relation_size(c.oid) / greatest(c.reltuples, 1)::bigint)::bigint END, CASE WHEN c.relkind = 'r' THEN pg_relation_size(c.oid)::bigint END, CASE WHEN c.relkind = 'r' THEN 0::bigint END, CASE WHEN c.relkind = 'r' THEN pg_indexes_size(c.oid)::bigint END, CASE WHEN c.relkind = 'r' THEN 0::bigint END, " ++
            "(SELECT coalesce(pg_sequence_last_value(d.objid), 0) + 1 FROM pg_catalog.pg_depend d WHERE d.refobjid = c.oid AND d.deptype = 'i' AND d.classid = 1259 AND EXISTS (SELECT 1 FROM pg_catalog.pg_attribute a WHERE a.attrelid = c.oid AND a.attnum = d.refobjsubid AND a.attidentity <> '') LIMIT 1), " ++
            "NULL::timestamp, NULL::timestamp, NULL::timestamp, CASE WHEN c.relkind NOT IN ('v', 'm') THEN coalesce((SELECT o.collname::text FROM pg_catalog.pg_attribute a JOIN pg_catalog.pg_collation o ON o.oid = a.attcollation WHERE a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped AND o.collname NOT IN ('default', 'C', 'POSIX') ORDER BY a.attnum LIMIT 1), 'utf8mb4_0900_ai_ci') END, NULL::bigint, '', " ++
            "CASE WHEN c.relkind IN ('v', 'm') THEN 'VIEW' ELSE coalesce(obj_description(c.oid, 'pg_class'), '') END FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind IN ('r', 'p', 'v', 'm') AND " ++ user_schema,
    },
    .{
        .name = "COLUMNS",
        .fields = &.{
            .{ "TABLE_CATALOG", .text },      .{ "TABLE_SCHEMA", .text },       .{ "TABLE_NAME", .text },            .{ "COLUMN_NAME", .text },   .{ "ORDINAL_POSITION", .integer },
            .{ "COLUMN_DEFAULT", .text },     .{ "IS_NULLABLE", .text },        .{ "DATA_TYPE", .text },             .{ "CHARACTER_MAXIMUM_LENGTH", .integer }, .{ "CHARACTER_OCTET_LENGTH", .integer },
            .{ "NUMERIC_PRECISION", .integer }, .{ "NUMERIC_SCALE", .integer }, .{ "DATETIME_PRECISION", .integer }, .{ "CHARACTER_SET_NAME", .text }, .{ "COLLATION_NAME", .text },
            .{ "COLUMN_TYPE", .text },        .{ "COLUMN_KEY", .text },         .{ "EXTRA", .text },                 .{ "PRIVILEGES", .text },    .{ "COLUMN_COMMENT", .text },
            .{ "GENERATION_EXPRESSION", .text }, .{ "SRS_ID", .integer },
        },
        .sql = "SELECT 'def', q.db, q.tab, q.col, q.pos, q.def, q.nul, q.dt, " ++
            "CASE WHEN q.dt IN ('varchar', 'char', 'varbinary', 'binary') THEN q.m WHEN q.dt IN ('tinytext', 'tinyblob') THEN 255 WHEN q.dt IN ('text', 'blob') THEN 65535 WHEN q.dt IN ('mediumtext', 'mediumblob') THEN 16777215 WHEN q.dt IN ('longtext', 'longblob') THEN 4294967295 END, " ++
            "CASE WHEN q.dt IN ('varchar', 'char') THEN 4 * q.m WHEN q.dt IN ('varbinary', 'binary') THEN q.m WHEN q.dt IN ('tinytext', 'tinyblob') THEN 255 WHEN q.dt IN ('text', 'blob') THEN 65535 WHEN q.dt IN ('mediumtext', 'mediumblob') THEN 16777215 WHEN q.dt IN ('longtext', 'longblob') THEN 4294967295 END, " ++
            "CASE q.dt WHEN 'tinyint' THEN 3 WHEN 'smallint' THEN 5 WHEN 'mediumint' THEN 7 WHEN 'int' THEN 10 WHEN 'bigint' THEN CASE WHEN q.ct LIKE '%unsigned' THEN 20 ELSE 19 END WHEN 'float' THEN 12 WHEN 'double' THEN 22 WHEN 'decimal' THEN q.m WHEN 'bit' THEN q.m END::bigint, " ++
            "CASE WHEN q.dt IN ('tinyint', 'smallint', 'mediumint', 'int', 'bigint') THEN 0 WHEN q.dt = 'decimal' THEN coalesce(substring(q.ct from ',([0-9]+)')::bigint, 0) END, " ++
            "CASE WHEN q.dt IN ('datetime', 'timestamp', 'time') THEN coalesce(q.m, 0) END, " ++
            "CASE WHEN q.s THEN 'utf8mb4' END, CASE WHEN q.s THEN q.coll END, q.ct, coalesce(q.ky, ''), " ++
            "concat_ws(' ', CASE WHEN q.ident THEN 'auto_increment' END, CASE WHEN q.gen THEN 'STORED GENERATED' END, CASE WHEN q.expr THEN 'DEFAULT_GENERATED' END, CASE WHEN q.dom LIKE '%#u' THEN 'on update CURRENT_TIMESTAMP' || CASE WHEN q.m > 0 THEN '(' || q.m || ')' ELSE '' END END), " ++
            "concat_ws(',', CASE WHEN has_table_privilege(q.rel, 'SELECT') THEN 'select' END, CASE WHEN has_table_privilege(q.rel, 'INSERT') THEN 'insert' END, CASE WHEN has_table_privilege(q.rel, 'UPDATE') THEN 'update' END, CASE WHEN has_table_privilege(q.rel, 'REFERENCES') THEN 'references' END), " ++
            "coalesce(col_description(q.rel, q.att), ''), coalesce(q.gx, ''), NULL::bigint FROM (" ++
            "SELECT p.*, split_part(split_part(p.ct, '(', 1), ' ', 1) AS dt, substring(p.ct from '^[a-z]+\\(([0-9]+)')::bigint AS m, (p.ct ~ '^(varchar|char|tinytext|text|mediumtext|longtext|enum|set)') AS s FROM (" ++
            "SELECT c.oid AS rel, a.attnum::int AS att, " ++ database ++ " AS db, c.relname::text AS tab, a.attname::text AS col, a.attnum::bigint AS pos, CASE WHEN a.attidentity = '' AND a.attgenerated = '' THEN mysql_default(pg_get_expr(d.adbin, d.adrelid), 0) END AS def, CASE WHEN a.attnotnull THEN 'NO' ELSE 'YES' END AS nul, " ++
            "CASE WHEN tn.nspname = 'ramsql_mysql' THEN t.typname::text ELSE '' END AS dom, mysql_column_type(CASE WHEN tn.nspname = 'ramsql_mysql' THEN t.typname::text ELSE '' END, CASE WHEN t.typtype = 'd' THEN format_type(t.typbasetype, t.typtypmod) ELSE format_type(a.atttypid, a.atttypmod) END, coalesce((SELECT pg_get_constraintdef(k.oid) FROM pg_catalog.pg_constraint k WHERE k.contypid = t.oid AND k.contype = 'c' LIMIT 1), '')) AS ct, " ++
            "CASE WHEN o.collname IN ('default', 'C', 'POSIX') OR o.collname IS NULL THEN 'utf8mb4_bin' ELSE o.collname::text END AS coll, y.ky, a.attidentity <> '' AS ident, a.attgenerated <> '' AS gen, CASE WHEN a.attgenerated <> '' THEN pg_get_expr(d.adbin, d.adrelid) END AS gx, (a.attgenerated = '' AND a.attidentity = '' AND d.adbin IS NOT NULL AND mysql_default(pg_get_expr(d.adbin, d.adrelid), 1) = '1') AS expr " ++
            "FROM pg_catalog.pg_attribute a JOIN pg_catalog.pg_class c ON c.oid = a.attrelid JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace JOIN pg_catalog.pg_type t ON t.oid = a.atttypid JOIN pg_catalog.pg_namespace tn ON tn.oid = t.typnamespace LEFT JOIN pg_catalog.pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum LEFT JOIN pg_catalog.pg_collation o ON o.oid = a.attcollation " ++
            "LEFT JOIN (SELECT e.indrelid, mysql_key_part(e.def, 0) AS kc, CASE WHEN bool_or(e.indisprimary) THEN 'PRI' WHEN bool_or(e.indisunique AND e.indnkeyatts = 1) THEN 'UNI' WHEN bool_or(e.n = 1) THEN 'MUL' ELSE '' END AS ky FROM (" ++ elements ++ ") e GROUP BY 1, 2) y ON y.indrelid = a.attrelid AND y.kc = a.attname::text " ++
            "WHERE a.attnum > 0 AND NOT a.attisdropped AND c.relkind IN ('r', 'p', 'v', 'm') AND " ++ user_schema ++ ") p) q",
    },
    .{
        .name = "STATISTICS",
        .fields = &.{
            .{ "TABLE_CATALOG", .text }, .{ "TABLE_SCHEMA", .text }, .{ "TABLE_NAME", .text }, .{ "NON_UNIQUE", .integer }, .{ "INDEX_SCHEMA", .text },  .{ "INDEX_NAME", .text },
            .{ "SEQ_IN_INDEX", .integer }, .{ "COLUMN_NAME", .text }, .{ "COLLATION", .text }, .{ "CARDINALITY", .integer }, .{ "SUB_PART", .integer }, .{ "PACKED", .text },
            .{ "NULLABLE", .text },      .{ "INDEX_TYPE", .text },   .{ "COMMENT", .text },    .{ "INDEX_COMMENT", .text },  .{ "IS_VISIBLE", .text },    .{ "EXPRESSION", .text },
        },
        .sql = "SELECT 'def', " ++ database ++ ", c.relname::text, CASE WHEN i.indisunique THEN 0 ELSE 1 END::bigint, " ++ database ++ ", " ++ key_name ++ ", i.n::bigint, mysql_key_part(i.def, 0), CASE WHEN i.indoption[i.n - 1] & 1 = 1 THEN 'D' ELSE 'A' END, greatest(c.reltuples, 0)::bigint, mysql_key_part(i.def, 1)::bigint, NULL::text, CASE WHEN a.attnotnull THEN '' ELSE 'YES' END, 'BTREE', '', coalesce(obj_description(i.indexrelid, 'pg_class'), ''), 'YES', CASE WHEN mysql_key_part(i.def, 0) IS NULL THEN i.def END " ++
            "FROM (" ++ elements ++ ") i JOIN pg_catalog.pg_class x ON x.oid = i.indexrelid JOIN pg_catalog.pg_class c ON c.oid = i.indrelid JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace LEFT JOIN pg_catalog.pg_attribute a ON a.attrelid = i.indrelid AND a.attname::text = mysql_key_part(i.def, 0) WHERE NOT " ++ companion ++ " AND " ++ user_schema,
    },
    .{
        .name = "KEY_COLUMN_USAGE",
        .fields = &.{
            .{ "CONSTRAINT_CATALOG", .text }, .{ "CONSTRAINT_SCHEMA", .text }, .{ "CONSTRAINT_NAME", .text },  .{ "TABLE_CATALOG", .text },
            .{ "TABLE_SCHEMA", .text },       .{ "TABLE_NAME", .text },        .{ "COLUMN_NAME", .text },      .{ "ORDINAL_POSITION", .integer },
            .{ "POSITION_IN_UNIQUE_CONSTRAINT", .integer }, .{ "REFERENCED_TABLE_SCHEMA", .text }, .{ "REFERENCED_TABLE_NAME", .text }, .{ "REFERENCED_COLUMN_NAME", .text },
        },
        // Each half narrows its rows before it lists the columns of a key;
        // a foreign key's columns are read from its definition, not joined
        // from pg_attribute, which has every catalog's columns.
        .sql = "SELECT 'def', u.db, CASE WHEN u.indisprimary THEN 'PRIMARY' WHEN position('.' in u.name) > 0 THEN substr(u.name, position('.' in u.name) + 1) ELSE u.name END, 'def', u.db, u.tab, mysql_key_part(pg_get_indexdef(u.indexrelid, g.n, true), 0), g.n::bigint, NULL::bigint, NULL::text, NULL::text, NULL::text FROM (" ++
            "SELECT i.indexrelid, i.indisprimary, i.indnkeyatts::int AS parts, " ++ database ++ " AS db, c.relname::text AS tab, (SELECT x.relname::text FROM pg_catalog.pg_class x WHERE x.oid = i.indexrelid) AS name FROM pg_catalog.pg_index i JOIN pg_catalog.pg_class c ON c.oid = i.indrelid JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE i.indisunique AND " ++ user_schema ++
            ") u CROSS JOIN LATERAL generate_series(1, u.parts) AS g(n) WHERE u.indisprimary OR u.name NOT LIKE '%.PRIMARY'" ++
            " UNION ALL SELECT 'def', f.db, f.name, 'def', f.db, f.tab, mysql_foreign_part(f.def, 0, g.n), g.n::bigint, g.n::bigint, " ++ referenced_database ++ ", mysql_foreign_part(f.def, 2, 1), mysql_foreign_part(f.def, 3, g.n) FROM (" ++ foreign_keys ++ ") f CROSS JOIN LATERAL generate_series(1, f.parts) AS g(n)",
    },
    .{
        .name = "REFERENTIAL_CONSTRAINTS",
        .fields = &.{
            .{ "CONSTRAINT_CATALOG", .text }, .{ "CONSTRAINT_SCHEMA", .text }, .{ "CONSTRAINT_NAME", .text }, .{ "UNIQUE_CONSTRAINT_CATALOG", .text }, .{ "UNIQUE_CONSTRAINT_SCHEMA", .text },
            .{ "UNIQUE_CONSTRAINT_NAME", .text }, .{ "MATCH_OPTION", .text },  .{ "UPDATE_RULE", .text },     .{ "DELETE_RULE", .text },               .{ "TABLE_NAME", .text },
            .{ "REFERENCED_TABLE_NAME", .text },
        },
        .sql = "SELECT 'def', f.db, f.name, 'def', " ++ referenced_database ++ ", (SELECT " ++ key_name ++ " FROM pg_catalog.pg_index i JOIN pg_catalog.pg_class x ON x.oid = i.indexrelid WHERE i.indexrelid = f.conindid), 'NONE', mysql_foreign_part(f.def, 5, 1), mysql_foreign_part(f.def, 4, 1), f.tab, mysql_foreign_part(f.def, 2, 1) FROM (" ++ foreign_keys ++ ") f WHERE f.parts IS NOT NULL",
    },
    .{
        .name = "TABLE_CONSTRAINTS",
        .fields = &.{ .{ "CONSTRAINT_CATALOG", .text }, .{ "CONSTRAINT_SCHEMA", .text }, .{ "CONSTRAINT_NAME", .text }, .{ "TABLE_SCHEMA", .text }, .{ "TABLE_NAME", .text }, .{ "CONSTRAINT_TYPE", .text }, .{ "ENFORCED", .text } },
        .sql = "SELECT 'def', " ++ database ++ ", " ++ key_name ++ ", " ++ database ++ ", c.relname::text, CASE WHEN i.indisprimary THEN 'PRIMARY KEY' ELSE 'UNIQUE' END, 'YES' FROM pg_catalog.pg_index i JOIN pg_catalog.pg_class x ON x.oid = i.indexrelid JOIN pg_catalog.pg_class c ON c.oid = i.indrelid JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE i.indisunique AND NOT " ++ companion ++ " AND " ++ user_schema ++
            " UNION ALL SELECT 'def', " ++ database ++ ", " ++ constraint_name ++ ", " ++ database ++ ", c.relname::text, CASE WHEN k.contype = 'f' OR " ++ waiting_key ++ " THEN 'FOREIGN KEY' ELSE 'CHECK' END, CASE WHEN k.conenforced OR " ++ waiting_key ++ " THEN 'YES' ELSE 'NO' END FROM pg_catalog.pg_constraint k JOIN pg_catalog.pg_class c ON c.oid = k.conrelid JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE k.contype IN ('f', 'c') AND " ++ user_schema,
    },
    .{
        .name = "CHECK_CONSTRAINTS",
        .fields = &.{ .{ "CONSTRAINT_CATALOG", .text }, .{ "CONSTRAINT_SCHEMA", .text }, .{ "CONSTRAINT_NAME", .text }, .{ "CHECK_CLAUSE", .text } },
        .sql = "SELECT 'def', " ++ database ++ ", k.conname::text, pg_get_expr(k.conbin, k.conrelid) FROM pg_catalog.pg_constraint k JOIN pg_catalog.pg_class c ON c.oid = k.conrelid JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE k.contype = 'c' AND NOT " ++ waiting_key ++ " AND " ++ user_schema,
    },
    .{
        .name = "VIEWS",
        .fields = &.{ .{ "TABLE_CATALOG", .text }, .{ "TABLE_SCHEMA", .text }, .{ "TABLE_NAME", .text }, .{ "VIEW_DEFINITION", .text }, .{ "CHECK_OPTION", .text }, .{ "IS_UPDATABLE", .text }, .{ "DEFINER", .text }, .{ "SECURITY_TYPE", .text }, .{ "CHARACTER_SET_CLIENT", .text }, .{ "COLLATION_CONNECTION", .text } },
        .sql = "SELECT 'def', " ++ database ++ ", c.relname::text, pg_get_viewdef(c.oid), 'NONE', CASE WHEN pg_relation_is_updatable(c.oid, false) & 28 = 28 THEN 'YES' ELSE 'NO' END, pg_get_userbyid(c.relowner)::text || '@%', 'DEFINER', 'utf8mb4', 'utf8mb4_0900_ai_ci' FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind = 'v' AND " ++ user_schema,
    },
    .{
        .name = "ENGINES",
        .fields = &.{ .{ "ENGINE", .text }, .{ "SUPPORT", .text }, .{ "COMMENT", .text }, .{ "TRANSACTIONS", .text }, .{ "XA", .text }, .{ "SAVEPOINTS", .text } },
        .sql = "SELECT 'InnoDB', 'DEFAULT', 'RamSQL tables: transactions, row-level locking, and foreign keys', 'YES', 'NO', 'YES'",
    },
    .{
        .name = "COLLATIONS",
        .fields = &.{ .{ "COLLATION_NAME", .text }, .{ "CHARACTER_SET_NAME", .text }, .{ "ID", .integer }, .{ "IS_DEFAULT", .text }, .{ "IS_COMPILED", .text }, .{ "SORTLEN", .integer }, .{ "PAD_ATTRIBUTE", .text } },
        .sql = "SELECT v.a, v.b, v.c, v.d, 'Yes', 1::bigint, 'NO PAD' FROM (" ++ collations ++ ") v",
    },
    .{
        .name = "CHARACTER_SETS",
        .fields = &.{ .{ "CHARACTER_SET_NAME", .text }, .{ "DEFAULT_COLLATE_NAME", .text }, .{ "DESCRIPTION", .text }, .{ "MAXLEN", .integer } },
        .sql = "SELECT * FROM (VALUES ('utf8mb4', 'utf8mb4_0900_ai_ci', 'UTF-8 Unicode', 4::bigint), ('utf8mb3', 'utf8mb3_general_ci', 'UTF-8 Unicode', 3), ('latin1', 'latin1_swedish_ci', 'cp1252 West European', 1), ('ascii', 'ascii_general_ci', 'US ASCII', 1), ('binary', 'binary', 'Binary pseudo charset', 1)) AS v",
    },
    .{
        .name = "COLLATION_CHARACTER_SET_APPLICABILITY",
        .fields = &.{ .{ "COLLATION_NAME", .text }, .{ "CHARACTER_SET_NAME", .text } },
        .sql = "SELECT v.a, v.b FROM (" ++ collations ++ ") v",
    },
    .{
        .name = "PROCESSLIST",
        .fields = &.{ .{ "ID", .integer }, .{ "USER", .text }, .{ "HOST", .text }, .{ "DB", .text }, .{ "COMMAND", .text }, .{ "TIME", .integer }, .{ "STATE", .text }, .{ "INFO", .text } },
        .sql = "SELECT s.pid::bigint, s.usename::text, coalesce(s.client_addr::text, 'localhost'), s.datname::text, CASE WHEN s.state = 'active' THEN 'Query' ELSE 'Sleep' END, coalesce(extract(epoch from clock_timestamp() - s.state_change)::bigint, 0), CASE WHEN s.state = 'active' THEN 'executing' ELSE '' END, CASE WHEN s.state = 'active' THEN s.query END FROM pg_catalog.pg_stat_activity s WHERE s.pid IS NOT NULL",
    },
    .{ .name = "ROUTINES", .fields = &routine_fields, .sql = empty(&routine_fields) },
    .{ .name = "TRIGGERS", .fields = &trigger_fields, .sql = empty(&trigger_fields) },
    .{ .name = "EVENTS", .fields = &event_fields, .sql = empty(&event_fields) },
    .{ .name = "PARTITIONS", .fields = &partition_fields, .sql = empty(&partition_fields) },
    .{ .name = "PARAMETERS", .fields = &parameter_fields, .sql = empty(&parameter_fields) },
    .{ .name = "PLUGINS", .fields = &plugin_fields, .sql = empty(&plugin_fields) },
    // SHOW's own sources.
    .{ .name = "$status", .fields = &.{ .{ "VARIABLE_NAME", .text }, .{ "VARIABLE_VALUE", .text } }, .sql = "SELECT 'Threads_connected', count(*)::text FROM pg_catalog.pg_stat_activity s WHERE s.pid IS NOT NULL UNION ALL SELECT 'Threads_running', count(*)::text FROM pg_catalog.pg_stat_activity s WHERE s.state = 'active'" },
};
const variable_fields = [_]Field{ .{ "VARIABLE_NAME", .text }, .{ "VARIABLE_VALUE", .text } };
const warning_fields = [_]Field{ .{ "LEVEL", .text }, .{ "CODE", .integer }, .{ "MESSAGE", .text } };

/// `information_schema.name` as a derived table; its columns are appended
/// to the pool.
pub fn informationTable(self: *Translator, name: []const u8) Error!void {
    for (&tables) |*table| {
        if (!eql(table.name, name)) continue;
        try self.put("(SELECT * FROM (");
        try self.put(table.sql);
        return closeTable(self, table.fields);
    }
    if (std.mem.eql(u8, name, "$variables")) {
        try self.put("(SELECT * FROM (VALUES ");
        for (&session_module.variables, 0..) |*variable, index| {
            var buffer: [256]u8 = undefined;
            var value = current(self, @intCast(index), &buffer);
            if (variable.kind == .boolean) value = if (std.mem.eql(u8, value, "1")) "ON" else "OFF";
            try self.put(if (index == 0) "('" else ", ('");
            try self.put(variable.name);
            try self.put("', ");
            try self.putString(value);
            try self.put(")");
        }
        return closeTable(self, &variable_fields);
    }
    if (std.mem.eql(u8, name, "$warnings") or std.mem.eql(u8, name, "$errors")) {
        try self.put("(SELECT * FROM (");
        var count: usize = 0;
        for (self.session.warnings[0..self.session.warning_len]) |*warning| {
            if (name[1] == 'e' and !warning.failure) continue;
            try self.put(if (count == 0) "VALUES (" else ", (");
            try self.put(if (warning.failure) "'Error', " else if (warning.note) "'Note', " else "'Warning', ");
            try self.print("{d}::bigint, ", .{warning.code});
            try self.putString(warning.text[0..warning.len]);
            try self.put(")");
            count += 1;
        }
        if (count == 0) try self.put(comptime empty(&warning_fields));
        return closeTable(self, &warning_fields);
    }
    return self.fail(error.TableNotFound, "Unknown table '{s}' in information_schema", .{name});
}

fn closeTable(self: *Translator, fields: []const Field) Error!void {
    try self.put(") AS \"$rows\"(");
    for (fields, 0..) |field, index| {
        if (index != 0) try self.put(", ");
        try self.putName(field[0]);
        try self.addColumn(field[0], .{ .class = switch (field[1]) {
            .text => .string,
            .integer => .integer,
            .date => .datetime,
        }, .collation = if (field[1] == .text) .insensitive else .weak, .wide = field[1] == .integer });
    }
    try self.put("))");
}

// ---- system variables ---------------------------------------------------

/// A system variable's value now.
fn current(self: *Translator, index: u16, buffer: *[256]u8) []const u8 {
    const name = session_module.variables[index].name;
    if (eql(name, "sql_mode")) return self.session.mode.text(buffer);
    if (eql(name, "autocommit")) return if (self.autocommit) "1" else "0";
    if (eql(name, "transaction_isolation") or eql(name, "tx_isolation")) return switch (self.session.isolation) {
        .read_uncommitted => "READ-UNCOMMITTED",
        .read_committed => "READ-COMMITTED",
        .repeatable_read => "REPEATABLE-READ",
        .serializable => "SERIALIZABLE",
    };
    return self.session.variable(index);
}

/// A name without its `global.` / `session.` / `local.` prefix.
fn unscoped(name: []const u8, global: *bool) []const u8 {
    const dot = std.mem.indexOfScalar(u8, name, '.') orelse return name;
    global.* = eql(name[0..dot], "global") or eql(name[0..dot], "persist") or eql(name[0..dot], "persist_only");
    return name[dot + 1 ..];
}

/// `@@name` in an expression.
pub fn systemVariable(self: *Translator, scoped: []const u8) Error!Expr {
    const start = self.len;
    if (self.stored) return self.unsupported("system variable here");
    var global = false;
    const name = std.mem.trim(u8, unscoped(scoped, &global), "`");
    const integer: Expr = .{ .start = start, .ty = .{ .class = .integer, .scale = 0 } };
    const wide: ?i64 = if (eql(name, "last_insert_id") or eql(name, "identity"))
        std.math.cast(i64, self.session.last_insert_id) orelse std.math.maxInt(i64)
    else if (eql(name, "warning_count"))
        self.session.warning_len
    else if (eql(name, "error_count")) @intFromBool(self.session.warning_len != 0 and self.session.warnings[self.session.warning_len - 1].failure) else if (eql(name, "pseudo_thread_id")) @intCast(self.connection_id) else null;
    if (wide) |number| {
        try self.print("({d})::bigint", .{number});
        return integer;
    }
    const index = session_module.variableIndex(name) orelse return self.fail(error.UndefinedSetting, "Unknown system variable '{s}'", .{name[0..@min(name.len, 64)]});
    var buffer: [256]u8 = undefined;
    const value = current(self, index, &buffer);
    switch (session_module.variables[index].kind) {
        .integer, .boolean => {
            try self.print("({s})", .{value});
            return if (std.fmt.parseInt(i64, value, 10)) |_| integer else |_| .{ .start = start, .ty = .{ .class = .decimal, .scale = 0 } };
        },
        .text => {
            try self.putString(value);
            try self.put("::text");
            return .{ .start = start, .ty = .{ .class = .string } };
        },
    }
}

fn wrongValue(self: *Translator, name: []const u8, value: []const u8) Error {
    return self.fail(error.InvalidSettingValue, "Variable '{s}' can't be set to the value of '{s}'", .{ name, value[0..@min(value.len, 100)] });
}

/// Gives a system variable `value` in this session. Engine statements it
/// needs are ended as steps.
pub fn apply(self: *Translator, index: u16, value_in: []const u8) Error!void {
    const variable = &session_module.variables[index];
    const name = variable.name;
    var value = value_in;
    if (variable.kind == .boolean) {
        if (eql(value, "ON") or eql(value, "TRUE") or std.mem.eql(u8, value, "1")) value = "1" else if (eql(value, "OFF") or eql(value, "FALSE") or std.mem.eql(u8, value, "0")) value = "0" else return wrongValue(self, name, value);
    }
    if (variable.kind == .integer) _ = std.fmt.parseInt(u64, value, 10) catch return self.fail(error.InvalidSettingValue, "Incorrect argument type to variable '{s}'", .{name});
    if (!variable.settable) return self.fail(error.InvalidSettingValue, "Variable '{s}' is a read only variable", .{name});
    var buffer: [256]u8 = undefined;
    const same = std.mem.eql(u8, value, current(self, index, &buffer));
    if (eql(name, "sql_mode")) {
        if (!self.session.mode.parse(value)) return wrongValue(self, name, value);
        return;
    }
    if (eql(name, "autocommit")) {
        self.control = if (value[0] == '1') .autocommit_on else .autocommit_off;
        return;
    }
    if (eql(name, "transaction_isolation") or eql(name, "tx_isolation")) {
        const levels = [_][]const u8{ "READ-UNCOMMITTED", "READ-COMMITTED", "REPEATABLE-READ", "SERIALIZABLE" };
        for (levels, 0..) |level, position| if (eql(level, value)) {
            self.session.isolation = @enumFromInt(position);
            return;
        };
        return wrongValue(self, name, value);
    }
    if (eql(name, "time_zone")) {
        if (eql(value, "SYSTEM")) {
            try self.put("SET TIME ZONE 'UTC'");
        } else if (calls.zoneOffset(value)) |_| {
            try self.print("SET TIME ZONE INTERVAL '{s}' HOUR TO MINUTE", .{value});
        } else {
            for (value) |byte| if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "/_+-", byte) == null) return self.fail(error.InvalidSettingValue, "Unknown or incorrect time zone: '{s}'", .{value[0..@min(value.len, 64)]});
            try self.print("SET TIME ZONE '{s}'", .{value});
        }
        try self.endStep(.side);
    } else if (eql(name, "foreign_key_checks")) {
        // As MySQL: neither checked now nor once it is on again.
        try self.put(if (value[0] == '1') "SET session_replication_role = 'origin'" else "SET session_replication_role = 'replica'");
        try self.endStep(.side);
    } else if (eql(name, "innodb_lock_wait_timeout")) {
        try self.print("SET lock_timeout = '{s}s'", .{value});
        try self.endStep(.side);
    } else if (eql(name, "max_execution_time")) {
        try self.print("SET statement_timeout = '{s}ms'", .{value});
        try self.endStep(.side);
        if (value[0] != '0') self.session.warn(1105, true, "max_execution_time bounds every statement here, not SELECT alone");
    } else if (!same) {
        // Settings whose other values would have to change what runs.
        const fixed = [_][]const u8{ "auto_increment_increment", "auto_increment_offset", "sql_auto_is_null", "sql_safe_updates", "sql_select_limit", "block_encryption_mode", "default_storage_engine", "default_tmp_storage_engine" };
        for (&fixed) |entry| if (eql(entry, name)) {
            // (a dump puts back what it read)
            return self.fail(error.UnsupportedStatement, "{s} = '{s}' is not supported", .{ name, value[0..@min(value.len, 64)] });
        };
        if (eql(name, "unique_checks") and value[0] == '0') self.session.warn(1105, true, "unique keys are always checked");
    }
    if (!self.session.setVariable(index, value)) return self.fail(error.ProgramLimitExceeded, "too many session variables are set (maximum {d})", .{session_module.override_count});
}

fn single(self: *const Translator) bool {
    const next = self.at + 1;
    return self.symbolAt(next, .comma) or self.tokens[next].kind == .end or self.symbolAt(next, .semicolon);
}

fn setStatement(self: *Translator) Error!void {
    self.kind = .done;
    const first = self.at;
    if (self.isWord("PASSWORD") or self.isWord("ROLE") or self.isWord("DEFAULT") or self.isWord("RESOURCE")) return self.unsupported("SET of accounts and roles");
    if (self.takeWord("NAMES")) {
        try names(self, true);
        if (!self.takeSymbol(.comma)) return self.expectEnd();
    } else if (self.takeWord("CHARSET") or self.takeWords("CHARACTER", "SET")) {
        try names(self, false);
        if (!self.takeSymbol(.comma)) return self.expectEnd();
    }
    while (true) {
        try assignment(self);
        if (!self.takeSymbol(.comma)) break;
    }
    try self.expectEnd();
    try independent(self, first);
    if (self.step_count != 0) self.kind = .statement;
    if (self.control != .none) {
        // autocommit and the rest of the list: the steps run first.
        if (self.step_count == 0) self.kind = .control;
    }
}

/// MySQL computes every value of a SET before it gives out the first; the
/// steps here go one by one. The two differ only when a value reads a
/// variable the same SET gave before it.
fn independent(self: *Translator, first: usize) Error!void {
    var at = first;
    var given = first;
    var depth: usize = 0;
    while (at < self.token_count) : (at += 1) {
        if (self.symbolAt(at, .lparen)) depth += 1;
        if (self.symbolAt(at, .rparen)) depth -|= 1;
        if (depth == 0 and self.symbolAt(at, .comma)) given = at;
        if (self.tokens[at].kind != .user_variable or self.symbolAt(at + 1, .assign)) continue;
        for (first..given) |before| {
            if (self.tokens[before].kind == .user_variable and self.symbolAt(before + 1, .assign) and eql(self.text(before), self.text(at)))
                return self.unsupported("SET that reads a variable it also sets (use two statements)");
        }
    }
}

fn names(self: *Translator, collate: bool) Error!void {
    var name: Name = .{};
    if (self.takeWord("DEFAULT")) {
        name.len = 7;
        @memcpy(name.bytes[0..7], "utf8mb4");
    } else {
        try self.nameAt(self.at, &name);
        self.at += 1;
    }
    if (!std.ascii.startsWithIgnoreCase(name.slice(), "utf8") and !eql(name.slice(), "ascii") and !eql(name.slice(), "latin1") and !eql(name.slice(), "binary"))
        return self.fail(error.UndefinedObject, "Unknown character set: '{s}'", .{name.slice()});
    for ([_][]const u8{ "character_set_client", "character_set_connection", "character_set_results" }) |variable| {
        if (!self.session.setVariable(session_module.variableIndex(variable).?, name.slice())) return self.fail(error.ProgramLimitExceeded, "too many session variables are set", .{});
    }
    if (collate and self.takeWord("COLLATE")) {
        try self.nameAt(self.at, &name);
        self.at += 1;
        if (!self.session.setVariable(session_module.variableIndex("collation_connection").?, name.slice())) return self.fail(error.ProgramLimitExceeded, "too many session variables are set", .{});
    }
}

fn isolationLevel(self: *Translator) Error!session_module.Isolation {
    if (self.takeWord("SERIALIZABLE")) return .serializable;
    if (self.takeWords("REPEATABLE", "READ")) return .repeatable_read;
    if (self.takeWords("READ", "COMMITTED")) return .read_committed;
    if (self.takeWords("READ", "UNCOMMITTED")) return .read_uncommitted;
    return self.syntax();
}

fn assignment(self: *Translator) Error!void {
    if (self.token().kind == .user_variable) {
        // SELECT mysql_set_variable(...): `=` is `:=` here.
        if (!self.symbolAt(self.at + 1, .eq) and !self.symbolAt(self.at + 1, .assign)) return self.syntax();
        self.tokens[self.at + 1].symbol = .assign;
        try self.put("SELECT ");
        const frame = try self.openFrame();
        defer self.closeFrame(frame);
        _ = try self.expression();
        return self.endStep(.side);
    }
    var global = false;
    var session_scope = false;
    var name: Name = .{};
    if (self.token().kind == .system_variable) {
        const text = std.mem.trim(u8, unscoped(self.text(self.at)[2..], &global), "`");
        if (text.len > name.bytes.len) return self.syntax();
        @memcpy(name.bytes[0..text.len], text);
        name.len = text.len;
        self.at += 1;
    } else {
        if (self.isWord("GLOBAL") or self.isWord("PERSIST") or self.isWord("PERSIST_ONLY")) {
            global = true;
            self.at += 1;
        } else if (self.isWord("SESSION") or self.isWord("LOCAL")) {
            session_scope = true;
            self.at += 1;
        }
        if (self.takeWord("TRANSACTION")) {
            if (global) return self.unsupported("SET GLOBAL TRANSACTION");
            while (true) {
                if (self.takeWords("ISOLATION", "LEVEL")) {
                    const level = try isolationLevel(self);
                    if (session_scope) self.session.isolation = level else self.session.next_isolation = level;
                } else if (self.takeWords("READ", "ONLY")) {
                    if (session_scope) try apply(self, session_module.variableIndex("transaction_read_only").?, "1") else self.session.next_read_only = true;
                } else if (self.takeWords("READ", "WRITE")) {
                    if (session_scope) try apply(self, session_module.variableIndex("transaction_read_only").?, "0") else self.session.next_read_only = false;
                } else return self.syntax();
                if (!self.takeSymbol(.comma)) return;
            }
        }
        try self.takeName(&name);
    }
    if (!self.takeSymbol(.eq) and !self.takeSymbol(.assign)) return self.syntax();
    const index = session_module.variableIndex(name.slice()) orelse return self.fail(error.UndefinedSetting, "Unknown system variable '{s}'", .{name.slice()});
    var buffer: [256]u8 = undefined;
    var value: ?[]const u8 = null;
    if (single(self)) switch (self.token().kind) {
        .word => {
            const word = self.text(self.at);
            value = if (eql(word, "DEFAULT")) session_module.variables[index].value else word;
            if (eql(word, "DEFAULT") and eql(session_module.variables[index].name, "sql_mode")) {
                const mode: session_module.Mode = .{};
                value = mode.text(&buffer);
            }
        },
        .string => value = try self.stringAt(self.at),
        .number => value = self.text(self.at),
        .user_variable => {
            const variable = self.session.state.find(self.text(self.at)[1..]);
            const kind = if (variable) |found| found.kind else .null_value;
            if (kind == .null_value) return wrongValue(self, name.slice(), "NULL");
            value = variable.?.slice();
        },
        .system_variable => {
            var ignored = false;
            const other = std.mem.trim(u8, unscoped(self.text(self.at)[2..], &ignored), "`");
            const from = session_module.variableIndex(other) orelse return self.fail(error.UndefinedSetting, "Unknown system variable '{s}'", .{other[0..@min(other.len, 64)]});
            value = current(self, from, &buffer);
        },
        else => {},
    };
    if (value) |text| {
        self.at += 1;
        if (global) {
            var now: [256]u8 = undefined;
            const existing = current(self, index, &now);
            if (eql(existing, text)) return;
            return self.unsupported("SET GLOBAL (start the server with its options instead)");
        }
        // `text` may be in `temp`, which apply does not write.
        return apply(self, index, text);
    }
    if (global) return self.unsupported("SET GLOBAL (start the server with its options instead)");
    for (self.steps[0..self.step_count]) |*step| if (step.kind == .variable) return self.unsupported("SET of several system variables to expressions");
    try self.put("SELECT ");
    const frame = try self.openFrame();
    defer self.closeFrame(frame);
    try self.convert(try self.expression(), .text);
    self.variable = index;
    try self.endStep(.variable);
}

// ---- SHOW ---------------------------------------------------------------

const Builder = struct {
    t: *Translator,
    len: usize = 0,

    fn add(self: *Builder, bytes: []const u8) Error!void {
        if (bytes.len > self.t.rewrite.len - self.len) return self.t.fail(error.ProgramLimitExceeded, "the SHOW statement is too long", .{});
        @memcpy(self.t.rewrite[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }

    fn literal(self: *Builder, value: []const u8) Error!void {
        try self.add("'");
        for (value) |byte| {
            if (byte == '\'' or (byte == '\\' and self.t.backslash())) try self.add(&.{byte});
            try self.add(&.{byte});
        }
        try self.add("'");
    }

    fn name(self: *Builder, value: []const u8) Error!void {
        try self.add("`");
        for (value) |byte| {
            if (byte == '`') try self.add("`");
            try self.add(&.{byte});
        }
        try self.add("`");
    }

    /// Runs the text as this statement.
    fn finish(self: *Builder) Error!void {
        const t = self.t;
        t.source = t.rewrite[0..self.len];
        const mode = &t.session.mode;
        t.token_count = lexer.tokenize(t.source, !mode.no_backslash_escapes, mode.ansi_quotes, &t.tokens, &t.fail_at) catch return t.fail(error.Syntax, "the SHOW statement's condition cannot be read", .{});
        t.at = 0;
        try t.query(false);
        try t.expectEnd();
        try t.endStep(.main);
    }
};

/// Wraps `inner` (already in the builder after "SELECT * FROM (") with the
/// statement's LIKE or WHERE and runs it.
fn filtered(self: *Translator, builder: *Builder, column: []const u8) Error!void {
    try builder.add(") AS `$show`");
    if (self.takeWord("LIKE")) {
        if (self.token().kind != .string) return self.syntax();
        try builder.add(" WHERE ");
        try builder.name(column);
        try builder.add(" LIKE ");
        try builder.add(self.text(self.at));
        self.at += 1;
        try self.expectEnd();
    } else if (self.isWord("WHERE")) {
        const from = self.token().start;
        while (!self.atEnd()) self.at += 1;
        try builder.add(" ");
        try builder.add(self.source[from..self.tokens[self.at].start]);
    } else try self.expectEnd();
    try builder.finish();
}

/// `{FROM | IN} name`.
fn fromName(self: *Translator, out: *Name) Error!bool {
    if (!self.takeWord("FROM") and !self.takeWord("IN")) return false;
    try self.takeName(out);
    return true;
}

fn databaseShown(self: *Translator, given: *const Name) Error![]const u8 {
    const name = if (given.len != 0) given.slice() else self.session.databaseName();
    if (name.len == 0) return "ramsql";
    if (eql(name, "information_schema") or eql(name, "ramsql")) return name;
    if (!self.catalog.schema_exists(self.catalog.ptr, self.schemaOf(name))) return self.fail(error.UndefinedSchema, "Unknown database '{s}'", .{name});
    return name;
}

const Shown = struct { table: TableName = .{}, database: Name = .{} };

/// `{FROM | IN} table [{FROM | IN} database]` of a table that exists.
fn shownTable(self: *Translator, out: *Shown) Error!void {
    if (!self.takeWord("FROM") and !self.takeWord("IN")) return self.syntax();
    try self.takeTable(&out.table);
    var name: Name = .{};
    if (try fromName(self, &name)) {
        out.table.database = name;
        out.table.temporary = false;
        out.table.slot = self.catalog.find(self.catalog.ptr, self.schemaOf(name.slice()), out.table.name.slice());
    }
    try known(self, out);
}

fn known(self: *Translator, out: *Shown) Error!void {
    if (out.table.slot == null) return self.noTable(&out.table);
    if (out.table.temporary) return self.unsupported("SHOW or DESCRIBE of a temporary table");
    const shown = try databaseShown(self, &out.table.database);
    @memcpy(out.database.bytes[0..shown.len], shown);
    out.database.len = shown.len;
}

fn condition(builder: *Builder, shown: *const Shown) Error!void {
    try builder.add(" WHERE TABLE_SCHEMA = ");
    try builder.literal(shown.database.slice());
    try builder.add(" AND TABLE_NAME = ");
    try builder.literal(shown.table.name.slice());
}

fn columnsQuery(self: *Translator, shown: *const Shown, full: bool, builder: *Builder) Error!void {
    _ = self;
    try builder.add("SELECT * FROM (SELECT COLUMN_NAME AS `Field`, COLUMN_TYPE AS `Type`, ");
    if (full) try builder.add("COLLATION_NAME AS `Collation`, ");
    try builder.add("IS_NULLABLE AS `Null`, COLUMN_KEY AS `Key`, COLUMN_DEFAULT AS `Default`, EXTRA AS `Extra`");
    if (full) try builder.add(", PRIVILEGES AS `Privileges`, COLUMN_COMMENT AS `Comment`");
    try builder.add(" FROM information_schema.COLUMNS");
    try condition(builder, shown);
    try builder.add(" ORDER BY ORDINAL_POSITION");
}

/// SHOW of an information_schema table with renamed columns.
fn listing(self: *Translator, columns: []const u8, table: []const u8, order: []const u8, column: []const u8) Error!void {
    var builder: Builder = .{ .t = self };
    try builder.add("SELECT * FROM (SELECT ");
    try builder.add(columns);
    try builder.add(" FROM information_schema.");
    try builder.name(table);
    if (order.len != 0) {
        try builder.add(" ORDER BY ");
        try builder.add(order);
    }
    return filtered(self, &builder, column);
}

fn showStatement(self: *Translator) Error!void {
    _ = self.takeWord("EXTENDED");
    const full = self.takeWord("FULL");
    if (!self.takeWord("GLOBAL")) if (!self.takeWord("SESSION")) {
        _ = self.takeWord("LOCAL");
    };
    var builder: Builder = .{ .t = self };
    if (self.takeWord("DATABASES") or self.takeWord("SCHEMAS")) return listing(self, "SCHEMA_NAME AS `Database`", "SCHEMATA", "SCHEMA_NAME", "Database");
    if (self.takeWord("TABLES")) {
        var given: Name = .{};
        _ = try fromName(self, &given);
        const shown = try databaseShown(self, &given);
        // The column is named after the database (and LIKE's pattern).
        var header: [64]u8 = undefined;
        var column: []const u8 = std.fmt.bufPrint(&header, "Tables_in_{s}", .{shown[0..@min(shown.len, 54)]}) catch unreachable;
        if (self.isWord("LIKE") and self.tokens[self.at + 1].kind == .string) {
            const pattern = try self.stringAt(self.at + 1);
            var longer: [64]u8 = undefined;
            if (std.fmt.bufPrint(&longer, "{s} ({s})", .{ column, pattern })) |text| {
                @memcpy(header[0..text.len], text);
                column = header[0..text.len];
            } else |_| {}
        }
        try builder.add("SELECT * FROM (SELECT TABLE_NAME AS ");
        try builder.name(column);
        if (full) try builder.add(", TABLE_TYPE AS `Table_type`");
        try builder.add(" FROM information_schema.TABLES WHERE TABLE_SCHEMA = ");
        try builder.literal(shown);
        try builder.add(" ORDER BY TABLE_NAME");
        return filtered(self, &builder, column);
    }
    if (self.takeWords("TABLE", "STATUS")) {
        var given: Name = .{};
        _ = try fromName(self, &given);
        const shown = try databaseShown(self, &given);
        try builder.add("SELECT * FROM (SELECT TABLE_NAME AS `Name`, ENGINE AS `Engine`, VERSION AS `Version`, ROW_FORMAT AS `Row_format`, TABLE_ROWS AS `Rows`, AVG_ROW_LENGTH AS `Avg_row_length`, DATA_LENGTH AS `Data_length`, MAX_DATA_LENGTH AS `Max_data_length`, INDEX_LENGTH AS `Index_length`, DATA_FREE AS `Data_free`, AUTO_INCREMENT AS `Auto_increment`, CREATE_TIME AS `Create_time`, UPDATE_TIME AS `Update_time`, CHECK_TIME AS `Check_time`, TABLE_COLLATION AS `Collation`, CHECKSUM AS `Checksum`, CREATE_OPTIONS AS `Create_options`, TABLE_COMMENT AS `Comment` FROM information_schema.TABLES WHERE TABLE_SCHEMA = ");
        try builder.literal(shown);
        try builder.add(" ORDER BY TABLE_NAME");
        return filtered(self, &builder, "Name");
    }
    if (self.takeWord("COLUMNS") or self.takeWord("FIELDS")) {
        var shown: Shown = .{};
        try shownTable(self, &shown);
        try columnsQuery(self, &shown, full, &builder);
        return filtered(self, &builder, "Field");
    }
    if (self.takeWord("INDEX") or self.takeWord("INDEXES") or self.takeWord("KEYS")) {
        var shown: Shown = .{};
        try shownTable(self, &shown);
        try builder.add("SELECT * FROM (SELECT TABLE_NAME AS `Table`, NON_UNIQUE AS `Non_unique`, INDEX_NAME AS `Key_name`, SEQ_IN_INDEX AS `Seq_in_index`, COLUMN_NAME AS `Column_name`, `COLLATION` AS `Collation`, CARDINALITY AS `Cardinality`, SUB_PART AS `Sub_part`, PACKED AS `Packed`, NULLABLE AS `Null`, INDEX_TYPE AS `Index_type`, `COMMENT` AS `Comment`, INDEX_COMMENT AS `Index_comment`, IS_VISIBLE AS `Visible`, EXPRESSION AS `Expression` FROM information_schema.STATISTICS");
        try condition(&builder, &shown);
        try builder.add(" ORDER BY NON_UNIQUE, CASE WHEN INDEX_NAME = 'PRIMARY' THEN 0 ELSE 1 END, INDEX_NAME, SEQ_IN_INDEX");
        return filtered(self, &builder, "Key_name");
    }
    if (self.takeWord("CREATE")) {
        if (self.takeWord("DATABASE") or self.takeWord("SCHEMA")) {
            _ = try notExists(self);
            var name: Name = .{};
            try self.takeName(&name);
            try self.expectEnd();
            const shown = try databaseShown(self, &name);
            try self.put("SELECT ");
            try self.putString(shown);
            try self.put("::text AS \"Database\", ");
            var text: [200]u8 = undefined;
            try self.putString(std.fmt.bufPrint(&text, "CREATE DATABASE `{s}` /*!40100 DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci */", .{shown}) catch unreachable);
            try self.put("::text AS \"Create Database\"");
            return self.endStep(.main);
        }
        const view = self.takeWord("VIEW");
        if (!view and !self.takeWord("TABLE")) return self.unsupported("SHOW CREATE of routines, triggers and users");
        var table: TableName = .{};
        try self.takeTable(&table);
        try self.expectEnd();
        const slot = table.slot orelse return self.noTable(&table);
        return createText(self, slot, view);
    }
    if (self.takeWord("VARIABLES")) return listing(self, "VARIABLE_NAME AS `Variable_name`, VARIABLE_VALUE AS `Value`", "$variables", "VARIABLE_NAME", "Variable_name");
    if (self.takeWord("STATUS")) return listing(self, "VARIABLE_NAME AS `Variable_name`, VARIABLE_VALUE AS `Value`", "$status", "VARIABLE_NAME", "Variable_name");
    if (self.takeWord("COLLATION")) return listing(self, "COLLATION_NAME AS `Collation`, CHARACTER_SET_NAME AS `Charset`, ID AS `Id`, IS_DEFAULT AS `Default`, IS_COMPILED AS `Compiled`, SORTLEN AS `Sortlen`, PAD_ATTRIBUTE AS `Pad_attribute`", "COLLATIONS", "COLLATION_NAME", "Collation");
    if (self.takeWord("CHARSET") or self.takeWords("CHARACTER", "SET")) return listing(self, "CHARACTER_SET_NAME AS `Charset`, DESCRIPTION AS `Description`, DEFAULT_COLLATE_NAME AS `Default collation`, MAXLEN AS `Maxlen`", "CHARACTER_SETS", "CHARACTER_SET_NAME", "Charset");
    if (self.takeWord("ENGINES") or self.takeWords("STORAGE", "ENGINES")) return listing(self, "ENGINE AS `Engine`, SUPPORT AS `Support`, `COMMENT` AS `Comment`, TRANSACTIONS AS `Transactions`, XA AS `XA`, SAVEPOINTS AS `Savepoints`", "ENGINES", "", "Engine");
    if (self.takeWord("PROCESSLIST")) return listing(self, "ID AS `Id`, USER AS `User`, HOST AS `Host`, DB AS `db`, COMMAND AS `Command`, TIME AS `Time`, STATE AS `State`, INFO AS `Info`", "PROCESSLIST", "ID", "User");
    if (self.takeWord("PLUGINS")) return listing(self, "PLUGIN_NAME AS `Name`, PLUGIN_STATUS AS `Status`, PLUGIN_TYPE AS `Type`, PLUGIN_LIBRARY AS `Library`, PLUGIN_LICENSE AS `License`", "PLUGINS", "", "Name");
    if (self.takeWord("TRIGGERS")) {
        var given: Name = .{};
        _ = try fromName(self, &given);
        return listing(self, "TRIGGER_NAME AS `Trigger`, EVENT_MANIPULATION AS `Event`, EVENT_OBJECT_TABLE AS `Table`, ACTION_STATEMENT AS `Statement`, ACTION_TIMING AS `Timing`, CREATED AS `Created`, SQL_MODE AS `sql_mode`, DEFINER AS `Definer`", "TRIGGERS", "", "Trigger");
    }
    if (self.takeWord("EVENTS")) {
        var given: Name = .{};
        _ = try fromName(self, &given);
        return listing(self, "EVENT_SCHEMA AS `Db`, EVENT_NAME AS `Name`, DEFINER AS `Definer`, STATUS AS `Status`", "EVENTS", "", "Name");
    }
    if (self.takeWords("PROCEDURE", "STATUS") or self.takeWords("FUNCTION", "STATUS")) return listing(self, "ROUTINE_SCHEMA AS `Db`, ROUTINE_NAME AS `Name`, ROUTINE_TYPE AS `Type`, DEFINER AS `Definer`, LAST_ALTERED AS `Modified`, CREATED AS `Created`, ROUTINE_COMMENT AS `Comment`", "ROUTINES", "", "Name");
    if (self.isWord("WARNINGS") or self.isWord("ERRORS")) {
        const failures = self.isWord("ERRORS");
        self.at += 1;
        try builder.add("SELECT LEVEL AS `Level`, CODE AS `Code`, MESSAGE AS `Message` FROM information_schema.");
        try builder.name(if (failures) "$errors" else "$warnings");
        if (self.isWord("LIMIT")) {
            const from = self.token().start;
            while (!self.atEnd()) self.at += 1;
            try builder.add(" ");
            try builder.add(self.source[from..self.tokens[self.at].start]);
        }
        try self.expectEnd();
        return builder.finish();
    }
    if (self.takeWord("COUNT")) {
        try self.expectSymbol(.lparen);
        try self.expectSymbol(.star);
        try self.expectSymbol(.rparen);
        const failures = self.takeWord("ERRORS");
        if (!failures) try self.expectWord("WARNINGS");
        try self.expectEnd();
        try self.put("SELECT ");
        _ = try systemVariable(self, if (failures) "error_count" else "warning_count");
        try self.put(if (failures) " AS \"@@session.error_count\"" else " AS \"@@session.warning_count\"");
        return self.endStep(.main);
    }
    if (self.isWord("GRANTS") or self.isWord("PRIVILEGES") or self.isWord("MASTER") or self.isWord("SLAVE") or self.isWord("REPLICA") or self.isWord("REPLICAS") or self.isWord("BINARY") or self.isWord("BINLOG") or self.isWord("OPEN") or self.isWord("PROFILE") or self.isWord("PROFILES") or self.isWord("ENGINE") or self.isWord("RELAYLOG")) return self.unsupported("SHOW of grants, replication, profiles and engine internals");
    return self.syntax();
}

fn notExists(self: *Translator) Error!bool {
    if (!self.takeWord("IF")) return false;
    try self.expectWord("NOT");
    try self.expectWord("EXISTS");
    return true;
}

// ---- SHOW CREATE TABLE --------------------------------------------------

/// MySQL's name of an index of `table`.
fn keyName(name: []const u8) []const u8 {
    const dot = std.mem.indexOfScalar(u8, name, '.') orelse return name;
    return name[dot + 1 ..];
}

fn quoted(out: *dates.Writer, name: []const u8) void {
    out.byte('`');
    for (name) |byte| {
        if (byte == '`') out.byte('`');
        out.byte(byte);
    }
    out.byte('`');
}

fn string(out: *dates.Writer, value: []const u8) void {
    out.byte('\'');
    for (value) |byte| {
        if (byte == '\'') out.byte('\'');
        if (byte == '\\') out.byte('\\');
        out.byte(byte);
    }
    out.byte('\'');
}

fn createView(self: *Translator, slot: u32) Error!void {
    const catalog = &self.catalog;
    const table_name = catalog.table_name(catalog.ptr, slot);
    var name: [160]u8 = undefined;
    var out: dates.Writer = .{ .buffer = &name };
    out.text("CREATE VIEW ");
    quoted(&out, table_name);
    out.text(" AS ");
    try self.put("SELECT ");
    try self.putString(table_name);
    try self.put("::text AS \"View\", ");
    try self.putString(out.slice());
    // The definition is the engine's: PostgreSQL's spelling of the query.
    try self.put(" || pg_get_viewdef(c.oid) AS \"Create View\", 'utf8mb4'::text AS \"character_set_client\", 'utf8mb4_0900_ai_ci'::text AS \"collation_connection\" FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = ");
    try self.putString(catalog.schema(catalog.ptr, slot));
    try self.put(" AND c.relname = ");
    try self.putString(table_name);
    return self.endStep(.main);
}

fn createText(self: *Translator, slot: u32, view: bool) Error!void {
    const catalog = &self.catalog;
    const relkind = catalog.relkind(catalog.ptr, slot);
    const table_name = catalog.table_name(catalog.ptr, slot);
    const is_view = relkind == 'v' or relkind == 'm';
    if (view and !is_view) return self.fail(error.WrongObjectType, "'{s}' is not VIEW", .{table_name});
    if (is_view) return createView(self, slot);
    // The text is built in `temp`, then quoted into the statement.
    var out: dates.Writer = .{ .buffer = &self.temp };
    out.text("CREATE TABLE ");
    quoted(&out, table_name);
    out.text(" (\n");
    const count = catalog.columns(catalog.ptr, slot);
    var collation: []const u8 = "";
    for (0..count) |index| {
        var column: model.Column = .{};
        catalog.column(catalog.ptr, slot, index, &column);
        if (index != 0) out.text(",\n");
        out.text("  ");
        quoted(&out, column.name);
        out.byte(' ');
        // The type may be as long as an ENUM's labels.
        const room = out.buffer[out.len..];
        const kind = catalog.column_type(catalog.ptr, slot, index, room);
        out.len += kind.len;
        if (column.ty.class == .string) {
            const name = if (column.collation.len == 0) "utf8mb4_bin" else column.collation;
            if (collation.len == 0) collation = name else if (!eql(collation, name)) {
                out.text(" COLLATE ");
                out.text(name);
            }
        }
        if (column.generated) {
            out.text(" GENERATED ALWAYS AS (");
            out.text(column.default_text);
            out.text(") STORED");
        }
        if (column.not_null) out.text(" NOT NULL") else if (column.ty.class == .timestamp) out.text(" NULL");
        if (column.auto_increment) {
            out.text(" AUTO_INCREMENT");
        } else if (column.has_default) {
            out.text(" DEFAULT ");
            const from = out.len;
            if (functions.defaultText(column.default_text, &out)) {
                if (!std.mem.startsWith(u8, out.buffer[from..out.len], "CURRENT_TIMESTAMP")) {
                    out.len = from;
                    out.byte('(');
                    _ = functions.defaultText(column.default_text, &out);
                    out.byte(')');
                }
            } else {
                // Values are quoted, as MySQL prints them.
                var value: [256]u8 = undefined;
                const length = @min(out.len - from, value.len);
                @memcpy(value[0..length], out.buffer[from..][0..length]);
                out.len = from;
                if (length == 4 and eql(value[0..4], "NULL")) out.text("NULL") else string(&out, value[0..length]);
            }
        } else if (!column.not_null and !column.generated and column.ty.class != .binary and column.ty.class != .json and !(column.ty.class == .string and column.length == 0)) out.text(" DEFAULT NULL");
        if (column.on_update) {
            out.text(" ON UPDATE CURRENT_TIMESTAMP");
            if (column.precision != 0) {
                out.byte('(');
                out.padded(column.precision, 1);
                out.byte(')');
            }
        }
        const comment = catalog.comment(catalog.ptr, slot, index);
        if (comment.len != 0) {
            out.text(" COMMENT ");
            string(&out, comment);
        }
    }
    var key: model.Key = .{};
    var position: usize = 0;
    while (catalog.key(catalog.ptr, slot, position, &key)) : (position += 1) {
        const name = keyName(key.name);
        if (key.kind == .unique and std.mem.eql(u8, name, "PRIMARY")) continue;
        out.text(",\n  ");
        switch (key.kind) {
            .primary => out.text("PRIMARY KEY "),
            .unique => {
                out.text("UNIQUE KEY ");
                quoted(&out, name);
                out.byte(' ');
            },
            .plain => {
                out.text("KEY ");
                quoted(&out, name);
                out.byte(' ');
            },
            .foreign => {
                out.text("CONSTRAINT ");
                quoted(&out, key.name);
                out.text(" FOREIGN KEY ");
            },
            .check => {
                out.text("CONSTRAINT ");
                quoted(&out, key.name);
                out.text(" CHECK (");
                out.text(key.expression);
                out.byte(')');
                if (!key.enforced) out.text(" /*!80016 NOT ENFORCED */");
                continue;
            },
        }
        out.byte('(');
        for (0..key.count) |element| {
            if (element != 0) out.byte(',');
            if (key.plain[element]) {
                quoted(&out, key.elements[element]);
            } else if (functions.keyPart(key.elements[element])) |part| {
                quoted(&out, part.name);
                if (part.prefix != 0) {
                    out.byte('(');
                    out.padded(part.prefix, 1);
                    out.byte(')');
                }
            } else {
                out.byte('(');
                out.text(key.elements[element]);
                out.byte(')');
            }
        }
        out.byte(')');
        if (key.kind != .foreign) continue;
        out.text(" REFERENCES ");
        if (!std.mem.eql(u8, key.other_schema, catalog.schema(catalog.ptr, slot))) {
            quoted(&out, if (std.mem.eql(u8, key.other_schema, "public")) "ramsql" else key.other_schema);
            out.byte('.');
        }
        quoted(&out, key.other);
        out.text(" (");
        for (0..key.count) |element| {
            if (element != 0) out.byte(',');
            quoted(&out, key.other_elements[element]);
        }
        out.byte(')');
        if (key.on_delete.len != 0) {
            out.text(" ON DELETE ");
            out.text(key.on_delete);
        }
        if (key.on_update.len != 0) {
            out.text(" ON UPDATE ");
            out.text(key.on_update);
        }
    }
    out.text("\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=");
    out.text(if (collation.len == 0) "utf8mb4_0900_ai_ci" else collation);
    const comment = catalog.comment(catalog.ptr, slot, count);
    if (comment.len != 0) {
        out.text(" COMMENT=");
        string(&out, comment);
    }
    if (out.full) return self.fail(error.ProgramLimitExceeded, "the table's definition is too long to show", .{});
    try self.put("SELECT ");
    try self.putString(table_name);
    try self.put("::text AS \"Table\", ");
    try self.putString(out.slice());
    try self.put("::text AS \"Create Table\"");
    return self.endStep(.main);
}

// ---- statements ---------------------------------------------------------

fn describeTable(self: *Translator) Error!void {
    var shown: Shown = .{};
    try self.takeTable(&shown.table);
    try known(self, &shown);
    var builder: Builder = .{ .t = self };
    try columnsQuery(self, &shown, false, &builder);
    try builder.add(") AS `$show`");
    if (!self.atEnd()) {
        // DESCRIBE table column | 'pattern'
        if (self.token().kind == .string) {
            try builder.add(" WHERE `Field` LIKE ");
            try builder.add(self.text(self.at));
            self.at += 1;
        } else {
            var column: Name = .{};
            try self.takeName(&column);
            try builder.add(" WHERE `Field` = ");
            try builder.literal(column.slice());
        }
        try self.expectEnd();
    }
    try builder.finish();
}

/// EXPLAIN: the plan of the statement that really runs, as text.
fn explain(self: *Translator) Error!void {
    const analyze = self.takeWord("ANALYZE");
    var json = false;
    if (self.takeWord("FORMAT")) {
        try self.expectSymbol(.eq);
        if (self.takeWord("JSON")) json = true else if (!self.takeWord("TREE") and !self.takeWord("TRADITIONAL")) return self.syntax();
    }
    const prefix = if (analyze and json) "EXPLAIN (ANALYZE, FORMAT JSON) " else if (analyze) "EXPLAIN ANALYZE " else if (json) "EXPLAIN (FORMAT JSON) " else "EXPLAIN ";
    if (self.queryAt(self.at)) {
        try self.query(false);
        try self.expectEnd();
        try self.endStep(.main);
    } else if (self.isWord("INSERT") or self.isWord("REPLACE")) {
        try dml.insert(self);
    } else if (self.isWord("UPDATE")) {
        try dml.update(self);
    } else if (self.isWord("DELETE")) {
        try dml.delete(self);
    } else return self.syntax();
    if (self.step_count != 1) return self.unsupported("EXPLAIN of a statement that runs as several");
    try self.insertAt(0, prefix);
    self.steps[0].len += prefix.len;
    self.steps[0].kind = .main;
    self.upsert_rows = 0;
}

fn chain(self: *Translator) Error!bool {
    _ = self.takeWord("WORK");
    var chained = false;
    if (self.takeWord("AND")) {
        chained = !self.takeWord("NO");
        try self.expectWord("CHAIN");
    }
    if (self.takeWord("NO")) try self.expectWord("RELEASE") else if (self.isWord("RELEASE")) return self.unsupported("COMMIT or ROLLBACK ... RELEASE");
    try self.expectEnd();
    return chained;
}

/// Reads one statement of this file; false when it is none.
pub fn statement(self: *Translator) Error!bool {
    if (self.takeWord("SHOW")) {
        try showStatement(self);
        return true;
    }
    if (self.isWord("DESCRIBE") or self.isWord("DESC") or self.isWord("EXPLAIN")) {
        self.at += 1;
        const verb = self.isWord("ANALYZE") or self.isWord("FORMAT") or self.queryAt(self.at) or ((self.isWord("INSERT") or self.isWord("REPLACE") or self.isWord("UPDATE") or self.isWord("DELETE")) and !(self.tokens[self.at + 1].kind == .end));
        if (verb) try explain(self) else try describeTable(self);
        return true;
    }
    if (self.takeWord("SET")) {
        try setStatement(self);
        return true;
    }
    if (self.takeWord("USE")) {
        var name: Name = .{};
        try self.takeName(&name);
        try self.expectEnd();
        _ = try databaseShown(self, &name);
        if (!self.session.setDatabase(name.slice())) return self.syntax();
        self.kind = .done;
        return true;
    }
    if (self.takeWord("BEGIN")) {
        _ = self.takeWord("WORK");
        try self.expectEnd();
        self.kind = .control;
        self.control = .begin;
        return true;
    }
    if (self.takeWords("START", "TRANSACTION")) {
        self.kind = .control;
        self.control = .begin;
        while (!self.atEnd()) {
            if (self.takeWord("WITH")) {
                try self.expectWord("CONSISTENT");
                try self.expectWord("SNAPSHOT");
            } else if (self.takeWords("READ", "ONLY")) {
                self.control = .begin_read_only;
            } else if (!self.takeWords("READ", "WRITE")) return self.syntax();
            _ = self.takeSymbol(.comma);
        }
        return true;
    }
    if (self.takeWord("COMMIT")) {
        self.control = if (try chain(self)) .commit_chain else .commit;
        self.kind = .control;
        return true;
    }
    if (self.takeWord("ROLLBACK")) {
        const word: usize = if (self.isWord("WORK")) 1 else 0;
        if (self.wordAt(self.at + word, "TO")) {
            self.at += word + 1;
            _ = self.takeWord("SAVEPOINT");
            try savepoint(self, "ROLLBACK TO SAVEPOINT ", true);
            return true;
        }
        self.control = if (try chain(self)) .rollback_chain else .rollback;
        self.kind = .control;
        return true;
    }
    if (self.takeWord("SAVEPOINT")) {
        try savepoint(self, "SAVEPOINT ", false);
        return true;
    }
    if (self.takeWords("RELEASE", "SAVEPOINT")) {
        try savepoint(self, "RELEASE SAVEPOINT ", true);
        return true;
    }
    if (self.takeWord("LOCK")) {
        if (!self.takeWord("TABLES") and !self.takeWord("TABLE")) return self.unsupported("LOCK INSTANCE");
        while (true) {
            var table: TableName = .{};
            try self.takeTable(&table);
            if (table.slot == null) return self.noTable(&table);
            if (self.takeWord("AS")) self.at += 1;
            if (self.isName(self.at) and !self.isWord("READ") and !self.isWord("WRITE") and !self.isWord("LOW_PRIORITY")) self.at += 1;
            _ = self.takeWord("LOW_PRIORITY");
            if (self.takeWord("READ")) _ = self.takeWord("LOCAL") else try self.expectWord("WRITE");
            if (!self.takeSymbol(.comma)) break;
        }
        try self.expectEnd();
        // A dump's own bracket: each of its statements is atomic anyway.
        self.session.warn(1105, false, "LOCK TABLES takes no lock here; use a transaction and SELECT ... FOR UPDATE");
        self.kind = .control;
        self.control = .commit;
        return true;
    }
    if (self.takeWord("UNLOCK")) {
        if (!self.takeWord("TABLES")) try self.expectWord("TABLE");
        try self.expectEnd();
        self.kind = .done;
        return true;
    }
    if (self.takeWord("DO")) {
        const frame = try self.openFrame();
        defer self.closeFrame(frame);
        try self.put("SELECT ");
        while (true) {
            _ = try self.expression();
            if (!self.takeSymbol(.comma)) break;
            try self.put(", ");
        }
        try self.expectEnd();
        try self.endStep(.side);
        return true;
    }
    if (self.isWord("ANALYZE") or self.isWord("OPTIMIZE")) {
        const optimize = self.isWord("OPTIMIZE");
        self.at += 1;
        if (!self.takeWord("NO_WRITE_TO_BINLOG")) _ = self.takeWord("LOCAL");
        if (!self.takeWord("TABLES")) try self.expectWord("TABLE");
        try maintain(self, optimize);
        return true;
    }
    if (self.takeWord("FLUSH")) {
        if (!self.isWord("TABLES") and !self.isWord("TABLE") and !self.isWord("PRIVILEGES")) return self.unsupported("FLUSH of this kind");
        if (self.takeWord("PRIVILEGES")) try self.expectEnd() else {
            self.at += 1;
            if (!self.atEnd()) return self.unsupported("FLUSH TABLES ... WITH READ LOCK or FOR EXPORT");
        }
        // Nothing is cached apart from the catalog: privileges and
        // tables are read from it by every statement.
        self.kind = .done;
        return true;
    }
    if (self.isWord("CHECK") or self.isWord("REPAIR") or self.isWord("CHECKSUM")) return self.unsupported("CHECK, REPAIR and CHECKSUM TABLE");
    if (self.isWord("GRANT") or self.isWord("REVOKE")) return self.unsupported("GRANT and REVOKE (manage roles through the PostgreSQL listener)");
    if (self.isWord("CALL") or self.isWord("PREPARE") or self.isWord("EXECUTE") or self.isWord("DEALLOCATE") or self.isWord("LOAD") or self.isWord("HANDLER") or self.isWord("XA") or self.isWord("KILL") or self.isWord("INSTALL")) return self.unsupported("statement of this kind");
    return false;
}

fn savepoint(self: *Translator, words: []const u8, must_exist: bool) Error!void {
    var name: Name = .{};
    try self.takeName(&name);
    try self.expectEnd();
    if (!self.in_transaction and self.autocommit) {
        // Each statement is its own transaction: the name is gone.
        if (must_exist) return self.fail(error.SavepointNotFound, "SAVEPOINT {s} does not exist", .{name.slice()});
        self.kind = .done;
        return;
    }
    try self.put(words);
    try self.putName(name.slice());
    try self.endStep(.main);
}

/// ANALYZE TABLE and OPTIMIZE TABLE (which InnoDB turns into the former).
fn maintain(self: *Translator, optimize: bool) Error!void {
    const first = self.at;
    var count: usize = 0;
    while (true) : (count += 1) {
        var table: TableName = .{};
        try self.takeTable(&table);
        if (table.slot == null) return self.noTable(&table);
        try self.put("ANALYZE ");
        try self.putTable(&table);
        try self.endStep(.side);
        if (!self.takeSymbol(.comma)) break;
    }
    if (self.isWord("UPDATE") or self.isWord("DROP")) return self.unsupported("ANALYZE TABLE ... HISTOGRAM");
    try self.expectEnd();
    self.at = first;
    try self.put("SELECT * FROM (VALUES ");
    var row: usize = 0;
    while (true) : (row += 1) {
        var table: TableName = .{};
        try self.takeTable(&table);
        const text = if (table.database.len == 0) (if (self.session.database_len == 0) "ramsql" else self.session.databaseName()) else table.database.slice();
        var name: [130]u8 = undefined;
        const full = std.fmt.bufPrint(&name, "{s}.{s}", .{ text, table.name.slice() }) catch unreachable;
        if (optimize) {
            try self.put(if (row == 0) "(" else ", (");
            try self.putString(full);
            try self.put("::text, 'optimize'::text, 'note'::text, 'Table does not support optimize, doing analyze instead'::text), (");
        } else try self.put(if (row == 0) "(" else ", (");
        try self.putString(full);
        try self.put(if (optimize) "::text, 'optimize'::text, 'status'::text, 'OK'::text)" else "::text, 'analyze'::text, 'status'::text, 'OK'::text)");
        if (!self.takeSymbol(.comma)) break;
    }
    try self.put(") AS v(\"Table\", \"Op\", \"Msg_type\", \"Msg_text\")");
    try self.endStep(.main);
}
