//! DDL expression contracts (round 21, ddl lane): extended statistics on
//! expressions, reg type and vector columns, tableoid in generated columns,
//! an overflow of a virtual column raised when it is read, partition keys
//! over the table's own row, the uses of a composite type that refuse ALTER
//! TYPE, and the relation file number functions. Expected values and
//! messages are PostgreSQL 18.7's (its regression suite's expected output:
//! stats_ext, generated_stored, generated_virtual, create_table,
//! create_table_like, alter_table, alter_column_type, inherit). Every
//! committed record is applied to a replica that must answer each probe as
//! the primary does. The assertion counter proves this suite ran.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 16, .columns = 16, .rows_per_table = 32, .work_rows = 192, .name_bytes = 63, .text_bytes = 512, .nulls_first_ascending = false, .integer_bits = 32, .transactions = 4, .sequences = 8, .schemas = 8, .expr_nodes = 1024 });

var assertions: usize = 0;
var db: DB = .{};
var replica: DB = .{};
var scratch: DB.ReplayScratch = .{};
var record: [65536]u8 = undefined;
var records_applied: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("ddl-expressions contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.DdlExpressionsContractFailed;
    }
}

var text_buffer: [16384]u8 = undefined;
/// Rows as `a|b;c|d`, NULL for null cells (PostgreSQL text output).
fn render(result: *const DB.Result) ![]const u8 {
    var at: usize = 0;
    var cell_buffer: [DB.Io.format_bytes]u8 = undefined;
    for (0..result.row_count) |row| {
        if (row != 0) {
            text_buffer[at] = ';';
            at += 1;
        }
        for (0..result.column_count) |column| {
            if (column != 0) {
                text_buffer[at] = '|';
                at += 1;
            }
            const cell = &result.row(row)[column];
            const text = if (cell.* == .null_value) "NULL" else try DB.Io.format(cell, false, DB.Result.default_session, &cell_buffer);
            @memcpy(text_buffer[at..][0..text.len], text);
            at += text.len;
        }
    }
    return text_buffer[0..at];
}

fn same(got: []const u8, wanted: []const u8) !void {
    if (!std.mem.eql(u8, got, wanted)) std.debug.print("  got  {s}\n  want {s}\n", .{ got, wanted });
    try check(std.mem.eql(u8, got, wanted));
}

fn query(target: *DB, source: []const u8) ![]const u8 {
    var result: DB.Result = .{};
    target.execute(source, &result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    return render(&result);
}

fn expect(source: []const u8, wanted: []const u8) !void {
    try same(try query(&db, source), wanted);
}

/// Autocommit on the primary; its change record (if any) is applied to the
/// replica. Returns the completed statement's result.
fn replicate(source: []const u8) !DB.Result {
    var result: DB.Result = .{};
    var used: usize = 0;
    db.executeChanges(source, &result, &record, &used, null, null) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    if (used != 0) {
        replica.applyChangeRecord(record[0..used], &scratch) catch |err| {
            std.debug.print("replay of {s}: {s}\n", .{ source, @errorName(err) });
            return err;
        };
        records_applied += 1;
    }
    return result;
}

fn run(source: []const u8) !void {
    _ = try replicate(source);
}

/// The autocommit statement fails with `wanted`; the probe answers
/// `unchanged` afterwards (atomicity) on primary and replica.
fn rejects(source: []const u8, wanted: anyerror, probe: []const u8, unchanged: []const u8) !void {
    var result: DB.Result = .{};
    var used: usize = 0;
    if (db.executeChanges(source, &result, &record, &used, null, null)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
    try check(used == 0);
    try same(try query(&db, probe), unchanged);
    try same(try query(&replica, probe), unchanged);
    try check(db.usage().transactions == 0 and db.usage().pending_versions == 0 and db.usage().table_locks == 0);
}

/// As `rejects`, and the error's message (and detail / hint when given)
/// reads as PostgreSQL 18.7's.
fn rejectsSaying(source: []const u8, wanted: anyerror, message: []const u8, extra: ?[]const u8, probe: []const u8, unchanged: []const u8) !void {
    var result: DB.Result = .{};
    var used: usize = 0;
    if (db.executeChanges(source, &result, &record, &used, null, null)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
        const report = db.errorReport(err) orelse return error.DdlExpressionsContractFailed;
        try same(report.text(.message), message);
        if (extra) |text| try same(if (report.text(.detail).len != 0) report.text(.detail) else report.text(.hint), text);
    }
    try check(used == 0);
    try same(try query(&db, probe), unchanged);
}

/// The statement fails with `wanted` reported at 1-based `position`
/// (0: no position), as PostgreSQL 18.7's LINE pointer.
fn rejectsAt(source: []const u8, wanted: anyerror, position: usize) !void {
    var result: DB.Result = .{};
    var used: usize = 0;
    if (db.executeChanges(source, &result, &record, &used, null, null)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        try check(err == wanted);
        const report = db.errorReport(err) orelse return error.DdlExpressionsContractFailed;
        if (report.position != position) std.debug.print("{s}: position {d} (wanted {d})\n", .{ source, report.position, position });
        try check(report.position == position);
    }
}

fn statement(slot: u16, source: []const u8) !void {
    var result: DB.Result = .{};
    db.statement(slot, source, &result, .{}) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
}

fn rows(slot: u16, source: []const u8) ![]const u8 {
    var result: DB.Result = .{};
    db.statement(slot, source, &result, .{}) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    return render(&result);
}

fn reset() void {
    db = .{};
    replica = .{};
}

/// The probe answers `wanted` on the primary and the replica.
fn both(source: []const u8, wanted: []const u8) !void {
    try same(try query(&db, source), wanted);
    try same(try query(&replica, source), wanted);
}

fn statisticsExpressions() !void {
    reset();
    try run("CREATE TABLE test_like_6 (a int, c text, b text)");
    // An expression's object is named after the table and "expr".
    try run("CREATE STATISTICS ON (a || b) FROM test_like_6");
    const defs = "SELECT stxname::text, stxkind::text, pg_get_statisticsobjdef(oid) FROM pg_statistic_ext ORDER BY oid";
    try both(defs, "test_like_6_expr_stat|{e}|CREATE STATISTICS public.test_like_6_expr_stat ON (a || b) FROM test_like_6");
    try run("CREATE STATISTICS ext_stat (mcv) ON (upper(b)), a FROM test_like_6");
    const second = "SELECT stxkeys::text, stxkind::text, pg_get_statisticsobjdef(oid), pg_get_expr(stxexprs, stxrelid) FROM pg_statistic_ext WHERE stxname = 'ext_stat'";
    try both(second, "1|{m,e}|CREATE STATISTICS public.ext_stat (mcv) ON a, upper(b) FROM test_like_6|upper(b)");
    // The expressions follow a dropped and a renamed column (bug 18468).
    try run("ALTER TABLE test_like_6 DROP COLUMN c");
    try run("ALTER TABLE test_like_6 RENAME COLUMN b TO bb");
    try both(second, "1|{m,e}|CREATE STATISTICS public.ext_stat (mcv) ON a, upper(bb) FROM test_like_6|upper(bb)");
    try run("CREATE TABLE test_like_6c (LIKE test_like_6 INCLUDING ALL)");
    try both("SELECT stxname::text, pg_get_statisticsobjdef_columns(oid) FROM pg_statistic_ext WHERE stxrelid = 'test_like_6c'::regclass ORDER BY oid",
        "test_like_6c_expr_stat|(a || bb);test_like_6c_a_expr_stat|a, upper(bb)");
    // Dropping a column an expression reads drops the object.
    try run("ALTER TABLE test_like_6 DROP COLUMN bb");
    try both("SELECT count(*) FROM pg_statistic_ext WHERE stxrelid = 'test_like_6'::regclass", "0");
}

/// pg_statistic_ext_data (round 22, limits lane): alter_column_type.sql's
/// query, and the rows BuildRelationExtStatistics stores. (A replica has
/// no rows until its own ANALYZE, as in pg_statistic.)
fn extendedStatisticsData() !void {
    reset();
    try run("CREATE TYPE atcomp AS (a bytea)");
    try run("CREATE FUNCTION atfunc(int) RETURNS atcomp IMMUTABLE LANGUAGE plpgsql AS $$ BEGIN RETURN ROW(convert_to($1::text, 'UTF8')); END $$");
    try run("CREATE TABLE atref (c int, d int)");
    try run("CREATE STATISTICS atstat (mcv) ON atfunc(c), d FROM atref");
    try run("INSERT INTO atref SELECT i % 2, i FROM generate_series(1, 4) i");
    // No row before ANALYZE.
    try expect("SELECT count(*) FROM pg_statistic_ext_data", "0");
    try run("ANALYZE atref");
    try expect("SELECT length(stxdexpr::text) > 0 FROM pg_statistic_ext pse JOIN pg_statistic_ext_data psed ON (pse.oid = psed.stxoid) WHERE stxrelid = 'atref'::regclass", "t");
    try expect("SELECT stxdinherit, array_length(stxdexpr, 1) FROM pg_statistic_ext_data", "f|1");
    // Two values in two of four rows each: the most common ones.
    try expect("SELECT stxdexpr::text LIKE '%{0.5,0.5}%' FROM pg_statistic_ext_data", "t");
    // The multivariate kinds are not computed; one the object lacks is NULL.
    try expect("SELECT stxdndistinct IS NULL, stxddependencies IS NULL FROM pg_statistic_ext_data", "t|t");
    var refused: DB.Result = .{};
    try same(if (db.execute("SELECT stxdmcv FROM pg_statistic_ext_data", &refused)) "read" else |err| @errorName(err), "UnsupportedStatement");
    // A target of 0 builds nothing.
    try run("ALTER STATISTICS atstat SET STATISTICS 0");
    try expect("SELECT count(*) FROM pg_statistic_ext_data", "0");
    try run("DROP TABLE atref");
    // The whole pg_statistic row of an expression.
    try run("CREATE TABLE p (a int, b int)");
    try run("CREATE STATISTICS ps ON (a + b) FROM p");
    try run("INSERT INTO p VALUES (1, 1), (2, 2), (3, 3)");
    try run("ANALYZE p");
    try expect("SELECT stxdexpr::text FROM pg_statistic_ext_data", "{\"(0,0,f,0,4,-1,2,3,0,0,0,97,97,0,0,0,0,0,0,0,0,,{1},,,,\\\"{2,4,6}\\\",,,,)\"}");
    // An inheritance parent has a row over its family too; a child's
    // columns are found by name.
    try run("CREATE TABLE c1 (b int, x text, a int)");
    try run("ALTER TABLE c1 INHERIT p");
    try run("INSERT INTO c1 (a, b) VALUES (10, 5), (NULL, 1)");
    try run("ANALYZE p");
    try expect("SELECT stxdinherit, stxdexpr::text LIKE '%{2,4,6}%', stxdexpr::text LIKE '%{2,4,6,15}%', stxdexpr::text LIKE '{\"(0,0,f,0.2,%' FROM pg_statistic_ext_data ORDER BY 1", "f|t|f|f;t|f|t|t");
    // The wire's types: pg_ndistinct, pg_dependencies, pg_mcv_list and
    // pg_statistic[].
    var described: DB.Result = .{};
    try db.execute("SELECT stxdndistinct, stxddependencies, stxdmcv, stxdexpr FROM pg_statistic_ext_data LIMIT 0", &described);
    for ([_]u32{ 3361, 3402, 5017, 10028 }, 0..) |oid, column| try check(described.nominalColumnType(column).?.oid == oid);
    try expect("SELECT 'pg_statistic_ext_data'::regclass::oid", "3429");
}

fn statisticsErrors() !void {
    reset();
    try run("CREATE TABLE ext_stats_test (x text, y int, z int)");
    const probe = "SELECT count(*) FROM pg_statistic_ext";
    try rejectsSaying("CREATE STATISTICS tst ON y FROM ext_stats_test", error.InvalidObjectDefinition, "extended statistics require at least 2 columns", null, probe, "0");
    try rejectsSaying("CREATE STATISTICS tst ON x, x, y, x, x, y, x, x, y FROM ext_stats_test", error.ProgramLimitExceeded, "cannot have more than 8 columns in statistics", null, probe, "0");
    try rejectsSaying("CREATE STATISTICS tst ON x, x, y FROM ext_stats_test", error.DuplicateColumn, "duplicate column name in statistics definition", null, probe, "0");
    try rejectsSaying("CREATE STATISTICS tst ON (x || 'x'), (x || 'x'), y FROM ext_stats_test", error.DuplicateColumn, "duplicate expression in statistics definition", null, probe, "0");
    try rejectsSaying("CREATE STATISTICS tst (mcv) ON (y + z) FROM ext_stats_test", error.UnsupportedStatement, "when building statistics on a single expression, statistics kinds may not be specified", null, probe, "0");
}

fn typeUses() !void {
    reset();
    try run("CREATE TYPE test_type1 AS (a int, b text)");
    try run("CREATE TYPE container_type AS (a int, b test_type1)");
    try run("CREATE TABLE test_tbl1 (x int, y text)");
    const probe = "SELECT count(*) FROM pg_statistic_ext";
    const forms = [_][]const u8{
        "(row(x, y)::test_type1)",
        "(row(x, row(x, y)::test_type1)::container_type)",
        "(coalesce(row(x, row(x, y)::test_type1)::container_type, NULL))",
        "(array[row(x, row(x, y)::test_type1)::container_type])",
    };
    for (forms) |form| {
        var text: [256]u8 = undefined;
        try run(try std.fmt.bufPrint(&text, "CREATE STATISTICS test_tbl1_st (mcv) ON {s}, x FROM test_tbl1", .{form}));
        try rejectsSaying("ALTER TYPE test_type1 ALTER ATTRIBUTE b TYPE varchar", error.UnsupportedStatement, "cannot alter type \"test_type1\" because statistics object test_tbl1_st uses it", null, probe, "1");
        try run("DROP STATISTICS test_tbl1_st");
    }
    try run("CREATE FUNCTION construct_test_type_arr(x int, y text) RETURNS test_type1[] LANGUAGE plpgsql IMMUTABLE AS $$ begin return array[row(x, y)::test_type1]; end; $$");
    try run("CREATE INDEX test_tbl1_idx ON test_tbl1(construct_test_type_arr(x, y))");
    try rejectsSaying("ALTER TYPE test_type1 ALTER ATTRIBUTE b TYPE varchar", error.UnsupportedStatement, "cannot alter type \"test_type1\" because column \"test_tbl1_idx.construct_test_type_arr\" uses it", null, probe, "0");
    try run("DROP INDEX test_tbl1_idx");
    try run("ALTER TYPE test_type1 ALTER ATTRIBUTE b TYPE varchar");
    // A partition key that selects a field depends on the column itself.
    try run("CREATE TABLE attbl (a numeric)");
    try run("CREATE TABLE atref (b text) PARTITION BY RANGE ((('(1)'::attbl).a + length(b)))");
    try rejectsSaying("ALTER TABLE attbl ALTER COLUMN a TYPE bigint", error.InternalError, "unexpected object depending on column: table atref", null, probe, "0");
    // A column or table without storage is checked for row type users first.
    try run("CREATE TABLE gtest31_1 (a int GENERATED ALWAYS AS (123) VIRTUAL)");
    try run("CREATE TABLE gtest31_2 (b text) PARTITION BY RANGE ((('(1)'::gtest31_1).a + length(b)))");
    try rejectsSaying("ALTER TABLE gtest31_1 ALTER COLUMN a TYPE bigint", error.UnsupportedStatement, "cannot alter table \"gtest31_1\" because table gtest31_2 uses its row type", null, probe, "0");
    try run("ALTER TABLE gtest31_1 ALTER COLUMN a SET EXPRESSION AS (124)");
    try run("DROP TABLE gtest31_1, gtest31_2");
    try run("CREATE TABLE at_parted (a int, b int) PARTITION BY LIST (b)");
    try run("CREATE TABLE at_user (b text) PARTITION BY RANGE ((('(1,2)'::at_parted).a + length(b)))");
    try rejectsSaying("ALTER TABLE at_parted ALTER COLUMN a TYPE bigint", error.UnsupportedStatement, "cannot alter table \"at_parted\" because table at_user uses its row type", null, probe, "0");
    try run("DROP TABLE at_user, at_parted");
    // pg_type.typdefaultbin.
    try run("CREATE TYPE atcomp AS (a int)");
    try run("CREATE DOMAIN atdomain AS atcomp DEFAULT ROW(333)::atcomp");
    try both("SELECT pg_get_expr(typdefaultbin, 0) FROM pg_type WHERE oid = 'atdomain'::regtype", "ROW(333)::atcomp");
    try run("CREATE DOMAIN atplain AS atcomp DEFAULT NULL");
    try both("SELECT pg_get_expr(typdefaultbin, 0) IS NULL FROM pg_type WHERE oid = 'atplain'::regtype", "t");
}

fn regColumns() !void {
    reset();
    try run("CREATE TABLE attmp (a int)");
    try run("ALTER TABLE attmp ADD COLUMN n oidvector");
    try run("ALTER TABLE attmp ADD COLUMN r regclass");
    try run("ALTER TABLE attmp ADD COLUMN v int2vector");
    try run("ALTER TABLE attmp ADD COLUMN t regtype");
    try run("INSERT INTO attmp VALUES (4, '1 2 3 4 5 6 7 8', 'attmp', '1 2', 'int4')");
    try both("SELECT a, n::text, r::text, v::text, t::text FROM attmp", "4|1 2 3 4 5 6 7 8|attmp|1 2|integer");
    try both("SELECT pg_typeof(n)::text, pg_typeof(r)::text, pg_typeof(v)::text, pg_typeof(t)::text FROM attmp", "oidvector|regclass|int2vector|regtype");
    try both("SELECT attname::text, format_type(atttypid, atttypmod) FROM pg_attribute WHERE attrelid = 'attmp'::regclass AND attnum > 0 ORDER BY attnum", "a|integer;n|oidvector;r|regclass;v|int2vector;t|regtype");
    try rejects("INSERT INTO attmp (r) VALUES ('missing_relation')", error.TableNotFound, "SELECT count(*) FROM attmp", "1");
}

fn generatedTableoid() !void {
    reset();
    try run("CREATE TABLE gtest_tableoid (a int PRIMARY KEY, b bool GENERATED ALWAYS AS (tableoid = 'gtest_tableoid'::regclass) STORED)");
    try run("INSERT INTO gtest_tableoid VALUES (1), (2)");
    try run("ALTER TABLE gtest_tableoid ADD COLUMN c regclass GENERATED ALWAYS AS (tableoid) STORED");
    try both("SELECT a, b, c::text FROM gtest_tableoid ORDER BY a", "1|t|gtest_tableoid;2|t|gtest_tableoid");
    // Each partition's rows give their own table.
    try run("CREATE TABLE gp (a int, c regclass GENERATED ALWAYS AS (tableoid) STORED) PARTITION BY LIST (a)");
    try run("CREATE TABLE gp1 PARTITION OF gp FOR VALUES IN (1)");
    try run("CREATE TABLE gp2 PARTITION OF gp FOR VALUES IN (2)");
    try run("INSERT INTO gp VALUES (1), (2)");
    try both("SELECT a, c::text FROM gp ORDER BY a", "1|gp1;2|gp2");
    try run("CREATE TABLE gv (a int, b regclass GENERATED ALWAYS AS (tableoid) VIRTUAL)");
    try run("INSERT INTO gv VALUES (1)");
    try both("SELECT a, b::text FROM gv", "1|gv");
}

fn virtualOverflow() !void {
    reset();
    try run("CREATE TABLE gtest1 (a int PRIMARY KEY, b int GENERATED ALWAYS AS (a * 2) VIRTUAL)");
    try run("INSERT INTO gtest1 VALUES (1), (2)");
    try run("INSERT INTO gtest1 VALUES (2000000000)");
    const keys = "SELECT a FROM gtest1 ORDER BY a";
    try rejectsSaying("SELECT * FROM gtest1", error.IntegerOverflow, "integer out of range", null, keys, "1;2;2000000000");
    try rejects("SELECT b FROM ONLY gtest1", error.IntegerOverflow, keys, "1;2;2000000000");
    try run("DELETE FROM gtest1 WHERE a = 2000000000");
    try both("SELECT * FROM gtest1 ORDER BY a", "1|2;2|4");
    try run("UPDATE gtest1 SET a = 3 WHERE b = 4");
    try both("SELECT * FROM gtest1 ORDER BY a", "1|2;3|6");
    // A stored column is computed, and fails, on write.
    try run("CREATE TABLE gs (a int PRIMARY KEY, b int GENERATED ALWAYS AS (a * 2) STORED)");
    try rejects("INSERT INTO gs VALUES (2000000000)", error.IntegerOverflow, "SELECT count(*) FROM gs", "0");
}

fn relationsInCatalogSchema() !void {
    reset();
    try run("CREATE TABLE new_system_table (id serial primary key, othercol text)");
    try run("SET allow_system_table_mods = true");
    try run("ALTER TABLE new_system_table SET SCHEMA pg_catalog");
    try run("ALTER TABLE new_system_table SET SCHEMA public");
    try run("ALTER TABLE new_system_table SET SCHEMA pg_catalog");
    try run("ALTER TABLE new_system_table RENAME TO old_system_table");
    try run("CREATE INDEX old_system_table__othercol ON old_system_table (othercol)");
    try run("INSERT INTO old_system_table (othercol) VALUES ('somedata'), ('otherdata')");
    try run("UPDATE old_system_table SET id = -id");
    try run("DELETE FROM old_system_table WHERE othercol = 'somedata'");
    try both("SELECT id, othercol FROM old_system_table", "-2|otherdata");
    try run("TRUNCATE old_system_table");
    try run("ALTER TABLE old_system_table DROP CONSTRAINT new_system_table_pkey");
    try run("ALTER TABLE old_system_table DROP COLUMN othercol");
    try run("DROP TABLE old_system_table");
}

fn rowPartitionKeys() !void {
    reset();
    try run("CREATE TABLE partitioned (a int, b int) PARTITION BY LIST ((row(a, b)::partitioned))");
    try run("CREATE TABLE partitioned1 PARTITION OF partitioned FOR VALUES IN ('(1,2)'::partitioned)");
    try run("CREATE TABLE partitioned2 PARTITION OF partitioned FOR VALUES IN ('(2,4)'::partitioned)");
    try both("SELECT count(*) FROM partitioned", "0");
    try run("DROP TABLE partitioned");
    try run("CREATE TABLE partitioned (a int, b int) PARTITION BY LIST ((partitioned))");
    try run("CREATE TABLE partitioned1 PARTITION OF partitioned FOR VALUES IN ('(1,2)')");
    try run("CREATE TABLE partitioned2 PARTITION OF partitioned FOR VALUES IN ('(2,4)')");
    try both("SELECT pg_get_expr(relpartbound, oid) FROM pg_class WHERE relname = 'partitioned1'", "FOR VALUES IN ('(1,2)')");
    try both("SELECT pg_get_partition_constraintdef('partitioned1'::regclass)", "(((partitioned1.*)::partitioned IS DISTINCT FROM NULL) AND ((partitioned1.*)::partitioned = '(1,2)'::partitioned))");
    try run("DROP TABLE partitioned");
    try run("CREATE TABLE at_ptab2 (a int, b int) PARTITION BY RANGE ((at_ptab2))");
    try run("CREATE TABLE at_ptab2_p PARTITION OF at_ptab2 FOR VALUES FROM ('(0,0)') TO ('(9,9)')");
    try rejectsSaying("ALTER TABLE at_ptab2 ALTER COLUMN a TYPE bigint", error.UnsupportedStatement, "cannot alter table \"at_ptab2\" because table at_ptab2 uses its row type", null, "SELECT count(*) FROM at_ptab2", "0");
}

fn relationFiles() !void {
    reset();
    try run("CREATE TABLE f (id int PRIMARY KEY)");
    try run("CREATE VIEW fv AS SELECT id FROM f");
    try both("SELECT pg_relation_filenode('f') = 'f'::regclass::oid, pg_relation_filenode('fv') IS NULL, pg_filenode_relation(0, pg_relation_filenode('f'))::text, pg_filenode_relation(0, 0) IS NULL", "t|t|f|t");
    try both("SELECT count(*) FROM pg_class WHERE relkind IN ('r', 'i', 'S', 't', 'm') AND pg_filenode_relation(reltablespace, pg_relation_filenode(oid)) IS DISTINCT FROM oid AND relpersistence <> 't'", "0");
    const slot = try db.begin();
    try statement(slot, "CREATE TEMP TABLE relation_filenode_check (c1 int)");
    try same(try rows(slot, "SELECT relpersistence::text, pg_filenode_relation(reltablespace, pg_relation_filenode(oid)) IS NULL FROM pg_class WHERE relname = 'relation_filenode_check'"), "t|t");
    db.abort(slot);
    // A rewrite gives the table a new file number (fast_default.sql): a
    // volatile DEFAULT and a changed type do, a constant DEFAULT does not.
    try run("CREATE TABLE seen (n oid)");
    try run("INSERT INTO f VALUES (1), (2)");
    try run("ALTER TABLE f ADD c float8 DEFAULT 0.5");
    try both("SELECT relfilenode = oid FROM pg_class WHERE relname = 'f'", "t");
    try run("ALTER TABLE f ADD d float8 DEFAULT random()");
    const numbers = "SELECT relfilenode = oid, relfilenode = pg_relation_filenode(oid), pg_filenode_relation(0, relfilenode)::text, pg_filenode_relation(0, oid) IS NULL, reloptions IS NULL FROM pg_class WHERE relname = 'f'";
    try both(numbers, "f|t|f|t|t");
    try both("SELECT relfilenode = oid FROM pg_class WHERE relname = 'f_pkey'", "t");
    try run("INSERT INTO seen SELECT relfilenode FROM pg_class WHERE relname = 'f'");
    try run("ALTER TABLE f SET (fillfactor = 70)");
    try run("ALTER TABLE f ADD e varchar(5)");
    try run("ALTER TABLE f ALTER e TYPE varchar(9)");
    try both("SELECT relfilenode = (SELECT n FROM seen), reloptions::text FROM pg_class WHERE relname = 'f'", "t|{fillfactor=70}");
    const change = try db.begin();
    try statement(change, "ALTER TABLE f ALTER e TYPE varchar(3)");
    try same(try rows(change, "SELECT relfilenode = (SELECT n FROM seen) FROM pg_class WHERE relname = 'f'"), "f");
    db.abort(change);
    try both("SELECT relfilenode = (SELECT n FROM seen) FROM pg_class WHERE relname = 'f'", "t");
    try run("ALTER TABLE f ALTER e TYPE varchar(3)");
    try both("SELECT relfilenode = (SELECT n FROM seen), relfilenode = oid, reloptions::text FROM pg_class WHERE relname = 'f'", "f|f|{fillfactor=70}");
    // No other object has the number.
    try run("CREATE TABLE after_f (a int)");
    try both("SELECT count(*) FROM pg_class c JOIN pg_class f ON f.relfilenode = c.oid WHERE f.relname = 'f'", "0");
}

/// A rewrite numbers its file when the settings pool is half taken too.
fn fileNumbersWithoutRoom() !void {
    reset();
    try run("CREATE TABLE seen (n oid)");
    for (0..8) |index| {
        var text: [64]u8 = undefined;
        try run(try std.fmt.bufPrint(&text, "CREATE TABLE s{d} (a int) WITH (fillfactor = 70)", .{index}));
    }
    try run("CREATE TABLE f (id int PRIMARY KEY)");
    try run("INSERT INTO f VALUES (1), (2)");
    try run("ALTER TABLE f ADD d float8 DEFAULT random()");
    const numbers = "SELECT relfilenode = oid, relfilenode = pg_relation_filenode(oid), pg_filenode_relation(0, relfilenode)::text, pg_filenode_relation(0, oid) IS NULL, reloptions IS NULL FROM pg_class WHERE relname = 'f'";
    try both(numbers, "f|t|f|t|t");
    try run("INSERT INTO seen SELECT relfilenode FROM pg_class WHERE relname = 'f'");
    const change = try db.begin();
    try statement(change, "ALTER TABLE f ADD e float8 DEFAULT random()");
    try same(try rows(change, "SELECT relfilenode = (SELECT n FROM seen) FROM pg_class WHERE relname = 'f'"), "f");
    db.abort(change);
    try both("SELECT relfilenode = (SELECT n FROM seen) FROM pg_class WHERE relname = 'f'", "t");
    // The table keeps to one place for its number, with settings of its own.
    try run("DROP TABLE s0, s1, s2");
    try run("ALTER TABLE f SET (fillfactor = 70)");
    try run("ALTER TABLE f ALTER d TYPE float4");
    try both("SELECT relfilenode = (SELECT n FROM seen), relfilenode = oid, reloptions::text FROM pg_class WHERE relname = 'f'", "f|f|{fillfactor=70}");
    try both("SELECT count(*) FROM pg_class c JOIN pg_class f ON f.relfilenode = c.oid WHERE f.relname = 'f'", "0");
}

/// ALTER TABLE ... SET keeps the settings before it for a rollback; with
/// no room for them (64 entries, more tables) it is refused rather than
/// left without an undo.
const Many = sql.Database(.{ .tables = 72, .columns = 2, .rows_per_table = 2, .work_rows = 256, .name_bytes = 16, .text_bytes = 64, .transactions = 2 });
var many: Many = .{};
var many_result: Many.Result = .{};

fn manyOptions(slot: u16) ![]const u8 {
    try many.statement(slot, "SELECT coalesce(reloptions::text, '-') FROM pg_class WHERE relname = 'f'", &many_result, .{});
    return many_result.row(0)[0].text.slice();
}

fn settingsRollBack() !void {
    try many.execute("CREATE TABLE f (a int)", &many_result);
    for (0..64) |index| {
        // 62 taken: the setting and its undo fit. 63 and 64: they do not.
        if (index >= 62) {
            const slot = try many.begin();
            const fits = index == 62;
            var refusal: ?anyerror = null;
            many.statement(slot, "ALTER TABLE f SET (fillfactor = 50)", &many_result, .{}) catch |err| {
                refusal = err;
            };
            if (fits != (refusal == null)) std.debug.print("{d} settings: {s}\n", .{ index, if (refusal) |err| @errorName(err) else "taken" });
            try check(fits == (refusal == null));
            if (refusal) |err| try check(err == error.ProgramLimitExceeded);
            if (fits) try same(try manyOptions(slot), "{fillfactor=50}");
            many.abort(slot);
            const after = try many.begin();
            try same(try manyOptions(after), "-");
            many.abort(after);
        }
        var text: [64]u8 = undefined;
        try many.execute(try std.fmt.bufPrint(&text, "CREATE TABLE s{d} (a int) WITH (fillfactor = 70)", .{index}), &many_result);
    }
}

fn errorPositions() !void {
    reset();
    try run("CREATE TABLE list_parted (a int) PARTITION BY LIST (a)");
    try rejectsAt("CREATE TABLE part_bogus PARTITION OF list_parted FOR VALUES IN ((1+1) collate \"POSIX\")", error.TypeMismatch, 71);
    try rejectsAt("CREATE TABLE gtest23q (a int PRIMARY KEY, b int REFERENCES gtest23p (y))", error.TableNotFound, 0);
}

fn alterForms() !void {
    reset();
    try run("CREATE TABLE atacc1 (id int NOT NULL)");
    try run("ALTER TABLE atacc1 ALTER COLUMN id DROP NOT NULL, ADD PRIMARY KEY (id), ADD CONSTRAINT atacc1_id_nn NOT NULL id");
    try both("SELECT conname::text FROM pg_constraint WHERE conrelid = 'atacc1'::regclass ORDER BY 1", "atacc1_id_nn;atacc1_pkey");
    try run("CREATE TABLE list_parted3 (a int NOT NULL) PARTITION BY LIST (a)");
    try run("CREATE TABLE list_parted3_1 PARTITION OF list_parted3 FOR VALUES IN (1)");
    try run("ALTER TABLE ONLY list_parted3 ADD PRIMARY KEY (a)");
    try rejectsSaying("ALTER TABLE ONLY list_parted3 DROP CONSTRAINT list_parted3_a_not_null", error.InvalidTableDefinition, "column \"a\" is in a primary key", null, "SELECT count(*) FROM list_parted3", "0");
}

fn inheritedRows() !void {
    reset();
    try run("CREATE TABLE p1 (ff1 int)");
    try run("CREATE TABLE p2 (f1 text)");
    try run("CREATE FUNCTION p2text(p2) RETURNS text AS 'select $1.f1' LANGUAGE sql");
    try run("CREATE TABLE c1 (f3 int) INHERITS (p1, p2)");
    try run("INSERT INTO c1 VALUES (123456789, 'hi', 42)");
    try both("SELECT p2text(c1.*) FROM c1", "hi");
    // DROP of a list plans its cascades together: the first one's first.
    try run("CREATE TABLE inht1 (a int, b int)");
    try run("CREATE TABLE inhs1 (b int, c int)");
    try run("CREATE TABLE inht2 (x int) INHERITS (inht1)");
    try run("CREATE TABLE inht3 (y int) INHERITS (inht1)");
    try run("CREATE TABLE inht4 (z int) INHERITS (inht2, inht3)");
    try run("CREATE TABLE inhts (d int) INHERITS (inht2, inhs1)");
    var result: DB.Result = .{};
    try db.execute("DROP TABLE inht1, inhs1 CASCADE", &result);
    try same(db.notice_record.text(.message), "drop cascades to 4 other objects");
    try same(db.notice_record.text(.detail), "drop cascades to table inht2\ndrop cascades to table inhts\ndrop cascades to table inht3\ndrop cascades to table inht4");
}

/// A set operation's column is of a domain only when both branches are
/// (select_common_type); it has no expression of its own to read one from.
fn setOperationDomains() !void {
    reset();
    try run("CREATE DOMAIN small AS int4 CHECK (VALUE < 100)");
    try run("CREATE DOMAIN other AS int4");
    try run("CREATE TABLE d1 (a small, b int4, c other)");
    try run("CREATE VIEW v1 AS SELECT a, a AS b, a AS c, b AS d FROM d1 UNION SELECT a, b, c, b FROM d1");
    try run("CREATE VIEW v2 AS SELECT a FROM d1 UNION ALL (SELECT a FROM d1 EXCEPT SELECT a FROM d1)");
    try run("CREATE VIEW v3 AS WITH RECURSIVE r(a, n) AS (SELECT a, 1 FROM d1 UNION ALL SELECT a, n + 1 FROM r WHERE n < 2) SELECT * FROM r");
    try both("SELECT c.relname, a.attname, a.atttypid::regtype::text FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid WHERE c.relname IN ('v1', 'v2') AND a.attnum > 0 ORDER BY 1, a.attnum", "v1|a|small;v1|b|integer;v1|c|integer;v1|d|integer;v2|a|small");
    try run("CREATE TABLE t1 AS SELECT b FROM d1 UNION SELECT b FROM d1");
    try run("INSERT INTO d1 VALUES (1, 2, 3)");
    try both("SELECT * FROM v3 ORDER BY n", "1|1;1|2");
}

/// A statement answers with its own outcome, never with the rows or the
/// command of the one before it (which may be another session's).
fn ownOutcome() !void {
    reset();
    try run("CREATE TABLE o (a int4)");
    var result: DB.Result = .{};
    try db.execute("INSERT INTO o VALUES (1), (2) RETURNING a", &result);
    try check(result.row_count == 2 and result.column_count == 1);
    var other: DB.Result = .{};
    try db.execute("DROP DATABASE IF EXISTS nope", &other);
    try check(other.row_count == 0 and other.column_count == 0 and other.affected_rows == 0 and other.command == .drop_database);
    // The same between two open transactions.
    const first = try db.begin();
    const second = try db.begin();
    try db.statement(first, "UPDATE o SET a = a + 1 RETURNING a", &result, .{ .hold_result = true });
    try db.statement(second, "DROP DATABASE IF EXISTS nope (FORCE)", &other, .{ .hold_result = true });
    db.lastOutcomeInto(&other);
    try check(other.row_count == 0 and other.column_count == 0 and other.command == .drop_database);
    db.abort(first);
    db.abort(second);
}

pub fn main() !void {
    try statisticsExpressions();
    try extendedStatisticsData();
    try statisticsErrors();
    try typeUses();
    try regColumns();
    try generatedTableoid();
    try virtualOverflow();
    try relationsInCatalogSchema();
    try rowPartitionKeys();
    try relationFiles();
    try fileNumbersWithoutRoom();
    try settingsRollBack();
    try errorPositions();
    try alterForms();
    try inheritedRows();
    try setOperationDomains();
    try ownOutcome();
    std.debug.print("contract-sql-ddl-expressions: {d} assertions, {d} records replayed\n", .{ assertions, records_applied });
}
